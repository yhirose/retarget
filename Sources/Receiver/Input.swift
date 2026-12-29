import AppKit
import AppSupport
import Wire

/// Makes this Mac's keyboard and mouse act as if plugged into the sender
/// while the receiver is in front with a sender connected: an event tap takes
/// every key (system keys such as volume, Command-Tab and Mission Control
/// included) and all mouse input before this Mac acts on it, and sends it on.
/// The pointer here is held still and hidden; the sender moves its own pointer
/// by the motion, across all of its displays.
///
/// Two things stay on this Mac: the brightness keys, for the screen in front
/// of you, and holding Esc for a second, which hands this Mac back (the
/// receiver hides; the Dock icon or Command-Tab here brings it back). Esc
/// itself is sent on like every key, when it goes down and when it comes up,
/// so the sender also gets the Esc press that starts a hold. Holding the key
/// back until it is known to be a short press would send that press with no
/// length, which a game that reads the keys once a frame never sees.
///
/// Needs Accessibility permission (System Settings > Privacy & Security >
/// Accessibility) for the tap.
@MainActor
final class InputForwarder {
    private let outbox: Outbox
    private let window: NSWindow
    private var tap: CFMachPort?
    private var capturing = false
    /// Esc as it went down, while the sender has seen it go down and not yet
    /// come up.
    private var heldEscape: CGEvent?
    private var escapeTimer: Timer?
    /// Tries again while permission is missing, so granting it takes effect
    /// without bringing the receiver to the front again.
    private var retryTimer: Timer?
    /// Called with true when input should be taken but cannot be (no
    /// permission), and with false once it is taken or given back.
    var blockedChanged: ((Bool) -> Void)?
    private var blocked = false {
        didSet { if blocked != oldValue { blockedChanged?(blocked) } }
    }

    /// From the event's arrival on this Mac to the tap (TraceLatency).
    private let inputTrace = LatencyTrace("input: event to tap")

    static let escapeKeyCode: Int64 = 53
    static let holdToLeave: TimeInterval = 1

    init(outbox: Outbox, window: NSWindow) {
        self.outbox = outbox
        self.window = window
        if !AXIsProcessTrusted() {
            log("keyboard and mouse need this app allowed in "
                + "System Settings > Privacy & Security > Accessibility")
        }
    }

    /// Start taking this Mac's input for the sender: the receiver is in
    /// front and a sender is connected.
    func capture() {
        guard !capturing, outbox.remoteSize.width > 0 else { return }
        guard installTap() else {
            blocked = true
            if retryTimer == nil {
                retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.capture() }
                }
            }
            return
        }
        retryTimer?.invalidate()
        retryTimer = nil
        blocked = false
        capturing = true
        CGEvent.tapEnable(tap: tap!, enable: true)
        // Park the hidden pointer mid-screen and let it stay there; the mouse
        // still reports its motion.
        if let screen = window.screen {
            let frame = screen.frame
            let top = NSScreen.screens.first?.frame.maxY ?? frame.maxY  // global coordinates are flipped
            CGWarpMouseCursorPosition(CGPoint(x: frame.midX, y: top - frame.midY))
        }
        CGAssociateMouseAndMouseCursorPosition(0)
    }

    /// Give this Mac its input back.
    func release() {
        retryTimer?.invalidate()
        retryTimer = nil
        blocked = false
        guard capturing else { return }
        capturing = false
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        CGAssociateMouseAndMouseCursorPosition(1)
        releaseEscape()
    }

    /// What the tap takes; also what the setup window's Accessibility button
    /// asks for, so that it lists the app (AppSupport's `listInAccessibility`).
    static let tapEvents: CGEventMask = {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        return types.reduce(CGEventMask(1) << systemDefined) { $0 | (CGEventMask(1) << $1.rawValue) }
    }()

    private func installTap() -> Bool {
        if tap != nil { return true }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let forwarder = Unmanaged<InputForwarder>.fromOpaque(refcon!).takeUnretainedValue()
            let keep = MainActor.assumeIsolated { forwarder.handle(type, event) }
            return keep ? Unmanaged.passUnretained(event) : nil
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: Self.tapEvents, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            if retryTimer == nil {
                log("cannot take the keyboard and mouse: allow this app in "
                    + "System Settings > Privacy & Security > Accessibility")
            }
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        self.tap = tap
        return true
    }

    /// NX_SYSDEFINED: media and brightness keys, among others.
    private static let systemDefined: UInt32 = 14
    /// Its subtype for the special keys, and their codes (IOKit's ev_keymap.h).
    private static let specialKeysSubtype: Int16 = 8
    private static let brightnessKeys: Set<Int> = [2, 3]  // NX_KEYTYPE_BRIGHTNESS_UP, _DOWN

    /// Whether this Mac keeps the event; false takes it.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if capturing, let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        default:
            break
        }
        guard capturing else { return true }
        inputTrace.add(since: event.timestamp)  // nanoseconds since startup, as CLOCK_UPTIME_RAW on Intel
        if type.rawValue == Self.systemDefined {
            guard let special = NSEvent(cgEvent: event), special.subtype.rawValue == Self.specialKeysSubtype else {
                return true  // not a key
            }
            if Self.brightnessKeys.contains((special.data1 & 0xFFFF_0000) >> 16) { return true }
            forward(event)
            return false
        }
        if (type == .keyDown || type == .keyUp) && event.getIntegerValueField(.keyboardEventKeycode) == Self.escapeKeyCode {
            handleEscape(type, event)
        } else {
            forward(event)
        }
        return false
    }

    /// Esc goes on when it goes down and when it comes up, like every key;
    /// held for `holdToLeave` it also hands this Mac back.
    private func handleEscape(_ type: CGEventType, _ event: CGEvent) {
        guard type == .keyDown else { return releaseEscape(with: event) }
        // Not its repeats: the hold would press Esc on the sender over and over.
        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
        heldEscape = event.copy()
        escapeTimer?.invalidate()
        escapeTimer = Timer.scheduledTimer(withTimeInterval: Self.holdToLeave, repeats: false) { _ in
            // Resigning active releases the input, and Esc on the sender.
            MainActor.assumeIsolated { NSApp.hide(nil) }
        }
        forward(event)
    }

    /// Esc comes up on the sender, once for each time it went down there:
    /// with the key's own release, or with one made here when this Mac takes
    /// its input back while the key is down (as the hold does), since the
    /// key's own release then stays on this Mac.
    private func releaseEscape(with event: CGEvent? = nil) {
        escapeTimer?.invalidate()
        guard let down = heldEscape else { return }  // not down on the sender
        heldEscape = nil
        if let event { return forward(event) }
        down.type = .keyUp
        down.timestamp = now()  // the clock of event timestamps on Intel, see handle
        forward(down)
    }

    private func forward(_ event: CGEvent) {
        guard let data = event.data else { return }
        do {
            try outbox.send(InputMessage(event: data as Data).encoded())
        } catch {
            log("could not send input: \(error)")
        }
    }
}
