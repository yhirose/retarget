import CoreGraphics
import Darwin
import Foundation
@testable import Wire
import XCTest

final class FittedRectTests: XCTestCase {
    func testSameAspectFillsBounds() {
        XCTAssertEqual(fittedRect(content: CGSize(width: 5120, height: 2880), in: CGSize(width: 2560, height: 1440)),
                       CGRect(x: 0, y: 0, width: 2560, height: 1440))
    }

    func testNarrowerContentIsPillarboxed() {
        XCTAssertEqual(fittedRect(content: CGSize(width: 100, height: 100), in: CGSize(width: 300, height: 100)),
                       CGRect(x: 100, y: 0, width: 100, height: 100))
    }
}

/// Runs both ends of the wire format over a connected socket pair.
final class ProtocolTests: XCTestCase {
    private var ends: [Int32] = [-1, -1]

    override func setUpWithError() throws {
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
    }

    override func tearDown() {
        ends.forEach { close($0) }
    }

    func testHello() throws {
        try sendHello(ends[0], width: 5120, height: 2880)
        let hello = try XCTUnwrap(try receiveHello(ends[1]))
        XCTAssertEqual(hello.width, 5120)
        XCTAssertEqual(hello.height, 2880)
    }

    private func send(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try sendAll(ends[0], $0.baseAddress!, $0.count) }
    }

    /// "FRM4", the rect count, the flags, the frame number, the payload size,
    /// then the rects.
    func testFrameHeader() throws {
        let header = FrameHeader(frameNumber: 0x0102_0304_0506_0708,
                                 rects: [PixelRect(x: 2, y: 4, width: 6, height: 8),
                                         PixelRect(x: 5118, y: 2878, width: 2, height: 2)])
        let bytes = header.encoded()
        XCTAssertEqual(Array(bytes[0..<4]), Array("FRM4".utf8))
        XCTAssertEqual(bytes.count, 24 + 2 * 8)
        try send(bytes)
        XCTAssertEqual(try receiveFrameHeader(ends[1]), header)
    }

    func testKeepAliveIsAFrameWithoutRects() throws {
        try send(FrameHeader(frameNumber: 7).encoded())
        let received = try XCTUnwrap(try receiveFrameHeader(ends[1]))
        XCTAssertTrue(received.isKeepAlive)
        XCTAssertEqual(received.payloadBytes, 0)
        XCTAssertFalse(FrameHeader(frameNumber: 8, rects: [PixelRect(x: 0, y: 0, width: 2, height: 2)]).isKeepAlive)
    }

    func testFrameHeaderRejectsAPayloadThatDoesNotMatchItsRects() throws {
        var bytes = FrameHeader(frameNumber: 1, rects: [PixelRect(x: 0, y: 0, width: 2, height: 2)]).encoded()
        bytes[16] = 7  // payloadBytes
        try send(bytes)
        XCTAssertThrowsError(try receiveFrameHeader(ends[1]))
    }

    /// A frame from the version that could also move pixels on the receiver.
    func testRejectsAFrameWithMoves() throws {
        var frame = [UInt8](repeating: 0, count: 24)  // a keep-alive then: no rects, no moves
        frame[0...3] = [0x46, 0x52, 0x4D, 0x32]  // "FRM2"
        try send(frame)
        XCTAssertThrowsError(try receiveFrameHeader(ends[1]))
    }

    /// Every frame, keep-alives included, says whether the microphone is wanted.
    func testFramesSayWhetherTheMicrophoneIsWanted() throws {
        for rects in [[], [PixelRect(x: 0, y: 0, width: 2, height: 2)]] {
            for wanted in [true, false] {
                try send(FrameHeader(frameNumber: 1, rects: rects, wantsMicrophone: wanted).encoded())
                XCTAssertEqual(try receiveFrameHeader(ends[1])?.wantsMicrophone, wanted)
            }
        }
    }

    func testSoundBetweenOtherMessages() throws {
        let sound = SoundMessage(samples: [0, 1, -1, .max, .min])
        XCTAssertEqual(sound.encoded(), [3, 10, 0, 0, 0, 0, 0, 1, 0, 0xFF, 0xFF, 0xFF, 0x7F, 0, 0x80])
        try send(sound.encoded() + SoundMessage(samples: []).encoded() + [Wire.ackType])
        guard case .sound(sound) = try receiveReverseMessage(ends[1]) else { return XCTFail("expected the sound") }
        guard case .sound(SoundMessage(samples: [])) = try receiveReverseMessage(ends[1]) else { return XCTFail("expected no samples") }
        guard case .ack = try receiveReverseMessage(ends[1]) else { return XCTFail("expected ack") }
    }

    func testRejectsAnOlderVersion() throws {
        var hello = [UInt8](repeating: 0, count: Wire.helloSize)
        hello[0...3] = [0x49, 0x4D, 0x44, 0x32]  // "IMD2", the last hello from before the rename
        try send(hello)
        XCTAssertThrowsError(try receiveHello(ends[1]))
        hello[0...3] = [0x52, 0x54, 0x47, 0x31]  // "RTG1", the version that could move pixels
        try send(hello)
        XCTAssertThrowsError(try receiveHello(ends[1]))
    }

    func testAckAndInputInterleaved() throws {
        let event = Data((0..<300).map { UInt8($0 & 0xff) })
        let input = InputMessage(event: event)
        let bytes = [Wire.ackType] + input.encoded() + [Wire.ackType]
        try bytes.withUnsafeBytes { try sendAll(ends[0], $0.baseAddress!, $0.count) }

        guard case .ack = try receiveReverseMessage(ends[1]) else { return XCTFail("expected ack") }
        guard case .input(let received) = try receiveReverseMessage(ends[1]) else { return XCTFail("expected input") }
        XCTAssertEqual(received.event, event)
        guard case .ack = try receiveReverseMessage(ends[1]) else { return XCTFail("expected ack") }
    }

    func testCleanEOFIsNil() throws {
        shutdown(ends[0], SHUT_WR)
        XCTAssertNil(try receiveReverseMessage(ends[1]))
        XCTAssertNil(try receiveFrameHeader(ends[1]))
    }
}

