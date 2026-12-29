import XCTest
@testable import AppSupport

/// socketfilterfw's answers, as macOS 13.7 (the iMac) and 15.7 print them.
final class FirewallTests: XCTestCase {
    static let receiver = "/Applications/Retarget Receiver.app"
    static let executable = receiver + "/Contents/MacOS/retarget-receiver"

    static let on13 = "Firewall is enabled. (State = 1) \n"
    static let on15 = "Firewall is enabled. (State = 1)\n"
    static let off15 = "Firewall is disabled. (State = 0)\n"
    static let blockAllOff13 = "Block all DISABLED! \n"
    static let blockAllOn13 = "Block all ENABLED! \n"
    static let blockAllOff15 = "Firewall has block all state set to disabled.\n"
    static let blockAllOn15 = "Firewall has block all state set to enabled.\n"

    static func list13(_ verdict: String) -> String {
        "ALF: total number of apps = 2 \n\n1 :  /Applications/Dropbox.app \n \t ( Allow incoming connections ) \n\n"
            + "2 :  \(receiver) \n \t ( \(verdict) incoming connections ) \n\n"
    }

    static func list15(_ verdict: String, path: String = receiver) -> String {
        "Total number of apps = 2 \n1 : /Applications/Dropbox.app \n             (Allow incoming connections)\n"
            + "2 : \(path) \n             (\(verdict) incoming connections)\n"
    }

    func state(_ global: String, _ blockAll: String, _ apps: String) -> PermissionState {
        Firewall.state(globalState: global, blockAll: blockAll, apps: apps,
                       paths: [Self.receiver, Self.executable])
    }

    func testAllowedOrNotListedIsFine() {
        XCTAssertEqual(state(Self.on13, Self.blockAllOff13, Self.list13("Allow")), .allowed)
        XCTAssertEqual(state(Self.on15, Self.blockAllOff15, Self.list15("Allow")), .allowed)
        XCTAssertEqual(state(Self.on15, Self.blockAllOff15, "Total number of apps = 0 \n"), .allowed)
    }

    func testBlockedIsMissing() {
        XCTAssertEqual(state(Self.on13, Self.blockAllOff13, Self.list13("Block")), .missing)
        XCTAssertEqual(state(Self.on15, Self.blockAllOff15, Self.list15("Block")), .missing)
    }

    func testBlockedByExecutablePathIsMissing() {
        XCTAssertEqual(state(Self.on15, Self.blockAllOff15, Self.list15("Block", path: Self.executable)), .missing)
    }

    func testOtherAppsBlockedIsFine() {
        XCTAssertEqual(state(Self.on15, Self.blockAllOff15, Self.list15("Block", path: "/Applications/Other.app")),
                       .allowed)
    }

    func testBlockAllIsMissing() {
        XCTAssertEqual(state(Self.on13, Self.blockAllOn13, Self.list13("Allow")), .missing)
        XCTAssertEqual(state(Self.on15, Self.blockAllOn15, Self.list15("Allow")), .missing)
    }

    func testFirewallOffIsFine() {
        XCTAssertEqual(state(Self.off15, Self.blockAllOn15, Self.list15("Block")), .allowed)
    }

    func testUnreadableIsUnknown() {
        XCTAssertEqual(state("", Self.blockAllOff15, Self.list15("Allow")), .unknown)
    }
}
