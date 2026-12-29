// Measures how long it takes to push one frame-sized message across a TCP link
// (meant for Thunderbolt Bridge) and get an ack back.
//
//   receiver:          retarget-bench server [--port 7000]
//   sender (MacBook):  retarget-bench client <host> [--port 7000] [--size BYTES]
//                          [--frames N] [--streams N] [--fps N]
//
// Default size is one 5120x2880 frame in 8-bit 4:2:0 (22,118,400 bytes).
// With --streams N the frame is split across N TCP connections sent in parallel.
// With --fps N frames are paced like a real display instead of back to back.
//
//   any Mac:           retarget-bench animate <display ID> [--seconds 20] [--scroll POINTS]
// covers a display with a window that changes completely every frame (or
// scrolls a noise page by POINTS a frame), to measure the real capture path.
//
//   any Mac:           retarget-bench compare [--rounds N] [--gap MS]
// times the comparison of a frame with the one before on two 5K pictures.

import Darwin
import Foundation
import Wire

let frame5K420 = 5120 * 2880 * 3 / 2

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data("retarget-bench: \(message)\n".utf8))
    exit(1)
}

func must<T>(_ body: () throws -> T) -> T {
    do { return try body() } catch { die("\(error)") }
}

// MARK: - Arguments

func option(_ name: String, default value: Int, in arguments: inout [String]) -> Int {
    guard let i = arguments.firstIndex(of: name) else { return value }
    guard i + 1 < arguments.count, let v = Int(arguments[i + 1]), v > 0 else {
        die("\(name) needs a positive integer")
    }
    arguments.removeSubrange(i...(i + 1))
    return v
}

// MARK: - Server

func runServer(port: Int) -> Never {
    let listener = must { try tcpListen(port: port) }
    print("listening on port \(port)")

    while true {
        let fd = must { try tcpAccept(listener) }
        Thread.detachNewThread {
            var buffer = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 64)
            var capacity = 1
            var length: UInt64 = 0
            var ack: UInt8 = 1
            while must({ try recvAll(fd, &length, 8) }) {
                let count = Int(UInt64(littleEndian: length))
                if count > capacity {
                    buffer.deallocate()
                    buffer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 64)
                    capacity = count
                }
                _ = must { try recvAll(fd, buffer, count) }
                must { try sendAll(fd, &ack, 1) }
            }
            buffer.deallocate()
            close(fd)
        }
    }
}

// MARK: - Client

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

func runClient(host: String, port: Int, size: Int, frames: Int, streams: Int, fps: Int?) {
    let sockets = (0..<streams).map { _ in must { try tcpConnect(host: host, port: port) } }
    nonisolated(unsafe) let payload = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 64)
    arc4random_buf(payload, size)
    let chunk = (size + streams - 1) / streams
    let warmup = 10
    var times: [Double] = []
    let interval = fps.map { UInt64(1_000_000_000 / $0) }
    var nextDeadline = now()

    for i in 0..<(warmup + frames) {
        if let interval {
            while now() < nextDeadline { usleep(200) }
            nextDeadline += interval
        }
        let start = now()
        DispatchQueue.concurrentPerform(iterations: streams) { s in
            let offset = s * chunk
            let count = max(0, min(chunk, size - offset))
            var length = UInt64(count).littleEndian
            var ack: UInt8 = 0
            must { try sendAll(sockets[s], &length, 8) }
            must { try sendAll(sockets[s], payload + offset, count) }
            _ = must { try recvAll(sockets[s], &ack, 1) }
        }
        if i >= warmup { times.append(Double(now() - start) / 1e6) }
    }
    sockets.forEach { close($0) }

    let sorted = times.sorted()
    let total = times.reduce(0, +)
    let gbps = Double(size) * Double(frames) * 8 / (total / 1000) / 1e9
    print(String(format: "size %.1f MB  streams %d  frames %d  pacing %@",
                 Double(size) / 1e6, streams, frames, fps.map { "\($0) fps" } ?? "none"))
    print(String(format: "per frame ms: p50 %.2f  p95 %.2f  p99 %.2f  max %.2f",
                 percentile(sorted, 0.5), percentile(sorted, 0.95), percentile(sorted, 0.99), sorted.last!))
    print(String(format: "effective throughput: %.2f Gbit/s", gbps))
}

// MARK: - Main

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    die("usage: retarget-bench server [--port P] | client <host> [--port P] [--size B] [--frames N] [--streams N] [--fps N]"
        + " | animate <display ID> [--seconds N] [--scroll POINTS] | compare [--rounds N] [--gap MS]")
}
arguments.removeFirst()
let port = option("--port", default: 7000, in: &arguments)

switch command {
case "server":
    runServer(port: port)
case "client":
    let size = option("--size", default: frame5K420, in: &arguments)
    let frames = option("--frames", default: 300, in: &arguments)
    let streams = option("--streams", default: 1, in: &arguments)
    let fps = arguments.contains("--fps") ? option("--fps", default: 60, in: &arguments) : nil
    guard let host = arguments.first else { die("client needs a host") }
    runClient(host: host, port: port, size: size, frames: frames, streams: streams, fps: fps)
case "compare":
    let rounds = option("--rounds", default: 20, in: &arguments)
    runCompare(rounds: rounds, gap: option("--gap", default: 0, in: &arguments))
case "animate":
    let seconds = option("--seconds", default: 20, in: &arguments)
    let scroll = arguments.contains("--scroll") ? option("--scroll", default: 8, in: &arguments) : nil
    guard let id = arguments.first.flatMap(UInt32.init) else { die("animate needs a display ID") }
    MainActor.assumeIsolated { runAnimate(displayID: id, seconds: seconds, scroll: scroll) }
default:
    die("unknown command \(command)")
}