final class PayloadCursorTests: XCTestCase {
    private let a = PixelRect(x: 0, y: 0, width: 4, height: 4)  // Y 16 bytes, CbCr 8
    private let b = PixelRect(x: 8, y: 2, width: 2, height: 2)  // Y 4 bytes, CbCr 2

    func testHandsOutNothingBeforeARowIsComplete() {
        var cursor = PayloadCursor(rects: [a])
        XCTAssertEqual(cursor.advance(to: 3), [])
        XCTAssertFalse(cursor.isComplete)
    }

    func testHandsOutWholeRowsOnlyOnce() {
        var cursor = PayloadCursor(rects: [a])
        XCTAssertEqual(cursor.advance(to: 9), [RowRun(rect: a, chroma: false, firstRow: 0, rows: 2, payloadOffset: 0)])
        XCTAssertEqual(cursor.advance(to: 12), [RowRun(rect: a, chroma: false, firstRow: 2, rows: 1, payloadOffset: 8)])
    }

    func testFollowsLumaThenChromaThenTheNextRect() {
        var cursor = PayloadCursor(rects: [a, b])
        XCTAssertEqual(cursor.advance(to: a.payloadBytes + b.payloadBytes), [
            RowRun(rect: a, chroma: false, firstRow: 0, rows: 4, payloadOffset: 0),
            RowRun(rect: a, chroma: true, firstRow: 0, rows: 2, payloadOffset: 16),
            RowRun(rect: b, chroma: false, firstRow: 0, rows: 2, payloadOffset: 24),
            RowRun(rect: b, chroma: true, firstRow: 0, rows: 1, payloadOffset: 28),
        ])
        XCTAssertTrue(cursor.isComplete)
    }

