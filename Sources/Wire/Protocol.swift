// Sender -> receiver stream, all integers little-endian:
//
//   Hello    magic "RTG2" u32, width u32, height u32
//   Frame    magic "FRM4" u32, rectCount u16, flags u16, frameNumber u64,
//            payloadBytes u64
//            rectCount x (x u16, y u16, width u16, height u16)
//            payload: for each rect, its Y rows (width x height bytes), then
//            its interleaved CbCr rows (width x height/2 bytes)
//            Each rect's pixels replace what the screen showed there; the
//            rects never overlap.
//            A frame without rects is a keep-alive: nothing changed, and
//            the sender is there. It sends them regularly while its screens
//            are awake, so the receiving Mac should stay awake too, and none
//            while they sleep, unless the microphone flag below changes.
//            It is acked like any frame.
//            Flag 1: an app on the sender is recording from the receiver's
//            microphone. Every frame says so or not, so the receiver records
//            exactly while it is wanted; a change on a still screen goes out
//            at once as a keep-alive.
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
//   Sound    type 3, length u32, then what the microphone heard, in order:
//            mono 16-bit samples at 48 kHz.
//
// Pixels are 8-bit 4:2:0 YCbCr, full range, BT.709 matrix, Display P3. Every
// rect has even coordinates and sizes so it covers whole chroma samples.
// The magic numbers change with the format, so Macs running different
// versions refuse each other at once.

import Foundation

public enum Wire {
    public static let defaultPort = 7100
    public static let helloMagic: UInt32 = 0x3247_5452  // "RTG2"
    public static let frameMagic: UInt32 = 0x344D_5246  // "FRM4"
    public static let helloSize = 12
    public static let frameHeaderSize = 24
    public static let rectSize = 8
    public static let ackType: UInt8 = 1
    public static let inputType: UInt8 = 2
    public static let soundType: UInt8 = 3
    public static let lengthSize = 4  // after the type byte
    public static let microphoneFlag: UInt16 = 1
    public static let soundRate = 48000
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
    /// Whether the receiver should record from its microphone now.
    public var wantsMicrophone: Bool
    public init(frameNumber: UInt64, rects: [PixelRect] = [], wantsMicrophone: Bool = false) {
        self.frameNumber = frameNumber; self.rects = rects; self.wantsMicrophone = wantsMicrophone
    }
    public var payloadBytes: Int { rects.reduce(0) { $0 + $1.payloadBytes } }
    /// Nothing to draw: says the sender is there, and whether it wants the microphone.
    public var isKeepAlive: Bool { rects.isEmpty }

    /// The header and the rect table, as sent.
    public func encoded() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Wire.frameHeaderSize + rects.count * Wire.rectSize)
        bytes.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!
            p.put(Wire.frameMagic, at: 0)
            p.put(UInt16(rects.count), at: 4)
            p.put(wantsMicrophone ? Wire.microphoneFlag : 0, at: 6)
            p.put(frameNumber, at: 8)
            p.put(UInt64(payloadBytes), at: 16)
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
    let (rectCount, flags, frameNumber, payloadBytes) = head.withUnsafeBytes { raw in
        let p = raw.baseAddress!
        return (p.get(UInt32.self, at: 0) == Wire.frameMagic ? Int(p.get(UInt16.self, at: 4)) : -1,
                p.get(UInt16.self, at: 6), p.get(UInt64.self, at: 8), Int(p.get(UInt64.self, at: 16)))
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
        return FrameHeader(frameNumber: frameNumber, rects: rects, wantsMicrophone: flags & Wire.microphoneFlag != 0)
    }
    guard header.payloadBytes == payloadBytes else { throw WireError(message: "payload size does not match rects") }
    return header
}

/// An input event as the receiver captured it.
public struct InputMessage: Sendable {
    public var event: Data
    public init(event: Data) { self.event = event }

    public func encoded() -> [UInt8] { event.withUnsafeBytes { message(Wire.inputType, $0) } }
}

/// What the receiver's microphone heard since the last one.
public struct SoundMessage: Equatable, Sendable {
    public var samples: [Int16]
    public init(samples: [Int16]) { self.samples = samples }

    public func encoded() -> [UInt8] {
        samples.map(\.littleEndian).withUnsafeBytes { message(Wire.soundType, $0) }
    }
}

private func message(_ type: UInt8, _ body: UnsafeRawBufferPointer) -> [UInt8] {
    var head = [UInt8](repeating: 0, count: 1 + Wire.lengthSize)
    head.withUnsafeMutableBytes {
        $0.baseAddress!.put(type, at: 0)
        $0.baseAddress!.put(UInt32(body.count), at: 1)
    }
    return head + body
}

public enum ReverseMessage: Sendable {
    case ack
    case input(InputMessage)
    case sound(SoundMessage)
}

/// Reads one receiver -> sender message; nil on a clean EOF.
public func receiveReverseMessage(_ fd: Int32) throws -> ReverseMessage? {
    var type: UInt8 = 0
    guard try recvAll(fd, &type, 1) else { return nil }
    switch type {
    case Wire.ackType:
        return .ack
    case Wire.inputType:
        return .input(InputMessage(event: try receiveBody(fd)))
    case Wire.soundType:
        let body = try receiveBody(fd)
        guard body.count.isMultiple(of: 2) else { throw WireError(message: "half a sample") }
        return .sound(SoundMessage(samples: body.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { raw.baseAddress!.get(Int16.self, at: 2 * $0) }
        }))
    default:
        throw WireError(message: "unknown message type \(type)")
    }
}

/// The length and that many bytes.
private func receiveBody(_ fd: Int32) throws -> Data {
    var head = [UInt8](repeating: 0, count: Wire.lengthSize)
    let length: Int = try head.withUnsafeMutableBytes { raw in
        guard try recvAll(fd, raw.baseAddress!, raw.count) else { throw WireError(message: "closed in a message's length") }
        return Int(UnsafeRawPointer(raw.baseAddress!).get(UInt32.self, at: 0))
    }
    guard length <= 1 << 16 else { throw WireError(message: "message too large") }
    var body = Data(count: length)
    try body.withUnsafeMutableBytes { raw in
        if length > 0, try !recvAll(fd, raw.baseAddress!, length) { throw WireError(message: "closed in a message") }
    }
    return body
}
