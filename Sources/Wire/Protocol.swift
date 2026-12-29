// Sender -> receiver stream, all integers little-endian:
//
//   Hello    magic "RTG2" u32, width u32, height u32
//   Frame    magic "FRM3" u32, rectCount u16, frameNumber u64, payloadBytes u64
//            rectCount x (x u16, y u16, width u16, height u16)
//            payload: for each rect, its Y rows (width x height bytes), then
//            its interleaved CbCr rows (width x height/2 bytes)
//            Each rect's pixels replace what the screen showed there; the
//            rects never overlap.
//            A frame without rects is a keep-alive: nothing changed, and
//            the sender is there with its screens awake (it sends nothing
//            while they sleep), so the receiving Mac should stay awake too.
//            It is acked like any frame.
//
// Receiver -> sender, each message starting with a type byte:
//
//   Ack      type 1. Sent once a frame's payload has been read, so at most one
//            frame is ever in flight and latency cannot pile up in buffers.
//   Input    type 2, length u32, then a CGEvent serialized with
//            CGEventCreateData. The receiver's keyboard and mouse act as if
//            plugged into the sender: mouse events carry their motion in the
//            event's delta fields, and the sender moves its own pointer by
//            that much, across all its displays.
//
// Pixels are 8-bit 4:2:0 YCbCr, full range, BT.709 matrix, Display P3. Every
// rect has even coordinates and sizes so it covers whole chroma samples.
// The magic numbers change with the format, so Macs running different
// versions refuse each other at once.

import Foundation

public enum Wire {
    public static let defaultPort = 7100
    public static let helloMagic: UInt32 = 0x3247_5452  // "RTG2"
    public static let frameMagic: UInt32 = 0x334D_5246  // "FRM3"
    public static let helloSize = 12
    public static let frameHeaderSize = 22
    public static let rectSize = 8
    public static let ackType: UInt8 = 1
    public static let inputType: UInt8 = 2
    public static let inputHeaderSize = 4  // after the type byte
    /// How often a sender with awake screens and a still picture sends a keep-alive.
    public static let keepAliveInterval: Double = 5
}

public struct PixelRect: Equatable, Sendable {
    public var x, y, width, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    /// Bytes this rect takes in the payload.
    public var payloadBytes: Int { width * height * 3 / 2 }
}

/// What a frame changes, as its header and rect table carry it; its payload
/// follows.
public struct FrameHeader: Equatable, Sendable {
    public var frameNumber: UInt64
    public var rects: [PixelRect]
    public init(frameNumber: UInt64, rects: [PixelRect] = []) {
        self.frameNumber = frameNumber; self.rects = rects
    }
    public var payloadBytes: Int { rects.reduce(0) { $0 + $1.payloadBytes } }
    /// Changes nothing: only says the sender is there with its screens awake.
    public var isKeepAlive: Bool { rects.isEmpty }

    /// The header and the rect table, as sent.
    public func encoded() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Wire.frameHeaderSize + rects.count * Wire.rectSize)
        bytes.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!
            p.put(Wire.frameMagic, at: 0)
            p.put(UInt16(rects.count), at: 4)
            p.put(frameNumber, at: 6)
            p.put(UInt64(payloadBytes), at: 14)
            var offset = Wire.frameHeaderSize
            for r in rects {
                for (i, v) in [r.x, r.y, r.width, r.height].enumerated() { p.put(UInt16(v), at: offset + 2 * i) }
                offset += Wire.rectSize
            }
        }
        return bytes
    }
}

extension UnsafeMutableRawPointer {
    @inline(__always) func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        storeBytes(of: value.littleEndian, toByteOffset: offset, as: T.self)
    }
}

extension UnsafeRawPointer {
    @inline(__always) func get<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        T(littleEndian: loadUnaligned(fromByteOffset: offset, as: T.self))
    }
}

public func sendHello(_ fd: Int32, width: Int, height: Int) throws {
    var buffer = [UInt8](repeating: 0, count: Wire.helloSize)
    try buffer.withUnsafeMutableBytes { raw in
        let p = raw.baseAddress!
        p.put(Wire.helloMagic, at: 0)
        p.put(UInt32(width), at: 4)
        p.put(UInt32(height), at: 8)
        try sendAll(fd, p, Wire.helloSize)
    }
}