    func testSplitsAcrossAPlaneBoundary() {
        var cursor = PayloadCursor(rects: [a])
        _ = cursor.advance(to: 12)
        XCTAssertEqual(cursor.advance(to: 20), [
            RowRun(rect: a, chroma: false, firstRow: 3, rows: 1, payloadOffset: 12),
            RowRun(rect: a, chroma: true, firstRow: 0, rows: 1, payloadOffset: 16),
        ])
    }

    func testCoversTheWholePayloadExactlyOnce() {
        let rects = [a, b, PixelRect(x: 0, y: 10, width: 6, height: 6)]
        let total = rects.reduce(0) { $0 + $1.payloadBytes }
        var cursor = PayloadCursor(rects: rects)
        var covered = 0
        for received in stride(from: 0, through: total, by: 5) + [total] {
            for run in cursor.advance(to: received) {
                XCTAssertEqual(run.payloadOffset, covered)
                covered += run.rows * run.bytesPerRow
            }
        }
        XCTAssertEqual(covered, total)
        XCTAssertTrue(cursor.isComplete)
    }
}

final class PhaseStatsTests: XCTestCase {
    func testSummarizesBytesPerFrame() {
        var stats = PhaseStats("a", window: 0.05)
        XCTAssertNil(stats.add(bytes: 1_000_000, 1))
        Thread.sleep(forTimeInterval: 0.06)
        let result = stats.add(bytes: 3_000_000, 1)
        XCTAssertTrue(result?.summary.contains("2.00 MB/frame") == true, result?.summary ?? "nil")
    }
}

final class MovedPointerTests: XCTestCase {
    // A built-in screen with a larger one to its right, tops aligned.
    private let left = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let right = CGRect(x: 1512, y: 0, width: 2560, height: 1440)

    func testMovesWithinADisplay() {
        XCTAssertEqual(movedPointer(from: CGPoint(x: 100, y: 100), by: CGVector(dx: 5, dy: -3), within: [left, right]),
                       CGPoint(x: 105, y: 97))
    }

    func testCrossesToTheNextDisplay() {
        XCTAssertEqual(movedPointer(from: CGPoint(x: 1510, y: 500), by: CGVector(dx: 10, dy: 0), within: [left, right]),
                       CGPoint(x: 1520, y: 500))
    }

    func testStopsAtAnOuterEdge() {
        XCTAssertEqual(movedPointer(from: CGPoint(x: 4000, y: 10), by: CGVector(dx: 500, dy: -50), within: [left, right]),
                       CGPoint(x: 4071, y: 0))
    }

    func testSlidesAlongAnEdgeWithNoDisplayBeyond() {
        // Below the shorter screen there is nothing: stay on it, keep moving sideways.
        XCTAssertEqual(movedPointer(from: CGPoint(x: 700, y: 980), by: CGVector(dx: 30, dy: 40), within: [left, right]),
                       CGPoint(x: 730, y: 981))
    }
}

final class PayloadSegmentsTests: XCTestCase {
    func testFullWidthRowsWithoutPaddingAreOneRunPerPlane() {
        let rect = PixelRect(x: 0, y: 4, width: 8, height: 4)
        XCTAssertEqual(payloadSegments([rect], lumaStride: 8, chromaStride: 8), [
            PlaneSegment(plane: 0, offset: 32, length: 32),
            PlaneSegment(plane: 1, offset: 16, length: 16),
        ])
    }

    func testPaddedOrPartialRowsAreOneRunEach() {
        let rect = PixelRect(x: 2, y: 0, width: 4, height: 2)
        XCTAssertEqual(payloadSegments([rect], lumaStride: 16, chromaStride: 16), [
            PlaneSegment(plane: 0, offset: 2, length: 4),
            PlaneSegment(plane: 0, offset: 18, length: 4),
            PlaneSegment(plane: 1, offset: 2, length: 4),
        ])
    }

    func testMatchesThePayloadLayout() {
        let rects = [PixelRect(x: 0, y: 0, width: 4, height: 4), PixelRect(x: 4, y: 2, width: 2, height: 2)]
        let segments = payloadSegments(rects, lumaStride: 8, chromaStride: 8)
        XCTAssertEqual(segments.reduce(0) { $0 + $1.length }, rects.reduce(0) { $0 + $1.payloadBytes })
        XCTAssertEqual(segments.map(\.plane), [0, 0, 0, 0, 1, 1, 0, 0, 1])
    }
}

