import AppKit
import CoreGraphics
import Foundation
import AppSupport
import Wire

/// The receiver -> sender half of a connection. A reader thread takes every
/// message off the socket: acks wake the frame loop, input events are posted
/// to this Mac as if from a keyboard and mouse plugged into it, and sound goes
/// to the microphone.
final class Link: @unchecked Sendable {
    let fd: Int32
    private let sound: SoundBuffer
    private let acks = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var failure: Error?
    private var users = 2  // the frame loop and the reader thread

    /// `sound` gets what the other Mac's microphone hears.
    init(fd: Int32, sound: SoundBuffer) {
        self.fd = fd
        self.sound = sound
        Thread.detachNewThread { [self] in readLoop() }
    }

    /// Blocks until the receiver has read the frame just sent.
    func waitForAck() throws {
        acks.wait()
        try check()
    }

    /// Why the reader stopped, if it has: when a send fails too, this is
    /// usually the better explanation of the two.
    var readerFailure: Error? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    /// Throws if the connection has failed.
    func check() throws {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
    }

    /// Called by the frame loop when it is done with the connection. The
    /// socket is closed once the reader thread is done too, so its number
    /// cannot be reused under a thread still reading it.
    func finish() {
        shutdown(fd, SHUT_RDWR)  // wakes the reader thread
        release()
    }

    private func release() {
        lock.lock()
        users -= 1
        let last = users == 0
        lock.unlock()
        if last { close(fd) }
    }

    private func readLoop() {
        do {
            while let message = try receiveReverseMessage(fd) {
                switch message {
                case .ack: acks.signal()
                case .input(let input): post(input)
                case .sound(let heard): sound.write(heard.samples)
                }
            }
            fail(WireError(message: "receiver closed"))
        } catch {
            fail(error)
        }
        release()
    }

    private func fail(_ error: Error) {
        lock.lock()
        failure = error
        lock.unlock()
        acks.signal()  // unblock waitForAck
    }

    private func post(_ input: InputMessage) {
        guard let event = CGEvent(withDataAllocator: nil, data: input.event as CFData) else { return }
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            // Move this Mac's own pointer by the mouse's motion, like a mouse
            // plugged in here: anywhere across its displays.
            let delta = CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX),
                                 dy: event.getDoubleValueField(.mouseEventDeltaY))
            event.location = movedPointer(from: pointerLocation(), by: delta, within: displayBounds())
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            event.location = pointerLocation()
        case .scrollWheel:
            event.location = pointerLocation()
            followScrollDirectionHere(event)
        default:
            break  // keys
        }
        event.post(tap: .cghidEventTap)
    }
}

/// Where this Mac's pointer is now, in global coordinates.
private func pointerLocation() -> CGPoint {
    CGEvent(source: nil)?.location ?? .zero
}

private func displayBounds() -> [CGRect] {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map(CGDisplayBounds)
}

/// The receiving Mac's scroll direction setting ("natural" or not) is
/// already applied to `event`; make it this Mac's, like a mouse plugged in here.
private func followScrollDirectionHere(_ event: CGEvent) {
    guard let flipped = NSEvent(cgEvent: event)?.isDirectionInvertedFromDevice else { return }
    // NSGlobalDomain's com.apple.swipescrolldirection; macOS defaults to natural.
    let naturalHere = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
    guard flipped != naturalHere else { return }
    for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2] {
        event.setIntegerValueField(field, value: -event.getIntegerValueField(field))
    }
    for field: CGEventField in [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
        event.setDoubleValueField(field, value: -event.getDoubleValueField(field))
    }
}
