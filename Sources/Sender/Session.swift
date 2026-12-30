import CGVirtualDisplay
import CoreGraphics
import CoreVideo
import Foundation
import Wire

/// Whether this Mac's screens are awake, as NSWorkspace last reported it.
/// While they are, a session keeps the receiving Mac awake too.
final class ScreensAwake: @unchecked Sendable {
    private let lock = NSLock()
    private var awake = true

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return awake }
        set { lock.lock(); defer { lock.unlock() }; awake = newValue }
    }
}

/// What a session streams.
enum ScreenSource: Sendable {
    /// A virtual 5K display that exists while connected, like a plugged-in monitor.
    case virtualDisplay
    /// Generated full-screen changes, for measuring (no capture, no display).
    case synthetic

    var isSynthetic: Bool {
        if case .synthetic = self { return true }
        return false
    }
}

/// One connection to a receiver: connect, add the virtual display (unless
/// streaming something else), capture and stream until stopped or the
/// connection drops, then remove the display again, like unplugging a monitor.
final class Session: @unchecked Sendable {
    enum Event: Sendable {
        /// The receiver answers.
        case connected
        case streaming(fps: Double)
        /// `captureDenied`: Screen Recording is not allowed.
        case ended(String, captureDenied: Bool)
    }

    let target: FoundReceiver
    private let screen: ScreenSource
    private let screensAwake: ScreensAwake
    private let onEvent: @Sendable (Event) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var fd: Int32 = -1
    private let sound: SoundBuffer
    private var microphoneWanted = false
    /// What the receiver last acked; nil before its first ack. Only used on
    /// the session's thread.
    private var ackedMicrophoneWanted: Bool?
    private var source: FrameSource?  // while streaming from it

