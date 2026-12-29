import AppKit

/// Covers one display with a window that changes every frame, so the whole
/// capture path (ScreenCaptureKit included) can be measured:
///   retarget-bench animate <display ID> [--seconds N] [--scroll POINTS]
/// Without --scroll every pixel changes color each frame (the worst case);
/// with it a page of noise scrolls up by POINTS each frame, like a fast
/// scroll through a document.
@MainActor
func runAnimate(displayID: CGDirectDisplayID, seconds: Int, scroll: Int?) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let screen = NSScreen.screens.first(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
    }) else { die("no display \(displayID)") }
    let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.level = .floating
    let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
    view.wantsLayer = true
    window.contentView = view
    window.orderFrontRegardless()

    // A noise page twice the screen's height, in pixels, scrolled by moving
    // its layer; it wraps around once it has scrolled by one screen.
    let page = CALayer()
    if scroll != nil {
        let scale = screen.backingScaleFactor
        let width = Int(screen.frame.width * scale), height = Int(screen.frame.height * scale) * 2
        var noise = [UInt8](repeating: 0, count: width * height * 4)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in stride(from: 0, to: noise.count, by: 8) {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            withUnsafeBytes(of: state) { word in
                for j in 0..<min(8, noise.count - i) { noise[i + j] = word[j] }
            }
        }
        let image = noise.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        }
        page.contents = image
        page.contentsScale = scale
        page.anchorPoint = .zero
        page.frame = CGRect(x: 0, y: -screen.frame.height, width: screen.frame.width, height: screen.frame.height * 2)
        view.layer?.addSublayer(page)
    }

    let screenHeight = screen.frame.height
    nonisolated(unsafe) let movingPage = page  // only touched on the main thread
    var frame = 0
    let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
        MainActor.assumeIsolated {
            frame += 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let scroll {
                let offset = CGFloat(frame * scroll).truncatingRemainder(dividingBy: screenHeight)
                movingPage.frame.origin.y = -screenHeight + offset
            } else {
                view.layer?.backgroundColor = NSColor(hue: CGFloat(frame % 60) / 60, saturation: 0.6,
                                                      brightness: 0.8, alpha: 1).cgColor
            }
            CATransaction.commit()
        }
    }
    RunLoop.main.add(timer, forMode: .common)
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { exit(0) }
    app.run()
    exit(0)
}
