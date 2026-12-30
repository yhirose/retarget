import Foundation

/// Sound between two Macs, whose clocks never run at quite the same speed.
/// The receiver's microphone fills it at one Mac's pace and the feed device
/// empties it at the other's. Reading runs up to 0.5 % faster or slower, too
/// little to hear, so that about `target` samples stay in it: enough to cover
/// uneven arrival, without a delay that grows over a long call.
public final class SoundBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var ring: [Float]
    private let target: Double
    /// Samples written and the place read up to, both counted since the start.
    private var written = 0
    private var position = 0.0
    /// The fill level, averaged over the unevenness of single arrivals.
    private var level = 0.0
    /// Silent until `target` samples are in: at first and after running dry.
    private var filling = true

    public init(target: Int = Wire.soundRate / 25) {  // 40 ms
        self.target = Double(target)
        ring = [Float](repeating: 0, count: target * 8)
    }

    public func write(_ samples: [Int16]) {
        lock.lock(); defer { lock.unlock() }
        for sample in samples {
            ring[written % ring.count] = Float(sample) / 32768
            written += 1
        }
        // Far too much, e.g. after the link stood still: skip to the newest.
        if Double(written) - position > target * 4 {
            position = Double(written) - target
            level = target
        }
    }

    /// Samples waiting to be read.
    var fill: Int {
        lock.lock(); defer { lock.unlock() }
        return written - Int(position)
    }

    /// Forgets everything, before sound from a new recording.
    public func reset() {
        lock.lock(); defer { lock.unlock() }
        position = Double(written)
        filling = true
    }

    public func read(into out: UnsafeMutablePointer<Float>, count: Int) {
        lock.lock(); defer { lock.unlock() }
        let available = Double(written) - position
        if filling && available >= target {
            filling = false
            level = available
        }
        level += (available - level) * 0.02
        let speed = 1 + max(-0.005, min(0.005, (level - target) / target * 0.01))
        for i in 0..<count {
            let index = Int(position)
            guard !filling, index + 1 < written else {
                filling = true
                out[i] = 0
                continue
            }
            let a = ring[index % ring.count], b = ring[(index + 1) % ring.count]
            out[i] = a + (b - a) * Float(position - Double(index))
            position += speed
        }
    }
}