final class VectoredSendTests: XCTestCase {
    /// More segments than one sendmsg takes, through a socket buffer far
    /// smaller than the message, so batches and partial sends both happen.
    func testSendsManySegmentsInOrder() throws {
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        defer { ends.forEach { close($0) } }
        let lengths = (0..<3000).map { 1 + $0 % 97 }
        let total = lengths.reduce(0, +)
        let source = UnsafeMutableRawBufferPointer.allocate(byteCount: total, alignment: 1)
        let received = UnsafeMutableRawBufferPointer.allocate(byteCount: total, alignment: 1)
        defer { source.deallocate(); received.deallocate() }
        for i in 0..<total { source[i] = UInt8(i % 251) }
        var segments: [UnsafeRawBufferPointer] = []
        var offset = 0
        for length in lengths {
            segments.append(UnsafeRawBufferPointer(rebasing: source[offset..<(offset + length)]))
            offset += length
        }
        let done = DispatchSemaphore(value: 0)
        Thread { [end = ends[1]] in
            _ = try? recvAll(end, received.baseAddress!, total)
            done.signal()
        }.start()
        try sendAll(ends[0], segments)
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(memcmp(source.baseAddress!, received.baseAddress!, total) == 0)
    }

    func testContinuesASegmentSentInPart() {
        let base = UnsafeMutableRawPointer.allocate(byteCount: 10, alignment: 1)
        defer { base.deallocate() }
        var vectors = [iovec(iov_base: base, iov_len: 3), iovec(iov_base: base + 3, iov_len: 5),
                       iovec(iov_base: base + 8, iov_len: 2)]
        var next = 0
        skipSent(4, in: &vectors, from: &next)
        XCTAssertEqual(next, 1)
        XCTAssertEqual(vectors[1].iov_base, base + 4)
        XCTAssertEqual(vectors[1].iov_len, 4)
        skipSent(4, in: &vectors, from: &next)
        XCTAssertEqual(next, 2)
        XCTAssertEqual(vectors[2].iov_len, 2)
    }
}

/// A 4:2:0 picture in test memory, with padded rows like a capture buffer.
private final class TestPicture {
    let width: Int, height: Int, stride: Int
    var luma: [UInt8], chroma: [UInt8]

    private init(width: Int, height: Int, stride: Int, luma: [UInt8], chroma: [UInt8]) {
        self.width = width; self.height = height; self.stride = stride
        self.luma = luma; self.chroma = chroma
    }

    convenience init(width: Int, height: Int, seed: UInt64, padding: Int = 16) {
        let stride = width + padding
        self.init(width: width, height: height, stride: stride, luma: [UInt8](repeating: 0, count: stride * height),
                  chroma: [UInt8](repeating: 0, count: stride * height / 2))
        repaint(pairs: 0..<(height / 2), seed: seed)
    }

    func copy() -> TestPicture { TestPicture(width: width, height: height, stride: stride, luma: luma, chroma: chroma) }

    /// The same visible pixels in rows of another length, padded with `junk`.
    func restrided(padding: Int, junk: UInt8) -> TestPicture {
        let out = TestPicture(width: width, height: height, stride: width + padding,
                              luma: [UInt8](repeating: junk, count: (width + padding) * height),
                              chroma: [UInt8](repeating: junk, count: (width + padding) * height / 2))
        out.copyRows(lumaFrom: self, 0, to: 0, count: height, x: 0, width: width)
        out.copyRows(chromaFrom: self, 0, to: 0, count: height / 2, x: 0, width: width)
        return out
    }

    /// Row pairs `pairs` take what the row pairs from `source` on held in `old`.
    func scroll(pairs: Range<Int>, from source: Int, of old: TestPicture) {
        for (i, p) in pairs.enumerated() {
            copyRows(lumaFrom: old, 2 * (source + i), to: 2 * p, count: 2, x: 0, width: stride)
            copyRows(chromaFrom: old, source + i, to: p, count: 1, x: 0, width: stride)
        }
    }

