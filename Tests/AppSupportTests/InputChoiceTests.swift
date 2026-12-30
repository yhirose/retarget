import XCTest
@testable import AppSupport

final class InputChoiceTests: XCTestCase {
    func testFollowsTheLid() {
        XCTAssertEqual(InputChoice.wanted(current: .builtIn, lidClosed: true, connected: true), .retarget)
        XCTAssertEqual(InputChoice.wanted(current: .retarget, lidClosed: false, connected: true), .builtIn)
        XCTAssertEqual(InputChoice.wanted(current: .retarget, lidClosed: true, connected: true), .retarget)
    }

    /// Nobody would hear the other Mac's microphone then.
    func testNotWithoutTheOtherMac() {
        XCTAssertEqual(InputChoice.wanted(current: .builtIn, lidClosed: true, connected: false), .builtIn)
        XCTAssertEqual(InputChoice.wanted(current: .retarget, lidClosed: true, connected: false), .builtIn)
    }

    func testLeavesAnotherMicrophoneAlone() {
        for lidClosed in [true, false, nil] {
            for connected in [true, false] {
                XCTAssertEqual(InputChoice.wanted(current: .other, lidClosed: lidClosed, connected: connected), .other)
            }
        }
    }

    func testLeavesTheChoiceToTheUserWithoutALid() {
        XCTAssertEqual(InputChoice.wanted(current: .retarget, lidClosed: nil, connected: true), .retarget)
        XCTAssertEqual(InputChoice.wanted(current: .builtIn, lidClosed: nil, connected: true), .builtIn)
    }

    func testIsOfferedOnlyWhileNeeded() {
        XCTAssertTrue(InputChoice.isOffered(lidClosed: true, connected: true, inUse: false))
        XCTAssertFalse(InputChoice.isOffered(lidClosed: false, connected: true, inUse: false))
        XCTAssertFalse(InputChoice.isOffered(lidClosed: true, connected: false, inUse: false))
        XCTAssertTrue(InputChoice.isOffered(lidClosed: nil, connected: true, inUse: false), "no lid to go by")
        XCTAssertTrue(InputChoice.isOffered(lidClosed: false, connected: true, inUse: true), "opened while talking")
    }
}