    /// `onEvent` is called on the session's own thread. `sound` gets what the
    /// other Mac's microphone hears while it is wanted.
    init(target: FoundReceiver, screen: ScreenSource, screensAwake: ScreensAwake,
         sound: SoundBuffer,
         onEvent: @escaping @Sendable (Event) -> Void) {
        self.target = target
        self.screen = screen
        self.screensAwake = screensAwake
        self.sound = sound
        self.onEvent = onEvent
        let thread = Thread { [self] in
            let reason: String
            var captureDenied = false
            do {
                try run()
                reason = "disconnected"
            } catch {
                // stop() shuts the socket down, so a session stopped here
                // fails just as if the receiver had closed it.
                reason = isStopped ? "disconnected" : "\(error)"
                captureDenied = isCaptureDenied(error)
            }
            log("session ended: \(reason)")
            onEvent(.ended(reason, captureDenied: captureDenied))
        }
        // Every frame waits on this thread, as on the capture queue.
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }  // unblocks sends and the reader
    }

    /// Tells the receiver at once, also while the screen is still.
    func setMicrophoneWanted(_ wanted: Bool) {
        lock.lock(); defer { lock.unlock() }
        microphoneWanted = wanted
        source?.wake()
    }

    private var isMicrophoneWanted: Bool {
        lock.lock(); defer { lock.unlock() }
        return microphoneWanted
    }

    private func setSource(_ source: FrameSource?) {
        lock.lock(); defer { lock.unlock() }
        self.source = source
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func run() throws {
        let fd = try tcpConnect(host: target.host, port: target.port)
        log("connected to \(target.name) at \(target.host)")
        // From here on every way out closes the connection. The receiver
        // serves one at a time, so one left open would keep all others out.
        let link = Link(fd: fd, sound: sound)
        lock.lock()
        self.fd = fd
        lock.unlock()
        defer {
            // stop() must not touch the descriptor once it may be closed.
            lock.lock()
            self.fd = -1
            lock.unlock()
            link.finish()
        }
        if isStopped { return }

        let virtualDisplay: CGVirtualDisplay?
        let displayID: CGDirectDisplayID
        switch screen {
        case .virtualDisplay:
            virtualDisplay = try makeVirtual5KDisplay()
            displayID = virtualDisplay!.displayID
        case .synthetic:
            virtualDisplay = nil
            displayID = kCGNullDirectDisplay  // nothing to capture
        }
        do {
            try withExtendedLifetime(virtualDisplay) {
                try stream(displayID: displayID, link: link)
            }
        } catch {
            throw link.readerFailure ?? error
        }
    }

    private func stream(displayID: CGDirectDisplayID, link: Link) throws {
        if case .synthetic = screen {
            let synthetic = try SyntheticCapture()
            defer { synthetic.stop() }
            log("streaming synthetic frames at \(synthetic.width)x\(synthetic.height)")
            try sendHello(link.fd, width: synthetic.width, height: synthetic.height)
            try streamFrames(to: link.fd, link: link, from: synthetic.source, width: synthetic.width, height: synthetic.height)
            return
        }
        // Like a monitor, the display and the connection outlive this Mac's
        // screens going to sleep, which stops capture: wait for them to wake
        // and capture again, so windows stay where they are.
        var size: (width: Int, height: Int)?
        while !isStopped {
            let capture: Capture
            do {
                capture = try Capture(displayID: displayID)
            } catch where !screensAwake.value {
                try waitForScreens(link: link)
                continue
            }
            defer { capture.stop() }
            if let size {
                guard size == (capture.width, capture.height) else { throw CaptureError("the display changed size") }
                log("capturing again")
            } else {
                try sendHello(link.fd, width: capture.width, height: capture.height)
                size = (capture.width, capture.height)
                log("streaming display \(displayID) at \(capture.width)x\(capture.height)")
            }
            do {
                try streamFrames(to: link.fd, link: link, from: capture.source, width: capture.width, height: capture.height)
                return
            } catch let stopped as CaptureStopped {
                guard screensWentToSleep() else { throw stopped }  // e.g. the user stopped the recording
                log("\(stopped); waiting for the screens to wake")
                try waitForScreens(link: link)
            }
        }
    }

    /// Whether the screens are asleep, allowing for the notification to
    /// arrive a moment after capture noticed.
    private func screensWentToSleep() -> Bool {
        for _ in 0..<20 {
            if !screensAwake.value { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    /// Returns once the screens are awake or the session is stopped; throws if
    /// the connection fails meanwhile. A call may go on without them, so the
    /// microphone still starts and stops as apps need it.
    private func waitForScreens(link: Link) throws {
        while !screensAwake.value && !isStopped {
            try link.check()
            if ackedMicrophoneWanted != nil, isMicrophoneWanted != ackedMicrophoneWanted {
                try sendKeepAlive(to: link, number: 0)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Streams until stopped; throws CaptureStopped if capture ends. Starts
    /// with the whole screen, as the receiver may have missed anything before.
    private func streamFrames(to fd: Int32, link: Link, from source: FrameSource, width: Int, height: Int) throws {
        // The capture last sent: what the receiver shows now, so what each
        // new frame is compared with. None yet: the first is sent whole.
        var shown: CVPixelBuffer?
        var frameNumber: UInt64 = 0
        // wait: for a new frame; ready: for the GPU to finish it (locking it
        // for the CPU); compare: with what the receiver shows; send: into the
        // socket, straight from the capture buffer; ack: until the receiver
        // has the whole frame.
        var stats = PhaseStats("wait", "ready", "compare", "send", "ack")
        var idleSince = now()
        var lastSent = now()
        setSource(source)
        defer { setSource(nil) }
        while !isStopped {
            // Wake up now and then even on a still screen, to notice a
            // receiver that went away or a stop request, and to keep the
            // receiving Mac awake while this one's screens are.
            guard let pixelBuffer = try source.take(timeout: 0.5) else {
                try link.check()
                if isMicrophoneWanted != ackedMicrophoneWanted
                    || screensAwake.value && Double(now() - lastSent) / 1e9 >= Wire.keepAliveInterval {
                    frameNumber += 1
                    try sendKeepAlive(to: link, number: frameNumber)
                    lastSent = now()
                }
                continue
            }
            let taken = now()
            frameNumber += 1
            var ready = taken, compared = taken
            // A frame in which nothing differs goes out too, without rects:
            // the receiver takes it as a keep-alive.
            let frame = try withLocked(pixelBuffer) { new in
                ready = now()
                let rects = withLocked(shown) { old in changedRects(from: old, to: new, width: width, height: height) }
                compared = now()
                let frame = FrameHeader(frameNumber: frameNumber, rects: rects, wantsMicrophone: isMicrophoneWanted)
                try send(frame, from: new, to: fd)
                return frame
            }
            let sent = now()
            try link.waitForAck()
            let acked = now()
            shown = pixelBuffer
            receiverAcked(frame)
            if let (fps, summary) = stats.add(bytes: frame.payloadBytes, taken - idleSince, ready - taken,
                                              compared - ready, sent - compared, acked - sent) {
                log(summary)
                onEvent(.streaming(fps: fps))
            }
            idleSince = acked
            lastSent = acked
        }
    }

    private func receiverAcked(_ frame: FrameHeader) {
        if ackedMicrophoneWanted == nil { onEvent(.connected) }
        ackedMicrophoneWanted = frame.wantsMicrophone
    }

    private func sendKeepAlive(to link: Link, number: UInt64) throws {
        let frame = FrameHeader(frameNumber: number, wantsMicrophone: isMicrophoneWanted)
        try frame.encoded().withUnsafeBytes { try sendAll(link.fd, [$0]) }
        try link.waitForAck()
        receiverAcked(frame)
    }

    /// The header and rect table, then each rect's rows read in place from the
    /// picture. Measured against copying into one buffer first: about 0.7 ms
    /// less per full 5K frame, as the kernel copies into the socket either way.
    private func send(_ frame: FrameHeader, from picture: Picture420, to fd: Int32) throws {
        let segments = payloadSegments(frame.rects, lumaStride: picture.lumaStride, chromaStride: picture.chromaStride)
        try frame.encoded().withUnsafeBytes { header in
            try sendAll(fd, [header] + segments.map {
                UnsafeRawBufferPointer(start: ($0.plane == 0 ? picture.luma : picture.chroma) + $0.offset,
                                       count: $0.length)
            })
        }
    }
}

/// Runs `body` with a capture locked for the CPU to read, which first waits
/// until the GPU has finished writing it.
private func withLocked<T>(_ b: CVPixelBuffer, _ body: (Picture420) throws -> T) rethrows -> T {
    CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    return try body(Picture420(luma: CVPixelBufferGetBaseAddressOfPlane(b, 0)!,
                               lumaStride: CVPixelBufferGetBytesPerRowOfPlane(b, 0),
                               chroma: CVPixelBufferGetBaseAddressOfPlane(b, 1)!,
                               chromaStride: CVPixelBufferGetBytesPerRowOfPlane(b, 1)))
}

private func withLocked<T>(_ b: CVPixelBuffer?, _ body: (Picture420?) throws -> T) rethrows -> T {
    guard let b else { return try body(nil) }
    return try withLocked(b) { (picture: Picture420) in try body(picture) }
}