    private func copyRows(lumaFrom source: TestPicture, _ from: Int, to: Int, count: Int, x: Int, width: Int) {
        source.luma.withUnsafeBytes { s in
            luma.withUnsafeMutableBytes { d in
                for row in 0..<count {
                    memmove(d.baseAddress! + (to + row) * stride + x, s.baseAddress! + (from + row) * source.stride + x, width)
                }
            }
        }
    }

    private func copyRows(chromaFrom source: TestPicture, _ from: Int, to: Int, count: Int, x: Int, width: Int) {
        source.chroma.withUnsafeBytes { s in
            chroma.withUnsafeMutableBytes { d in
                for row in 0..<count {
                    memmove(d.baseAddress! + (to + row) * stride + x, s.baseAddress! + (from + row) * source.stride + x, width)
                }
            }
        }
    }

    /// Fills row pairs [from, to) with new noise, or with one value.
    func repaint(pairs: Range<Int>, seed: UInt64, value: UInt8? = nil) {
        var state = seed | 1
        func fill(_ row: UnsafeMutableRawPointer) {
            for i in Swift.stride(from: 0, to: width, by: 8) {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let word = value.map { UInt64($0) &* 0x0101_0101_0101_0101 } ?? state
                withUnsafeBytes(of: word) { row.advanced(by: i).copyMemory(from: $0.baseAddress!, byteCount: min(8, width - i)) }
            }
        }
        luma.withUnsafeMutableBytes { luma in
            chroma.withUnsafeMutableBytes { chroma in
                for p in pairs {
                    fill(luma.baseAddress! + 2 * p * stride)
                    fill(luma.baseAddress! + (2 * p + 1) * stride)
                    fill(chroma.baseAddress! + p * stride)
                }
            }
        }
    }

    func withPicture<T>(_ body: (Picture420) -> T) -> T {
        luma.withUnsafeBytes { y in
            chroma.withUnsafeBytes { c in
                body(Picture420(luma: y.baseAddress!, lumaStride: stride, chroma: c.baseAddress!, chromaStride: stride))
            }
        }
    }

    /// What a receiver showing this picture shows after it gets `rects` of `new`.
    func applying(_ rects: [PixelRect], pixelsFrom new: TestPicture) -> TestPicture {
        let out = copy()
        for r in rects {
            out.copyRows(lumaFrom: new, r.y, to: r.y, count: r.height, x: r.x, width: r.width)
            out.copyRows(chromaFrom: new, r.y / 2, to: r.y / 2, count: r.height / 2, x: r.x, width: r.width)
        }
        return out
    }

    func sameVisiblePixels(as other: TestPicture) -> Bool {
        func same(_ a: [UInt8], _ b: [UInt8], rows: Int) -> Bool {
            a.withUnsafeBytes { a in
                b.withUnsafeBytes { b in
                    (0..<rows).allSatisfy {
                        memcmp(a.baseAddress! + $0 * stride, b.baseAddress! + $0 * other.stride, width) == 0
                    }
                }
            }
        }
        return same(luma, other.luma, rows: height) && same(chroma, other.chroma, rows: height / 2)
    }
}

final class ChangedRectsTests: XCTestCase {
    private let width = 64, height = 256

    private func changes(_ old: TestPicture?, _ new: TestPicture) -> [PixelRect] {
        new.withPicture { n in
            if let old { return old.withPicture { o in changedRects(from: o, to: n, width: new.width, height: new.height) } }
            return changedRects(from: nil, to: n, width: new.width, height: new.height)
        }
    }

    private var whole: PixelRect { PixelRect(x: 0, y: 0, width: width, height: height) }

    func testAPictureThatDidNotChangeSendsNothing() {
        let old = TestPicture(width: width, height: height, seed: 1)
        XCTAssertEqual(changes(old, old.copy()), [])
    }

    func testWithNothingToCompareWithAllOfItIsSent() {
        XCTAssertEqual(changes(nil, TestPicture(width: width, height: height, seed: 1)), [whole])
    }

