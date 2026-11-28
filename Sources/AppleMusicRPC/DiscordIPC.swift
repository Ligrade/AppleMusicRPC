import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Outcome of a SET_ACTIVITY.
enum SendResult {
    case ok
    /// Discord was unreachable or the connection broke: worth retrying later.
    case failed
    /// Discord answered ERROR for this payload: resending it would fail the same way.
    case rejected
}

/// Talks to the local Discord client over its IPC unix socket (discord-ipc-N).
/// All work happens on a private serial queue; the socket is only open while a presence is shown.
final class DiscordIPC {
    private let clientID: String
    private let queue = DispatchQueue(label: "discord.ipc")
    private var fd: Int32 = -1
    private var nonce = 0
    /// Watches the idle socket so a Discord quit/restart is noticed at once (no polling).
    private var watcher: DispatchSourceRead?

    /// Called on the main queue whenever the connection state changes.
    var onConnectionChange: ((Bool) -> Void)?

    init(clientID: String) {
        self.clientID = clientID
        signal(SIGPIPE, SIG_IGN)
    }

    /// Sets the activity. `nil` clears it and closes the socket.
    /// The completion reports whether Discord accepted it (main queue).
    func setActivity(_ activity: [String: Any]?, completion: ((SendResult) -> Void)? = nil) {
        queue.async {
            let ok: SendResult
            if let activity {
                ok = self.sendActivity(activity, retry: true)
            } else {
                if self.fd >= 0 { _ = self.sendActivity(nil, retry: false) }
                self.close()
                ok = .ok
            }
            if let completion { DispatchQueue.main.async { completion(ok) } }
        }
    }

    // MARK: - Private

    private func sendActivity(_ activity: [String: Any]?, retry: Bool) -> SendResult {
        guard connectIfNeeded() else { return .failed }
        nonce += 1
        var args: [String: Any] = ["pid": Int(getpid())]
        if let activity { args["activity"] = activity }
        let payload: [String: Any] = ["cmd": "SET_ACTIVITY", "args": args, "nonce": String(nonce)]
        guard write(op: 1, payload), let reply = readFrame() else {
            close()
            return retry ? sendActivity(activity, retry: false) : .failed
        }
        if reply.op == 2 { // CLOSE
            log("Discord closed the connection: \(reply.json)")
            close()
            return .failed
        }
        if (reply.json["evt"] as? String) == "ERROR" {
            warn("Discord error: \(reply.json["data"] ?? reply.json)")
            return .rejected
        }
        if verbose, let data = reply.json["data"], JSONSerialization.isValidJSONObject(data),
           let d = try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys]) {
            log("SET_ACTIVITY ok: \(String(decoding: d, as: UTF8.self))")
        } else {
            log("SET_ACTIVITY ok")
        }
        return .ok
    }

    private func connectIfNeeded() -> Bool {
        if fd >= 0 { return true }
        for path in Self.socketCandidates() where FileManager.default.fileExists(atPath: path) {
            let s = openSocket(path)
            guard s >= 0 else { continue }
            fd = s
            let hello: [String: Any] = ["v": 1, "client_id": clientID]
            if write(op: 0, hello), let reply = readFrame(), reply.op == 1,
               (reply.json["evt"] as? String) == "READY" {
                log("Connected to Discord via \(path)")
                watch(s)
                notify(true)
                return true
            }
            log("Handshake failed on \(path)")
            close()
        }
        return false
    }

    private func openSocket(_ path: String) -> Int32 {
        #if os(Linux)
        let s = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard s >= 0 else { return -1 }

        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        let bytes = Array(path.utf8)
        guard bytes.count <= maxLen else { Glibc_close(s); return -1 }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 { Glibc_close(s); return -1 }
        return s
    }

    private func write(op: UInt32, _ json: [String: Any]) -> Bool {
        guard fd >= 0, let body = try? JSONSerialization.data(withJSONObject: json) else { return false }
        var frame = Data()
        var opLE = op.littleEndian
        var lenLE = UInt32(body.count).littleEndian
        frame.append(Data(bytes: &opLE, count: 4))
        frame.append(Data(bytes: &lenLE, count: 4))
        frame.append(body)
        return frame.withUnsafeBytes { raw -> Bool in
            var sent = 0
            while sent < raw.count {
                #if os(Linux)
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, Int32(MSG_NOSIGNAL))
                #else
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                #endif
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            while got < count {
                let n = recv(fd, raw.baseAddress! + got, count - got, 0)
                if n <= 0 { return false }
                got += n
            }
            return true
        }
        return ok ? data : nil
    }

    private func readFrame() -> (op: UInt32, json: [String: Any])? {
        guard let header = readExactly(8) else { return nil }
        let op = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
        let len = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        guard len < 1 << 20, let body = readExactly(Int(len)) else { return nil }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        return (op, json)
    }

    /// Fires only when the socket becomes readable: EOF (Discord quit) or an unsolicited frame.
    private func watch(_ s: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { Glibc_close(s) }
        watcher = source
        source.resume()
    }

    private func drain() {
        guard fd >= 0 else { return }
        var byte: UInt8 = 0
        #if os(Linux)
        let n = recv(fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
        #else
        let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        #endif
        if n < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return } // reply already consumed
        guard n > 0, let frame = readFrame() else { close(); return }
        switch frame.op {
        case 2: log("Discord closed the connection: \(frame.json)"); close()
        case 3: if !write(op: 4, frame.json) { close() } // PING -> PONG
        default: break // stray frame: discard
        }
    }

    private func close() {
        guard fd >= 0 else { return }
        if let watcher {
            watcher.cancel() // its cancel handler closes the descriptor
            self.watcher = nil
        } else {
            Glibc_close(fd)
        }
        fd = -1
        log("Disconnected from Discord")
        notify(false)
    }

    private func notify(_ connected: Bool) {
        DispatchQueue.main.async { self.onConnectionChange?(connected) }
    }

    /// Every place Discord (stable, PTB, Canary, Flatpak, Snap) may put its socket.
    static func socketCandidates() -> [String] {
        let env = ProcessInfo.processInfo.environment
        var bases: [String] = []
        for key in ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"] {
            if let v = env[key], !v.isEmpty { bases.append(v) }
        }
        bases.append("/tmp")
        #if os(Linux)
        bases.append("/run/user/\(getuid())")
        #endif
        var dirs: [String] = []
        for base in bases {
            let b = base.hasSuffix("/") ? String(base.dropLast()) : base
            dirs.append(b)
            #if os(Linux)
            dirs.append(b + "/app/com.discordapp.Discord")
            dirs.append(b + "/app/com.discordapp.DiscordCanary")
            dirs.append(b + "/app/dev.vencord.Vesktop")
            for id in ["com.discordapp.Discord", "com.discordapp.DiscordCanary", "dev.vencord.Vesktop"] {
                dirs.append(b + "/.flatpak/\(id)/xdg-run")
            }
            dirs.append(b + "/snap.discord")
            dirs.append(b + "/snap.discord-canary")
            #endif
        }
        var seen = Set<String>()
        var out: [String] = []
        for d in dirs where seen.insert(d).inserted {
            for i in 0..<10 { out.append("\(d)/discord-ipc-\(i)") }
        }
        return out
    }
}

@inline(__always) private func Glibc_close(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = Glibc.close(fd)
    #endif
}
