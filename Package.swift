// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "retarget",
    platforms: [.macOS(.v13)],  // receiver: iMac 2017 tops out at macOS 13
    dependencies: [
        // Updates; exact, so a release is built from the code that was checked.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        // Wire format and blocking TCP helpers.
        .target(name: "Wire", path: "Sources/Wire"),
        // Private CoreGraphics API for creating the virtual display (sender only).
        .target(name: "CGVirtualDisplay", path: "Sources/CGVirtualDisplay",
                linkerSettings: [.linkedFramework("CoreGraphics")]),
        // What both apps need as apps: "Open at Login", the setup window.
        .target(name: "AppSupport", path: "Sources/AppSupport"),
        // Sparkle updates, with the rule both apps share; apart so the tests do not link Sparkle.
        .target(name: "Updates", dependencies: [.product(name: "Sparkle", package: "Sparkle")],
                path: "Sources/Updates"),
        .executableTarget(name: "retarget-sender", dependencies: ["Wire", "CGVirtualDisplay", "AppSupport", "Updates"],
                          path: "Sources/Sender"),
        .executableTarget(name: "retarget-receiver", dependencies: ["Wire", "AppSupport", "Updates"],
                          path: "Sources/Receiver"),
        .executableTarget(name: "retarget-bench", dependencies: ["Wire"], path: "Sources/Bench"),
        .testTarget(name: "WireTests", dependencies: ["Wire"], path: "Tests/WireTests"),
        .testTarget(name: "AppSupportTests", dependencies: ["AppSupport"], path: "Tests/AppSupportTests"),
    ]
)