    /// Capture buffers have padded rows, and two of them need not have rows
    /// of the same length: only the visible bytes count, each picture's at
    /// its own stride.
    func testOnlyTheVisiblePixelsAreCompared() {
        let old = TestPicture(width: 18, height: 8, seed: 1)
        let new = old.restrided(padding: 30, junk: 0xA5)
        XCTAssertEqual(changes(old, new), [])
        new.luma[5 * new.stride + 17] &+= 1
        XCTAssertEqual(changes(old, new), [PixelRect(x: 16, y: 4, width: 2, height: 2)])
    }

    /// Any one byte changed, in either plane, anywhere, is found, and is sent
    /// as the smallest rect that holds it: two by two pixels. Widths that are
    /// and are not a multiple of 8, one wider than the 64 bytes skipped at a
    /// time, and rows with junk after the pixels.
    func testEveryByteOfThePictureIsCompared() {
        for (w, h) in [(16, 8), (18, 8), (6, 4), (200, 4)] {
            let old = TestPicture(width: w, height: h, seed: 3, padding: 6)
            for (plane, rows) in [("luma", h), ("chroma", h / 2)] {
                for row in 0..<rows {
                    for x in 0..<w {
                        let new = old.copy()
                        if plane == "luma" { new.luma[row * new.stride + x] &+= 1 } else { new.chroma[row * new.stride + x] &+= 1 }
                        let pair = plane == "luma" ? row / 2 : row
                        XCTAssertEqual(changes(old, new), [PixelRect(x: x & ~1, y: 2 * pair, width: 2, height: 2)],
                                       "\(w)x\(h) \(plane) row \(row) x \(x)")
                    }
                }
            }
        }
    }

    func testRowsThatDidNotChangeAreLeftOut() {
        let old = TestPicture(width: width, height: height, seed: 1)
        let new = old.copy()
        new.repaint(pairs: 50..<55, seed: 2)
        XCTAssertEqual(changes(old, new), [PixelRect(x: 0, y: 100, width: width, height: 10)])
    }

    /// The columns of a rect take in every row of it: both rows of Y and the
    /// row of CbCr of a pair, and every pair of a stretch.
    func testARectIsAsWideAsTheColumnsThatChangedInIt() {
        let old = TestPicture(width: width, height: height, seed: 1)
        let new = old.copy()
        new.luma[20 * new.stride + 30] &+= 1  // pair 10
        new.luma[21 * new.stride + 10] &+= 1
        new.chroma[10 * new.stride + 21] &+= 1
        new.chroma[11 * new.stride + 50] &+= 1  // pair 11
        XCTAssertEqual(changes(old, new), [PixelRect(x: 10, y: 20, width: 42, height: 4)])
    }

    func testChangesCloseTogetherAreOneRect() {
        let old = TestPicture(width: width, height: height, seed: 1)
        let new = old.copy()
        new.luma[20 * new.stride + 4] &+= 1  // pair 10
        new.luma[28 * new.stride + 40] &+= 1  // pair 14: three unchanged pairs between
        XCTAssertEqual(changes(old, new), [PixelRect(x: 4, y: 20, width: 38, height: 10)])
    }

    func testChangesFarApartAreSeparateRects() {
        let old = TestPicture(width: width, height: height, seed: 1)
        let new = old.copy()
        new.luma[20 * new.stride + 4] &+= 1  // pair 10
        new.luma[30 * new.stride + 40] &+= 1  // pair 15: four unchanged pairs between
        XCTAssertEqual(changes(old, new), [PixelRect(x: 4, y: 20, width: 2, height: 2),
                                           PixelRect(x: 40, y: 30, width: 2, height: 2)])
    }

    /// Nothing is moved on the receiver: what scrolled is sent again.
    func testAScrolledPictureIsSentAsPixels() {
        let old = TestPicture(width: width, height: height, seed: 1)
        let new = old.copy()
        new.scroll(pairs: 0..<120, from: 8, of: old)  // up by 16 rows
        new.repaint(pairs: 120..<128, seed: 2)
        XCTAssertEqual(changes(old, new), [whole])
    }

