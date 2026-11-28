import Foundation

if CommandLine.arguments.contains("--version") {
    print("\(AppInfo.name) \(AppInfo.version)")
    exit(0)
}

#if os(macOS)
runMacApp()
#else
runLinuxDaemon()
#endif
