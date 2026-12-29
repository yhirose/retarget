import CGVirtualDisplay
import CoreGraphics
import Foundation

/// A virtual 27" 5K display (2560x1440 points, HiDPI, 60 Hz, Display P3) that
/// exists for as long as the returned object, and so this process, lives.
/// The vendor, product and serial numbers stay the same from run to run so
/// macOS remembers where the display was arranged.
func makeVirtual5KDisplay() throws -> CGVirtualDisplay {
    let descriptor = CGVirtualDisplayDescriptor()
    descriptor.name = "Retarget"
    descriptor.maxPixelsWide = 5120
    descriptor.maxPixelsHigh = 2880
    descriptor.sizeInMillimeters = CGSize(width: 597, height: 336)  // 27" 16:9
    descriptor.vendorID = 0x696D  // "im", arbitrary but fixed
    descriptor.productID = 0x6470  // "dp"
    descriptor.serialNum = 1
    // Display P3 primaries and D65 white.
    descriptor.redPrimary = CGPoint(x: 0.680, y: 0.320)
    descriptor.greenPrimary = CGPoint(x: 0.265, y: 0.690)
    descriptor.bluePrimary = CGPoint(x: 0.150, y: 0.060)
    descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
    // Not the main queue: the main thread just sleeps once streaming starts.
    descriptor.queue = DispatchQueue(label: "virtual-display")
    descriptor.terminationHandler = { _, _ in log("virtual display terminated by the system") }

    guard let display = CGVirtualDisplay(descriptor: descriptor) else {
        throw VirtualDisplayError("could not create the virtual display")
    }
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 1
    settings.modes = [CGVirtualDisplayMode(width: 2560, height: 1440, refreshRate: 60)]
    guard display.apply(settings) else {
        throw VirtualDisplayError("could not apply the virtual display mode")
    }
    return display
}

struct VirtualDisplayError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