    /// Scrolls, fixed bars, blank stretches, scattered edits and single
    /// changed bytes, half of them against a picture with rows of another
    /// length: what the receiver ends up with must always be exactly the new
    /// picture, sent as even rects from top to bottom.
    func testTheReceiverAlwaysEndsUpWithTheNewPicture() {
        for seed in UInt64(1)...40 {
            var state = seed
            func next(_ n: Int) -> Int {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Int(state >> 33) % n
            }
            let old = TestPicture(width: width, height: height, seed: seed)
            old.repaint(pairs: 40..<(40 + next(30)), seed: 0, value: 255)  // a blank stretch
            var new = old.copy()
            let top = next(20), shift = next(40) - 20
            let range = (top + max(0, -shift))..<(128 - max(0, shift))
            new.scroll(pairs: range, from: range.lowerBound + shift, of: old)
            for _ in 0..<next(4) {
                let p = next(120)
                new.repaint(pairs: p..<(p + 1 + next(8)), seed: seed &+ UInt64(p))
            }
            for _ in 0..<next(6) {  // single bytes, like a blinking caret: any row, either plane
                let row = next(height), x = next(width)
                if next(2) == 0 { new.luma[row * new.stride + x] &+= 1 } else { new.chroma[row / 2 * new.stride + x] &+= 1 }
            }
            if seed % 2 == 0 { new = new.restrided(padding: 40, junk: UInt8(seed)) }
            let rects = changes(old, new)
            var below = 0
            for r in rects {
                XCTAssertTrue(r.x % 2 == 0 && r.y % 2 == 0 && r.width % 2 == 0 && r.height % 2 == 0, "seed \(seed) \(r)")
                XCTAssertTrue(r.x >= 0 && r.width > 0 && r.x + r.width <= width && r.height > 0 && r.y + r.height <= height,
                              "seed \(seed) \(r)")
                XCTAssertGreaterThanOrEqual(r.y, below, "seed \(seed)")
                below = r.y + r.height
            }
            XCTAssertTrue(old.applying(rects, pixelsFrom: new).sameVisiblePixels(as: new), "seed \(seed)")
        }
    }
}

final class LinkMonitorTests: XCTestCase {
    func testAnInterfaceThatDoesNotExistHasNoLink() throws {
        XCTAssertFalse(try XCTUnwrap(LinkMonitor(interface: "nosuch0") { _ in }).isUp)
    }
}

final class ConnectionInterfaceTests: XCTestCase {
    /// The port the system chose for a listener on port 0.
    private func port(of listener: Int32) -> Int {
        var address = sockaddr_in6()
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        return Int(UInt16(bigEndian: address.sin6_port))
    }

    /// What isConnection(_:over:) says at the accepting end of a loopback
    /// connection to `host`.
    private func connection(to host: String, isOver interface: String) throws -> Bool {
        let listener = try tcpListen(port: 0)
        defer { close(listener) }
        let client = try tcpConnect(host: host, port: port(of: listener))
        defer { close(client) }
        let server = try tcpAccept(listener)
        defer { close(server) }
        return isConnection(server, over: interface)
    }

    func testALinkLocalConnectionIsOverItsInterfaceOnly() throws {
        XCTAssertTrue(try connection(to: "fe80::1%lo0", isOver: "lo0"))
        XCTAssertFalse(try connection(to: "fe80::1%lo0", isOver: "nosuch0"))
    }

