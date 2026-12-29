import Foundation

/// Whether macOS's application firewall keeps connections from reaching this
/// app, read from socketfilterfw, which answers without admin rights.
///
/// Its per-app query (--getappblocked) says "permitted" for apps it has never
/// heard of too, so the app list is read instead. An app not in the list is
/// fine: macOS asks the user on the first incoming connection.
public enum Firewall {
    private static let tool = "/usr/libexec/ApplicationFirewall/socketfilterfw"

    /// Runs the tool three times (about 4 ms each): call it off the main
    /// thread, where waiting for a process would run other main-queue work
    /// in the middle of the caller's.
    public static func stateForThisApp() -> PermissionState {
        guard let global = run("--getglobalstate"), let blockAll = run("--getblockall"),
              let apps = run("--listapps") else { return .unknown }
        let paths = [Bundle.main.bundlePath, Bundle.main.executablePath].compactMap { $0 }
        return state(globalState: global, blockAll: blockAll, apps: apps, paths: paths)
    }

    /// From the three answers as macOS 13 and 15 word them (they differ in
    /// wording and spacing, not in language).
    static func state(globalState: String, blockAll: String, apps: String, paths: [String]) -> PermissionState {
        guard let range = globalState.range(of: #"State = (\d+)"#, options: .regularExpression),
              let number = Int(globalState[range].filter(\.isNumber)) else { return .unknown }
        if number == 0 { return .allowed }  // the firewall is off
        if blockAll.lowercased().contains("enabled") { return .missing }  // "disabled" does not contain it
        return blockedApps(apps).contains(where: paths.contains) ? .missing : .allowed
    }

    /// The paths listed as blocked: each entry is "N : path" on one line and
    /// "(Allow incoming connections)" or "(Block incoming connections)" on the next.
    static func blockedApps(_ list: String) -> [String] {
        var blocked: [String] = []
        var path: String?
        for line in list.split(separator: "\n") {
            if let match = line.firstMatch(of: /^\s*\d+\s*:\s*(.*?)\s*$/) {
                path = String(match.1)
            } else if let current = path, line.contains("incoming connections") {
                if line.filter({ !$0.isWhitespace }).hasPrefix("(Block") { blocked.append(current) }
                path = nil
            }
        }
        return blocked
    }

    private static func run(_ argument: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = [argument]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
