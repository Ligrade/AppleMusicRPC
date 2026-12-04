#if os(macOS)
import AppKit
import ServiceManagement

/// Listens to Music.app through its distributed notifications (push, zero polling).
/// AppleScript is only used to read the playback position, and never when Music is closed
/// (sending it an Apple Event would launch it).
final class MacMusicSource {
    static let bundleID = "com.apple.Music"
    private let controller: PresenceController
    private var observers: [NSObjectProtocol] = []

    // Short timeouts: these run on the main thread, and a busy Music.app would otherwise
    // block it for the default ~2 minutes.
    private lazy var positionScript = NSAppleScript(source: """
        with timeout of 2 seconds
            tell application id "com.apple.Music" to return player position
        end timeout
        """)
    private lazy var stateScript = NSAppleScript(source: """
        with timeout of 2 seconds
            tell application id "com.apple.Music"
                if player state is not playing then return {"stopped"}
                set t to current track
                return {"playing", player position, name of t, artist of t, album of t, duration of t, persistent ID of t, album artist of t}
            end tell
        end timeout
        """)

    init(controller: PresenceController) {
        self.controller = controller
        controller.positionProvider = { [weak self] in self?.position() }
    }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        observers.append(dnc.addObserver(forName: .init("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] n in
            self?.handle(n.userInfo ?? [:])
        })
        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == Self.bundleID { self?.controller.update(.stopped) }
        })
        readInitialState()
    }

    private var musicRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).contains { !$0.isTerminated }
    }

    /// playerInfo gives the persistent ID as a signed number, AppleScript as hex: same format for both.
    private static func trackID(_ bits: UInt64) -> String {
        let hex = String(bits, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }

    private func handle(_ info: [AnyHashable: Any]) {
        let state = info["Player State"] as? String ?? ""
        log("Music: \(state) \(info["Name"] ?? "")")
        guard let name = info["Name"] as? String else {
            switch state {
            case "Playing": readInitialState()
            case "Stopped": controller.update(.stopped)
            default: controller.update(.paused(nil))
            }
            return
        }
        let id = (info["PersistentID"] as? NSNumber).map { Self.trackID(UInt64(bitPattern: $0.int64Value)) }
            ?? "\(name)|\(info["Artist"] ?? "")"
        let totalMs = (info["Total Time"] as? NSNumber)?.doubleValue ?? 0
        let track = Track(
            id: id,
            name: name,
            artist: info["Artist"] as? String ?? "",
            album: info["Album"] as? String ?? "",
            duration: totalMs > 0 ? totalMs / 1000 : nil,
            albumArtist: info["Album Artist"] as? String
        )
        switch state {
        case "Playing":
            // A new track starts at 0: don't send Music an Apple Event while it is switching tracks
            // (that could slow down quick previous/next presses). Only a resume needs the real position.
            let isNew = track.id != controller.track?.id
            controller.update(.playing(track, position: isNew ? 0 : (position() ?? 0)))
        case "Paused": controller.update(.paused(track))
        default: controller.update(.stopped)
        }
    }

    /// When the app starts while music is already playing.
    private func readInitialState() {
        guard musicRunning, let list = run(stateScript), list.numberOfItems >= 1 else { return }
        guard list.atIndex(1)?.stringValue == "playing", list.numberOfItems >= 7 else {
            controller.update(.stopped)
            return
        }
        let d = list.atIndex(6)?.doubleValue ?? 0
        let track = Track(
            id: list.atIndex(7)?.stringValue.flatMap { UInt64($0, radix: 16) }.map(Self.trackID)
                ?? list.atIndex(7)?.stringValue ?? UUID().uuidString,
            name: list.atIndex(3)?.stringValue ?? "",
            artist: list.atIndex(4)?.stringValue ?? "",
            album: list.atIndex(5)?.stringValue ?? "",
            duration: d > 0 ? d : nil,
            albumArtist: list.atIndex(8)?.stringValue
        )
        controller.update(.playing(track, position: list.atIndex(2)?.doubleValue ?? 0))
    }

    private func position() -> Double? {
        guard musicRunning, let d = run(positionScript) else { return nil }
        return d.doubleValue
    }

    private func run(_ script: NSAppleScript?) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let result = script?.executeAndReturnError(&error)
        if let error { log("AppleScript: \(error)") }
        return error == nil ? result : nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let controller = PresenceController(clientID: AppInfo.clientID)
    private lazy var source = MacMusicSource(controller: controller)
    private var statusItem: NSStatusItem?
    private let trackItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let discordItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let enableItem = NSMenuItem(title: L("Afficher sur Discord", "Show on Discord"), action: #selector(toggleEnabled), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: L("En pause", "When paused"), action: nil, keyEquivalent: "")
    private var pauseModeItems: [NSMenuItem] = []
    private let loginItem = NSMenuItem(title: L("Ouvrir au démarrage", "Open at login"), action: #selector(toggleLogin), keyEquivalent: "")

    private let defaults = UserDefaults.standard
    private var showIcon: Bool { !defaults.bool(forKey: "hideMenuBarIcon") }

    /// The app was called AppleMusicRPD before 0.1.5: carry its menu choices over once.
    private func migrateOldSettings() {
        guard !defaults.bool(forKey: "migratedFromRPD"),
              let old = UserDefaults(suiteName: "io.github.ligrade.AppleMusicRPD") else { return }
        defaults.set(true, forKey: "migratedFromRPD")
        for key in ["enabled", "pauseMode", "keepOnPause", "hideMenuBarIcon"] where defaults.object(forKey: key) == nil {
            if let v = old.object(forKey: key) { defaults.set(v, forKey: key) }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateOldSettings()
        controller.enabled = defaults.object(forKey: "enabled") as? Bool ?? true
        if let raw = defaults.string(forKey: "pauseMode"), let mode = PauseMode(rawValue: raw) {
            controller.pauseMode = mode
        } else if defaults.object(forKey: "keepOnPause") as? Bool == false {
            controller.pauseMode = .off // setting from v0.1.1
        }
        controller.onChange = { [weak self] _, _ in self?.refreshMenu() }
        setUpStatusItem()
        source.start()
        if !defaults.bool(forKey: "didFirstLaunch") {
            defaults.set(true, forKey: "didFirstLaunch")
            try? SMAppService.mainApp.register() // open at login by default; can be turned off in the menu
        }
        refreshMenu()
    }

    /// Re-opening the app from Finder while it runs brings the hidden icon back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        defaults.set(false, forKey: "hideMenuBarIcon")
        setUpStatusItem()
        return false
    }

    private func setUpStatusItem() {
        guard showIcon, statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Apple Music RPC")
        item.button?.image?.isTemplate = true
        let menu = NSMenu()
        menu.delegate = self
        trackItem.isEnabled = false
        discordItem.isEnabled = false
        enableItem.target = self
        let pauseMenu = NSMenu()
        for mode in PauseMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(choosePauseMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            pauseMenu.addItem(item)
            pauseModeItems.append(item)
        }
        pauseItem.submenu = pauseMenu
        loginItem.target = self
        let hideItem = NSMenuItem(title: L("Masquer l'icône", "Hide icon"), action: #selector(hideIcon), keyEquivalent: "")
        hideItem.target = self
        let quitItem = NSMenuItem(title: L("Quitter", "Quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        [trackItem, discordItem, .separator(), enableItem, pauseItem, loginItem, hideItem, .separator(), quitItem].forEach(menu.addItem)
        item.menu = menu
        statusItem = item
    }

    func menuWillOpen(_ menu: NSMenu) { refreshMenu() }

    private func refreshMenu() {
        guard statusItem != nil else { return }
        if let t = controller.track, controller.playing {
            trackItem.title = "♪ \(t.name) — \(t.artist)"
        } else if let t = controller.track, controller.showingPaused {
            trackItem.title = "⏸ \(t.name) — \(t.artist)"
        } else {
            trackItem.title = L("Rien en lecture", "Nothing playing")
        }
        if !controller.enabled {
            discordItem.title = L("Discord : désactivé", "Discord: disabled")
        } else if controller.connected {
            discordItem.title = L("Discord : connecté", "Discord: connected")
        } else {
            discordItem.title = (controller.playing || controller.showingPaused) ? L("Discord : introuvable", "Discord: not found") : L("Discord : en veille", "Discord: idle")
        }
        enableItem.state = controller.enabled ? .on : .off
        for item in pauseModeItems {
            item.state = (item.representedObject as? String) == controller.pauseMode.rawValue ? .on : .off
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleEnabled() {
        controller.enabled.toggle()
        defaults.set(controller.enabled, forKey: "enabled")
        refreshMenu()
    }

    @objc private func choosePauseMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = PauseMode(rawValue: raw) else { return }
        controller.pauseMode = mode
        defaults.set(mode.rawValue, forKey: "pauseMode")
        refreshMenu()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { warn("Login item: \(error)") }
        refreshMenu()
    }

    @objc private func hideIcon() {
        let alert = NSAlert()
        alert.messageText = L("Masquer l'icône ?", "Hide the icon?")
        alert.informativeText = L("L'app continue en arrière-plan. Relance-la depuis le Finder pour faire revenir l'icône.",
                                  "The app keeps running in the background. Open it again from Finder to bring the icon back.")
        alert.addButton(withTitle: L("Masquer", "Hide"))
        alert.addButton(withTitle: L("Annuler", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        defaults.set(true, forKey: "hideMenuBarIcon")
        if let item = statusItem { NSStatusBar.system.removeStatusItem(item) }
        statusItem = nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.update(.stopped)
    }
}

func runMacApp() -> Never {
    if CommandLine.arguments.contains("--remove-login-item") {
        try? SMAppService.mainApp.unregister()
        UserDefaults.standard.removeObject(forKey: "didFirstLaunch")
        print("Login item removed")
        exit(0)
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
    exit(0)
}
#endif
