import Foundation

/// A 4:2:0 biplanar picture in memory: a Y plane and an interleaved CbCr
/// plane at half the height, each row of CbCr as many bytes wide as Y. Only
/// a view, and a read-only one: whoever makes one keeps the memory alive and
/// unchanged meanwhile.
public struct Picture420: @unchecked Sendable {
    public var luma: UnsafeRawPointer
    public var lumaStride: Int
    public var chroma: UnsafeRawPointer
    public var chromaStride: Int
    public init(luma: UnsafeRawPointer, lumaStride: Int, chroma: UnsafeRawPointer, chromaStride: Int) {
        self.luma = luma; self.lumaStride = lumaStride; self.chroma = chroma; self.chromaStride = chromaStride
    }
}

/// Row pairs that did not change, between two stretches that did, are sent
/// along with them when there are fewer than this many: a rect costs a table
/// entry and GPU copies of its own on the receiver.
let joinPairs = 4

/// What to send so that a receiver showing `old` shows `new`: the rects of
/// `new` that differ from `old`. `old` is nil when the receiver may show
/// anything: then all of it is sent.
///
/// The whole picture is compared, every time, byte for byte, two rows (one
/// row of CbCr) at a time. Each stretch of row pairs that differ becomes one
/// rect, as wide as the columns that differ anywhere in it; stretches fewer
/// than `joinPairs` unchanged pairs apart become one. Rects have even
/// positions and sizes (whole CbCr samples), go from top to bottom and never
/// overlap.
///
/// This is deliberately the plain method, and is to stay so: only the two
/// pictures go in (no hint from the OS about where things changed, and no
/// part of the picture is left out of the comparison); nothing is remembered
/// from one call to the next (no hashes or sums of pictures); `old` is only
/// read; and what comes out is only rects of `new`, sent as pixels (never
/// "copy this from there").
///
/// A limit of the rect shape: a stretch is as wide as the union of its rows,
/// so a tall narrow change at one side and a small one at the other side of
/// the same rows send everything in between.
public func changedRects(from old: Picture420?, to new: Picture420, width: Int, height: Int) -> [PixelRect] {
    precondition(width > 0 && height > 0 && width % 2 == 0 && height % 2 == 0, "4:2:0 pictures have even sizes")
    guard let old else { return [PixelRect(x: 0, y: 0, width: width, height: height)] }
    var rects: [PixelRect] = []
    var first = 0, last = -1, left = 0, right = 0  // the open stretch: pairs first...last, columns left..<right
    func close() {
        guard last >= first else { return }
        let x0 = left & ~1, x1 = (right + 1) & ~1  // whole CbCr samples
        rects.append(PixelRect(x: x0, y: 2 * first, width: x1 - x0, height: 2 * (last - first + 1)))
    }
    for p in 0..<(height / 2) {
        var lower = width, upper = 0  // the columns this pair differs in: lower..<upper; upper 0: none
        widen(&lower, &upper, old.luma + 2 * p * old.lumaStride, new.luma + 2 * p * new.lumaStride, width)
        widen(&lower, &upper, old.luma + (2 * p + 1) * old.lumaStride, new.luma + (2 * p + 1) * new.lumaStride, width)
        widen(&lower, &upper, old.chroma + p * old.chromaStride, new.chroma + p * new.chromaStride, width)
        guard upper > 0 else { continue }
        if last >= first, p - last <= joinPairs {
            left = min(left, lower); right = max(right, upper)
        } else {
            close()
            first = p; left = lower; right = upper
        }
        last = p
    }
    close()
    return rects
}

/// Widens lower..<upper to take in the bytes, from the first to the last,
/// that differ between rows `a` and `b`; leaves it alone if they are the same.
/// Each end is found by skipping what matches, 64 bytes at a time (as fast
/// as one memcmp of the row), then byte by byte.
@inline(__always)
private func widen(_ lower: inout Int, _ upper: inout Int, _ a: UnsafeRawPointer, _ b: UnsafeRawPointer, _ count: Int) {
    if memcmp(a, b, count) == 0 { return }
    var first = 0
    while first + 64 <= count, memcmp(a + first, b + first, 64) == 0 { first += 64 }
    while first < count - 1, a.load(fromByteOffset: first, as: UInt8.self) == b.load(fromByteOffset: first, as: UInt8.self) {
        first += 1
    }
    var end = count
    while end - 64 >= first, memcmp(a + end - 64, b + end - 64, 64) == 0 { end -= 64 }
    while end - 1 > first, a.load(fromByteOffset: end - 1, as: UInt8.self) == b.load(fromByteOffset: end - 1, as: UInt8.self) {
        end -= 1
    }
    lower = min(lower, first); upper = max(upper, end)
}
