import Foundation

// Latency traces for telling where a lag comes from: input reaching the
// receiver late, or frames reaching the sender late.
// Off by default; turn on for one app with, e.g.
//   defaults write io.github.yhirose.retarget.receiver TraceLatency -bool YES
// and reopen it. When off, `add` returns after one check.

private let log = makeLog(category: "latency")

/// Delays of one kind, logged as average and maximum about every two seconds
/// while samples come in. Safe from any thread.
public final class LatencyTrace: @unchecked Sendable {
    public static let enabled = UserDefaults.standard.bool(forKey: "TraceLatency")

    private let label: String
    private let lock = NSLock()
    private var count = 0
    private var sum: UInt64 = 0
    private var maximum: UInt64 = 0
    private var since = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

    public init(_ label: String) {
        self.label = label
    }

    /// From `start` (nanoseconds on CLOCK_UPTIME_RAW, as event and frame
    /// timestamps are once converted) to now. Ignored when tracing is off.
    public func add(since start: UInt64) {
        guard Self.enabled else { return }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard start <= now, now - start < 60_000_000_000 else { return }  // not a timestamp on this clock
        lock.lock()
        defer { lock.unlock() }
        count += 1
        sum += now - start
        maximum = max(maximum, now - start)
        guard now - since >= 2_000_000_000 else { return }
        log(String(format: "%@ %.2f/%.2f ms (avg/max, %d samples)", label,
                   Double(sum) / Double(count) / 1e6, Double(maximum) / 1e6, count))
        count = 0
        sum = 0
        maximum = 0
        since = now
    }
}