/// Returns nil on a clean EOF.
public func receiveHello(_ fd: Int32) throws -> (width: Int, height: Int)? {
    var buffer = [UInt8](repeating: 0, count: Wire.helloSize)
    return try buffer.withUnsafeMutableBytes { raw in
        guard try recvAll(fd, raw.baseAddress!, Wire.helloSize) else { return nil }
        let p = UnsafeRawPointer(raw.baseAddress!)
        guard p.get(UInt32.self, at: 0) == Wire.helloMagic else { throw WireError(message: "bad hello: the other Mac runs a different version") }
        return (Int(p.get(UInt32.self, at: 4)), Int(p.get(UInt32.self, at: 8)))
    }
}

/// Returns nil on a clean EOF.
public func receiveFrameHeader(_ fd: Int32) throws -> FrameHeader? {
    var head = [UInt8](repeating: 0, count: Wire.frameHeaderSize)
    guard try head.withUnsafeMutableBytes({ try recvAll(fd, $0.baseAddress!, $0.count) }) else { return nil }
    let (rectCount, frameNumber, payloadBytes) = head.withUnsafeBytes { raw in
        let p = raw.baseAddress!
        return (p.get(UInt32.self, at: 0) == Wire.frameMagic ? Int(p.get(UInt16.self, at: 4)) : -1,
                p.get(UInt64.self, at: 6), Int(p.get(UInt64.self, at: 14)))
    }
    guard rectCount >= 0 else { throw WireError(message: "bad frame header") }
    var table = [UInt8](repeating: 0, count: rectCount * Wire.rectSize)
    if !table.isEmpty {
        guard try table.withUnsafeMutableBytes({ try recvAll(fd, $0.baseAddress!, $0.count) }) else {
            throw WireError(message: "closed in a frame's rect table")
        }
    }
    let header = table.withUnsafeBytes { raw -> FrameHeader in
        let rects = (0..<rectCount).map { i in
            let f = (0..<4).map { Int(raw.baseAddress!.get(UInt16.self, at: i * Wire.rectSize + 2 * $0)) }
            return PixelRect(x: f[0], y: f[1], width: f[2], height: f[3])
        }
        return FrameHeader(frameNumber: frameNumber, rects: rects)
    }
    guard header.payloadBytes == payloadBytes else { throw WireError(message: "payload size does not match rects") }
    return header
}

/// An input event as the receiver captured it.
public struct InputMessage: Sendable {
    public var event: Data
    public init(event: Data) { self.event = event }

    public func encoded() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 1 + Wire.inputHeaderSize + event.count)
        bytes.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!
            p.put(Wire.inputType, at: 0)
            p.put(UInt32(event.count), at: 1)
            event.copyBytes(to: p.advanced(by: 1 + Wire.inputHeaderSize).assumingMemoryBound(to: UInt8.self),
                            count: event.count)
        }
        return bytes
    }
}

public enum ReverseMessage: Sendable {
    case ack
    case input(InputMessage)
}

/// Reads one receiver -> sender message; nil on a clean EOF.
public func receiveReverseMessage(_ fd: Int32) throws -> ReverseMessage? {
    var type: UInt8 = 0
    guard try recvAll(fd, &type, 1) else { return nil }
    switch type {
    case Wire.ackType:
        return .ack
    case Wire.inputType:
        var head = [UInt8](repeating: 0, count: Wire.inputHeaderSize)
        let length: Int = try head.withUnsafeMutableBytes { raw in
            guard try recvAll(fd, raw.baseAddress!, raw.count) else { throw WireError(message: "closed in input header") }
            return Int(UnsafeRawPointer(raw.baseAddress!).get(UInt32.self, at: 0))
        }
        guard length <= 1 << 16 else { throw WireError(message: "input event too large") }
        var event = Data(count: length)
        try event.withUnsafeMutableBytes { raw in
            if length > 0, try !recvAll(fd, raw.baseAddress!, length) { throw WireError(message: "closed in input event") }
        }
        return .input(InputMessage(event: event))
    default:
        throw WireError(message: "unknown message type \(type)")
    }
}
