import CoreAudio
import MicrophoneDriver
import XCTest

/// Drives the plug-in as macOS would, without installing it.
final class MicrophoneDriverTests: XCTestCase {
    private typealias Driver = UnsafeMutablePointer<UnsafeMutablePointer<AudioServerPlugInDriverInterface>?>
    private let microphone: AudioObjectID = 2, feed: AudioObjectID = 4
    /// The driver keeps its sound for as long as it is loaded, so each test
    /// uses times of its own, later than any before.
    nonisolated(unsafe) private static var time = 0.0

    private let driver: Driver = {
        let type = CFUUIDGetConstantUUIDWithBytes(nil, 0x44, 0x3A, 0xBA, 0xB8, 0xE7, 0xB3, 0x49, 0x1A,
                                                  0xB9, 0x85, 0xBE, 0xB9, 0x18, 0x70, 0x30, 0xDB)!
        let driver = RetargetMicrophone_Create(nil, type)!.assumingMemoryBound(to: UnsafeMutablePointer<AudioServerPlugInDriverInterface>?.self)
        return driver
    }()
    private var calls: AudioServerPlugInDriverInterface { driver.pointee!.pointee }

    override func setUp() { Self.time += 1_000_000 }

    private func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                          _ initial: T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var result = initial, size: UInt32 = 0
        withUnsafeMutableBytes(of: &result) {
            XCTAssertEqual(calls.GetPropertyData(driver, object, 0, &address, 0, nil, UInt32($0.count), &size, $0.baseAddress!), 0)
        }
        return result
    }

    private func play(_ frames: [Float], at offset: Double) {
        var cycle = AudioServerPlugInIOCycleInfo(), frames = frames
        cycle.mOutputTime.mSampleTime = Self.time + offset
        _ = calls.DoIOOperation(driver, feed, 5, 1, AudioServerPlugInIOOperation.writeMix.rawValue, UInt32(frames.count), &cycle, &frames, nil)
    }

    private func record(_ count: Int, at offset: Double) -> [Float] {
        var cycle = AudioServerPlugInIOCycleInfo(), frames = [Float](repeating: 9, count: count)
        cycle.mInputTime.mSampleTime = Self.time + offset
        _ = calls.DoIOOperation(driver, microphone, 3, 1, AudioServerPlugInIOOperation.readInput.rawValue, UInt32(count), &cycle, &frames, nil)
        return frames
    }

    func testRecordsWhatWasPlayedForTheSameTime() {
        play([1, 2, 3, 4], at: 0)
        XCTAssertEqual(record(4, at: 0), [1, 2, 3, 4])
        XCTAssertEqual(record(2, at: 1), [2, 3], "a second app reads the same sound")
    }

    func testIsSilentWhereNothingWasPlayed() {
        play([Float](repeating: 7, count: 65536), at: -65536)  // what the ring held before
        play([1, 1], at: 0)
        XCTAssertEqual(record(4, at: 0), [1, 1, 0, 0], "not played yet")
        play([5], at: 4)
        XCTAssertEqual(record(5, at: 0), [1, 1, 0, 0, 5], "a gap")
    }

    func testAGapDoesNotRepeatOldSound() {
        play([Float](repeating: 7, count: 65536), at: 0)
        play([1], at: 65536 + 10)
        XCTAssertEqual(record(11, at: 65536), [Float](repeating: 0, count: 10) + [1])
        XCTAssertEqual(record(1, at: 10), [0], "older than the ring, whose place now holds the 1")
    }

    func testOnlyTheMicrophoneIsOfferedToApps() {
        let input = kAudioObjectPropertyScopeInput, output = kAudioObjectPropertyScopeOutput
        XCTAssertEqual(value(microphone, kAudioDevicePropertyIsHidden, UInt32(9)), 0)
        XCTAssertEqual(value(feed, kAudioDevicePropertyIsHidden, UInt32(9)), 1)
        XCTAssertEqual(value(microphone, kAudioDevicePropertyDeviceCanBeDefaultDevice, UInt32(9), input), 1)
        XCTAssertEqual(value(microphone, kAudioDevicePropertyDeviceCanBeDefaultDevice, UInt32(9), output), 0)
        XCTAssertEqual(value(feed, kAudioDevicePropertyDeviceCanBeDefaultDevice, UInt32(9), output), 0, "never the speakers")
    }

    private func listed() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioPlugInPropertyDeviceList, mScope: 0, mElement: 0)
        var ids = [AudioObjectID](repeating: 0, count: 4), size: UInt32 = 0
        XCTAssertEqual(calls.GetPropertyData(driver, 1, 0, &address, 0, nil, 16, &size, &ids), 0)
        return Array(ids.prefix(Int(size) / 4))
    }

    /// Without it an app could be left with a silent microphone.
    func testIsListedOnlyWhileSomethingPlaysIntoTheFeed() {
        // Only the one call the driver makes; it runs on a thread of the driver's.
        var host = AudioServerPlugInHostInterface(
            PropertiesChanged: { _, _, _, _ in MicrophoneDriverTests.told.signal(); return 0 },
            CopyFromStorage: { _, _, _ in 0 }, WriteToStorage: { _, _, _ in 0 }, DeleteFromStorage: { _, _ in 0 },
            RequestDeviceConfigurationChange: { _, _, _, _ in 0 })
        withUnsafePointer(to: &host) { host in
            _ = calls.Initialize(driver, host)
            XCTAssertEqual(listed(), [feed])
            _ = calls.StartIO(driver, feed, 1)
            XCTAssertEqual(Self.told.wait(timeout: .now() + 5), .success, "macOS is told that it came")
            XCTAssertEqual(listed(), [feed, microphone])
            _ = calls.StopIO(driver, feed, 1)
            XCTAssertEqual(Self.told.wait(timeout: .now() + 5), .success, "and that it went")
            XCTAssertEqual(listed(), [feed])
        }
    }
    private static let told = DispatchSemaphore(value: 0)
}