    /// Connections from ::1 and 127.0.0.1 arrive first and are refused (their
    /// clients see the socket closed); the link-local one on lo0 is accepted.
    func testAcceptsOnlyConnectionsOverTheInterface() throws {
        let listener = try tcpListen(port: 0)
        defer { close(listener) }
        let port = port(of: listener)
        let outsiders = try ["::1", "127.0.0.1"].map { try tcpConnect(host: $0, port: port) }
        defer { outsiders.forEach { close($0) } }
        let insider = try tcpConnect(host: "fe80::1%lo0", port: port)
        defer { close(insider) }

        var refusals = 0
        let server = try tcpAccept(listener, onlyOver: "lo0") { refusals += 1 }
        defer { close(server) }
        XCTAssertEqual(refusals, 2)
        XCTAssertTrue(isConnection(server, over: "lo0"))
        for fd in outsiders {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            XCTAssertEqual(poll(&ready, 1, 1000), 1)
            var byte: UInt8 = 0
            XCTAssertEqual(recv(fd, &byte, 1, MSG_DONTWAIT), 0)  // closed by the listener
        }
    }

    /// A peer that resets its connection before it is accepted (as anyone on
    /// the same Wi-Fi can) is skipped: accept neither fails nor leaks it, and
    /// returns the next connection.
    func testSkipsAConnectionResetBeforeItWasAccepted() throws {
        let listener = try tcpListen(port: 0)
        defer { close(listener) }
        let port = port(of: listener)
        let resetter = try tcpConnect(host: "::1", port: port)
        var abort = linger(l_onoff: 1, l_linger: 0)
        XCTAssertEqual(setsockopt(resetter, SOL_SOCKET, SO_LINGER, &abort, socklen_t(MemoryLayout<linger>.size)), 0)
        close(resetter)  // sends RST
        usleep(10_000)  // for it to arrive before the accept
        let insider = try tcpConnect(host: "fe80::1%lo0", port: port)
        defer { close(insider) }

        let server = try tcpAccept(listener, onlyOver: "lo0") {}
        defer { close(server) }
        XCTAssertEqual(send(server, [UInt8(1)], 1, 0), 1)
        var byte: UInt8 = 0
        XCTAssertEqual(recv(insider, &byte, 1, 0), 1)  // the connection returned is the live one
    }

    func testOtherConnectionsAreOverNone() throws {
        XCTAssertFalse(try connection(to: "::1", isOver: "lo0"))
        XCTAssertFalse(try connection(to: "127.0.0.1", isOver: "lo0"))
        XCTAssertFalse(try connection(to: "::1", isOver: "nosuch0"))
    }
}

final class CompatibilityTests: XCTestCase {
    /// Installed versions read this: the magics as on the wire, which change
    /// with any message format, in a form that never changes.
    func testProtocolID() {
        XCTAssertEqual(Wire.protocolID, "RTG2.FRM4")
    }

    /// The bytes installed versions read: the keys and the comma never change.
    func testTXTRecordBytes() {
        let info = ReceiverInfo(accepts: ["RTG2.FRM3", "RTG3.FRM4"], version: "1.2")
        XCTAssertEqual(info.txtRecord, Array("\u{1B}accepts=RTG2.FRM3,RTG3.FRM4\u{0B}version=1.2".utf8))
    }

    func testTXTRecordRoundTrip() {
        let info = ReceiverInfo(accepts: ["RTG2.FRM3", "RTG3.FRM4"], version: "1.2")
        XCTAssertEqual(info.txtRecord.withUnsafeBytes { ReceiverInfo(txtRecord: $0) }, info)
    }

    /// A receiver from before 1.0 advertises no TXT: unknown, so tried as before.
    func testMissingKeysAreUnknownAndCompatible() {
        let info = [UInt8]().withUnsafeBytes { ReceiverInfo(txtRecord: $0) }
        XCTAssertNil(info.accepts)
        XCTAssertNil(info.version)
        XCTAssertTrue(info.isCompatible)
    }

    func testEmptyAcceptsIsUnknown() {
        XCTAssertNil(ReceiverInfo(accepts: [], version: "1.0").txtRecord.withUnsafeBytes { ReceiverInfo(txtRecord: $0) }.accepts)
    }

    func testCompatibleOnlyWhenOurProtocolIsAccepted() {
        XCTAssertTrue(ReceiverInfo(accepts: ["OLD1.OLD1", Wire.protocolID], version: "2.0").isCompatible)
        XCTAssertFalse(ReceiverInfo(accepts: ["RTG9.FRM9"], version: "2.0").isCompatible)
    }
}
