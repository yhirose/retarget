import CoreMedia
import CoreVideo
import Foundation
import AppSupport
import ScreenCaptureKit
import Wire

/// Keeps the latest captured frame until it is taken. Frames that arrive
/// while a send is in progress are not queued: each replaces the one before,
/// as the newest always holds the whole current screen.
final class FrameSource: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let condition = NSCondition()
    /// From the frame's display time to its arrival here (TraceLatency).
    private let captureTrace = LatencyTrace("capture: display to delivery")
    private var latest: CVPixelBuffer?
    private var failure: Error?
    private var woken = false

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let status = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)), status == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer
        else { return }
        if LatencyTrace.enabled, let displayTime = info[.displayTime] as? UInt64 {  // mach absolute time
            captureTrace.add(since: UInt64(CMClockMakeHostTimeFromSystemUnits(displayTime).seconds * 1e9))
        }
        deliver(pixelBuffer)
    }

    func deliver(_ pixelBuffer: CVPixelBuffer) {
        condition.lock()
        defer { condition.unlock() }
        latest = pixelBuffer
        condition.signal()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        condition.lock()
        failure = error
        condition.signal()
        condition.unlock()
    }

    /// Makes a take() under way, or the next, return at once, with a frame
    /// only if one is there.
    func wake() {
        condition.lock(); defer { condition.unlock() }
        woken = true
        condition.signal()
    }

    /// Waits up to `timeout` seconds for a frame that arrived since the last
    /// one taken; nil if none did or wake() was called. Throws if capture has stopped.
    func take(timeout: TimeInterval) throws -> CVPixelBuffer? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        defer { woken = false }
        while failure == nil && latest == nil && !woken {
            if !condition.wait(until: deadline) { return nil }
        }
        if let failure { throw CaptureStopped(reason: failure) }
        defer { latest = nil }
        return latest
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
    var error: Error?
}

/// Bridges a completion-handler API onto the calling (non-main) thread.
private func waitFor<T>(_ start: (@escaping @Sendable (T?, Error?) -> Void) -> Void) throws -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    start { value, error in
        box.value = value
        box.error = error
        done.signal()
    }
    done.wait()
    if let error = box.error { throw error }
    guard let value = box.value else { throw CaptureError("no result") }
    return value
}

/// Capture ended under a running session: the display went to sleep, or the
/// user stopped the recording.
struct CaptureStopped: Error, CustomStringConvertible {
    let reason: Error
    var description: String { "capture stopped: \(reason.localizedDescription)" }
}

/// Whether capture failed because Screen Recording is not allowed.
func isCaptureDenied(_ error: Error) -> Bool {
    let error = (error as? CaptureStopped)?.reason ?? error
    return (error as NSError).domain == SCStreamErrorDomain
        && (error as NSError).code == SCStreamError.userDeclined.rawValue
}

struct CaptureError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Captures one display, 8-bit 4:2:0 full range BT.709 in Display P3, at up to
/// 60 Hz. Blocking; call from a background thread.
final class Capture {
    let source = FrameSource()
    let width: Int, height: Int
    private let stream: SCStream

    init(displayID: CGDirectDisplayID) throws {
        // A display that was just added takes a moment to show up here.
        var display: SCDisplay?
        for _ in 0..<30 {
            let content: SCShareableContent = try waitFor { done in
                SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { done($0, $1) }
            }
            display = content.displays.first { $0.displayID == displayID }
            if display != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let display, let mode = CGDisplayCopyDisplayMode(displayID) else {
            throw CaptureError("display \(displayID) is not available for capture")
        }
        width = mode.pixelWidth & ~1
        height = mode.pixelHeight & ~1

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.colorSpaceName = CGColorSpace.displayP3
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        // The most allowed: besides the frame being sent, the sender keeps
        // the one before (what the receiver shows) to compare with, and with
        // the default 5 capture ran short of buffers and skipped frames
        // (measured under full-screen changes: 45 fps with 5, 57 with 8).
        configuration.queueDepth = 8
        configuration.showsCursor = true
        stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                          configuration: configuration, delegate: source)
        try stream.addStreamOutput(source, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "capture", qos: .userInteractive))
        let _: Bool = try waitFor { done in stream.startCapture { done($0 == nil ? true : nil, $0) } }
    }

    func stop() {
        let _: Bool? = try? waitFor { done in stream.stopCapture { done($0 == nil ? true : nil, $0) } }
    }
}

/// The worst case, reproducibly: a 5K screen that changes completely 60 times
/// a second (moving bands), for measuring the transport and the receiver.
final class SyntheticCapture: @unchecked Sendable {
    let source = FrameSource()
    let width = 5120, height = 2880
    private let lock = NSLock()
    private var running = true
    private let pool: CVPixelBufferPool

    init() throws {
        var pool: CVPixelBufferPool?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ]
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
              let pool else { throw CaptureError("cannot make a pixel buffer pool") }
        self.pool = pool
        Thread.detachNewThread { [self] in generate() }
    }

    private func generate() {
        var frame = 0
        var next = now()
        while isRunning {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return }
            CVPixelBufferLockBaseAddress(buffer, [])
            let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
            let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            for row in 0..<height {
                memset(luma + row * lumaStride, Int32((row / 8 + frame * 4) & 0xFF), width)
            }
            let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
            memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            source.deliver(buffer)
            frame += 1
            next += 1_000_000_000 / 60
            let current = now()
            if next > current { usleep(UInt32((next - current) / 1000)) } else { next = current }
        }
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        running = false
    }
}
