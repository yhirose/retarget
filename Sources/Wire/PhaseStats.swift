/// Per-frame timings of named phases, summarized as average and maximum over
/// windows of about two seconds (by default):
///   "47.9 fps  22.12 MB/frame  copy 2.10/3.02  send 9.01/14.20 ms (avg/max)"
public struct PhaseStats {
    public let names: [String]
    private let window: Double
    private var sums: [UInt64]
    private var maxes: [UInt64]
    private var frames = 0
    private var bytes = 0
    private var since = now()

    public init(_ names: String..., window: Double = 2) {
        self.init(names, window: window)
    }

    /// `nanos` has one duration per name. Returns the frame rate and a
    /// summary each time a window closes, then starts the next one.
    public mutating func add(bytes: Int, _ nanos: UInt64...) -> (fps: Double, summary: String)? {
        precondition(nanos.count == names.count, "one duration per phase")
        frames += 1
        self.bytes += bytes
        for (i, n) in nanos.enumerated() {
            sums[i] += n
            maxes[i] = max(maxes[i], n)
        }
        let elapsed = Double(now() - since) / 1e9
        guard elapsed >= window else { return nil }
        let n = Double(frames)
        let fps = n / elapsed
        func ms(_ v: Double) -> String { String(format: "%.2f", v / 1e6) }
        let phases = names.indices.map { "\(names[$0]) \(ms(Double(sums[$0]) / n))/\(ms(Double(maxes[$0])))" }
        let summary = String(format: "%.1f fps  %.2f MB/frame  ", fps, Double(self.bytes) / n / 1e6)
            + phases.joined(separator: "  ") + " ms (avg/max)"
        self = PhaseStats(names, window: window)
        return (fps, summary)
    }

    private init(_ names: [String], window: Double) {
        self.names = names
        self.window = window
        sums = Array(repeating: 0, count: names.count)
        maxes = sums
    }
}
