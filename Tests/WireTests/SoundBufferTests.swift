import XCTest
@testable import Wire

final class SoundBufferTests: XCTestCase {
    private func read(_ buffer: SoundBuffer, _ count: Int) -> [Float] {
        var out = [Float](repeating: 9, count: count)
        out.withUnsafeMutableBufferPointer { buffer.read(into: $0.baseAddress!, count: count) }
        return out
    }

    func testIsSilentUntilEnoughIsInThenPlaysFromTheStart() {
        let buffer = SoundBuffer(target: 100)
        buffer.write([Int16](repeating: 16384, count: 99))
        XCTAssertEqual(read(buffer, 10), [Float](repeating: 0, count: 10))
        buffer.write([16384])
        XCTAssertEqual(read(buffer, 10), [Float](repeating: 0.5, count: 10))
    }

    func testIsSilentAfterRunningDryAndAfterAReset() {
        let buffer = SoundBuffer(target: 100)
        buffer.write([Int16](repeating: 16384, count: 100))
        XCTAssertEqual(read(buffer, 200).suffix(90), ArraySlice([Float](repeating: 0, count: 90)))
        buffer.write([Int16](repeating: 16384, count: 100))
        XCTAssertEqual(read(buffer, 1), [0.5])
        buffer.reset()
        XCTAssertEqual(read(buffer, 1), [0])
    }

    /// Clocks 0.2 % apart, far more than real ones, for long enough that
    /// three times `target` would pile up or run short without the correction.
    func testTheDelayStaysTheSameWhateverTheClocksDo() {
        for drift in [-0.002, 0.002] {
            let buffer = SoundBuffer(target: 192)
            var due = 0.0, silent = 0
            for step in 0..<6000 {
                due += 48 * (1 + drift)
                let count = Int(due)
                due -= Double(count)
                buffer.write([Int16](repeating: 16384, count: count))
                let out = read(buffer, 48)
                if step > 10 { silent += out.lazy.filter { $0 != 0.5 }.count }
            }
            XCTAssertEqual(silent, 0)
            XCTAssertEqual(Double(buffer.fill), 192, accuracy: 100)
        }
    }

    func testAfterAStallOnlyTheNewestIsKept() {
        let buffer = SoundBuffer(target: 100)
        for _ in 0..<50 { buffer.write([Int16](repeating: 1, count: 20)) }
        XCTAssertLessThanOrEqual(buffer.fill, 400)
    }
}
