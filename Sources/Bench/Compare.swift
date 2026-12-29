import Foundation
import Wire

/// Times `changedRects` on two 5K pictures of noise, without a capture or a
/// network: retarget-bench compare [--rounds N] [--gap MS]. With --gap the
/// CPU rests that long before each round, as between frames while typing:
/// it is then slower to start.
func runCompare(rounds: Int, gap: Int) -> Never {
    let width = 5120, height = 2880, stride = width + 64
    func noise(_ count: Int, seed: UInt64) -> UnsafeMutableRawPointer {
        let p = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 64)
        var state = seed
        for i in Swift.stride(from: 0, to: count - 7, by: 8) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            p.storeBytes(of: state, toByteOffset: i, as: UInt64.self)
        }
        return p
    }
    let oldLuma = noise(stride * height, seed: 1), oldChroma = noise(stride * height / 2, seed: 2)
    let newLuma = UnsafeMutableRawPointer.allocate(byteCount: stride * height, alignment: 64)
    let newChroma = UnsafeMutableRawPointer.allocate(byteCount: stride * height / 2, alignment: 64)
    let old = Picture420(luma: oldLuma, lumaStride: stride, chroma: oldChroma, chromaStride: stride)
    let new = Picture420(luma: newLuma, lumaStride: stride, chroma: newChroma, chromaStride: stride)
    func rows(_ body: (UnsafeMutableRawPointer, UnsafeRawPointer) -> Void) {
        for row in 0..<height { body(newLuma + row * stride, oldLuma + row * stride) }
        for row in 0..<(height / 2) { body(newChroma + row * stride, oldChroma + row * stride) }
    }
    // Each case makes `new` from `old`.
    let cases: [(String, () -> Void)] = [
        ("unchanged", { rows { memcpy($0, $1, stride) } }),
        ("one line of text", {  // 40 rows, 400 pixels wide
            rows { memcpy($0, $1, stride) }
            for row in 1000..<1040 { memset(newLuma + row * stride + 2000, 0, 400) }
        }),
        ("all changed", { rows { new, _ in memset(new, 0, stride) } }),
        ("left 60% changed", { rows { memcpy($0, $1, stride); memset($0, 0, width * 6 / 10) } }),
        ("scrolled 16 rows", {
            memcpy(newLuma, oldLuma + 16 * stride, (height - 16) * stride)
            memcpy(newChroma, oldChroma + 8 * stride, (height - 16) / 2 * stride)
        }),
    ]
    for (name, make) in cases {
        make()
        var times: [Double] = []
        var rects: [PixelRect] = []
        for _ in 0..<rounds {
            if gap > 0 { usleep(UInt32(gap * 1000)) }
            let start = DispatchTime.now().uptimeNanoseconds
            rects = changedRects(from: old, to: new, width: width, height: height)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        times.sort()
        print(String(format: "%@: %d rects, %.2f MB of pixels; median %.2f ms, min %.2f ms",
                     name, rects.count, Double(rects.reduce(0) { $0 + $1.payloadBytes }) / 1e6,
                     times[times.count / 2], times[0]))
    }
    exit(0)
}
