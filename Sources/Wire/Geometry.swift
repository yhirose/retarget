import CoreGraphics

/// Where a `content`-sized screen appears inside `bounds`: as large as fits,
/// aspect ratio kept, centered.
public func fittedRect(content: CGSize, in bounds: CGSize) -> CGRect {
    let scale = min(bounds.width / content.width, bounds.height / content.height)
    let size = CGSize(width: content.width * scale, height: content.height * scale)
    return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                  width: size.width, height: size.height)
}

/// Where a pointer at `point` goes when a mouse moves it by `delta`, given the
/// bounds of every display, in global coordinates: anywhere on a display,
/// crossing from one to another where they touch; off all of them, it stops
/// at the edge of the display it was on and slides along it.
public func movedPointer(from point: CGPoint, by delta: CGVector, within displays: [CGRect]) -> CGPoint {
    let target = CGPoint(x: point.x + delta.dx, y: point.y + delta.dy)
    if displays.contains(where: { $0.contains(target) }) { return target }
    guard let current = displays.first(where: { $0.contains(point) }) ?? displays.first else { return point }
    return CGPoint(x: min(max(target.x, current.minX), current.maxX - 1),
                   y: min(max(target.y, current.minY), current.maxY - 1))
}
