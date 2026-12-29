import AppKit

// What the setup window's buttons do before (or instead of) opening a pane,
// so that the user meets one guide at a time: macOS's own dialog or the pane,
// never both.

/// Puts this app in System Settings' Accessibility list without macOS's
/// prompt: trying to make an event tap does that, whether or not it is made.
/// `events` is what the app's own tap takes (as measured: the receiver's full
/// set on macOS 13, a key-down tap on macOS 15).
public func listInAccessibility(events: CGEventMask = CGEventMask(1) << CGEventType.keyDown.rawValue) {
    if let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                   eventsOfInterest: events,
                                   callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil) {
        CFMachPortInvalidate(tap)
    }
}

/// Asks for Screen Recording and returns whether macOS put up its own dialog
/// for it, which lists the app and leads to the pane by itself. macOS shows
/// that dialog only while TCC has no record of the app; after that the request
/// shows nothing. The private `TCCAccessPreflight` tells, as in AltTab: it
/// answers 2 while there is no record (measured on macOS 15: the request then
/// showed its dialog) and another value once there is one (1 when switched
/// off on macOS 15: no dialog). Without it, count on no dialog, so the pane
/// opens too.
public func requestScreenRecording() -> Bool {
    // Read first: the request makes the record.
    let hasNoRecord = tccAccessPreflight?("kTCCServiceScreenCapture" as CFString, nil) == 2
    CGRequestScreenCaptureAccess()
    return hasNoRecord
}

private typealias TCCAccessPreflight = @convention(c) (CFString, CFDictionary?) -> Int32

private let tccAccessPreflight: TCCAccessPreflight? = {
    guard let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
          let symbol = dlsym(tcc, "TCCAccessPreflight") else { return nil }
    return unsafeBitCast(symbol, to: TCCAccessPreflight.self)
}()
