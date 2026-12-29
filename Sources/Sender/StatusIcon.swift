import AppKit

/// The menu bar icon: a display and its cable, as on the app icon. The plain
/// "display" SF Symbol would pass for one of macOS's own display controls.
/// Made to sit beside SF Symbols: the display's top, the width of its lines
/// (1.1 points) and the shade of its screen (30%) are those of "display". A
/// template, so macOS colors it for the menu bar.
func statusIcon() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        let line: CGFloat = 1.1
        let display = NSRect(x: 1, y: 5.4, width: 16, height: 10.5)
        let frame = NSBezierPath(roundedRect: display.insetBy(dx: line / 2, dy: line / 2), xRadius: 1.15, yRadius: 1.15)
        frame.lineWidth = line
        NSColor.black.withAlphaComponent(0.3).set()
        frame.fill()
        NSColor.black.set()
        frame.stroke()

        // The stand: a neck and a rounded foot.
        NSRect(x: 7.4, y: display.minY - 1.3, width: 3.2, height: 1.5).fill()
        NSBezierPath(roundedRect: NSRect(x: 6.3, y: display.minY - 2, width: 5.4, height: line), xRadius: line / 2, yRadius: line / 2).fill()

        // The cable drops from the display, leaning a little left, bows left and
        // sweeps off to the right. It bends alike on both sides of each turn, with
        // no kinks.
        let cable = NSBezierPath()
        cable.lineWidth = line
        cable.lineCapStyle = .round
        cable.move(to: NSPoint(x: 4.7, y: 5.6))
        cable.line(to: NSPoint(x: 4.53, y: 5.13))
        cable.curve(to: NSPoint(x: 1.6, y: 2.7), controlPoint1: NSPoint(x: 4.08, y: 3.91), controlPoint2: NSPoint(x: 1.6, y: 4.15))
        cable.curve(to: NSPoint(x: 12.2, y: 2.3), controlPoint1: NSPoint(x: 1.6, y: 0.37), controlPoint2: NSPoint(x: 8, y: 2.3))
        cable.curve(to: NSPoint(x: 16.6, y: 0.8), controlPoint1: NSPoint(x: 14.11, y: 2.3), controlPoint2: NSPoint(x: 15.4, y: 1.9))
        cable.stroke()
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Retarget"
    return image
}
