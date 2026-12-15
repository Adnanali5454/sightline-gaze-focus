// swift-tools-version: 6.0
// Sightline: moves keyboard focus to the display, window, or pane you are looking at.
//
// Build with `make` (see Makefile). Xcode is not required: scripts/bundle.sh assembles and signs
// Sightline.app from the SwiftPM build products.
import PackageDescription

let package = Package(
    name: "Sightline",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Sightline", targets: ["Sightline"]),
        .executable(name: "ax-dump", targets: ["AXDump"]),
    ],
    targets: [
        // Pure decision logic and models. Imports Foundation only (CGPoint/CGRect come from its
        // CoreGraphics re-export); never calls camera, Vision, Accessibility or display APIs.
        .target(name: "SightlineCore"),

        // Objective-C @try/@catch shim. AVFoundation reports misuse with Objective-C exceptions, which Swift
        // cannot catch; the camera module runs every AVFoundation mutator through it.
        .target(name: "ObjCTry"),

        // System adapters: camera, Vision, Accessibility, CoreGraphics displays/events, notifications,
        // login item, hotkey. Everything that talks to macOS lives here.
        .target(name: "SightlinePlatform", dependencies: ["SightlineCore", "ObjCTry"]),

        // Composition: wires the camera pipeline, models, decision engine and focus execution, and
        // exposes the observable app model the UI renders.
        .target(name: "SightlineRuntime", dependencies: ["SightlineCore", "SightlinePlatform"]),

        // Menu bar, settings, onboarding, calibration overlay, gaze dot, diagnostics.
        .target(name: "SightlineUI", dependencies: ["SightlineCore", "SightlinePlatform", "SightlineRuntime"]),

        // The app executable; scripts/bundle.sh wraps it into Sightline.app.
        .executableTarget(
            name: "Sightline",
            dependencies: ["SightlineUI", "SightlineRuntime", "SightlinePlatform", "SightlineCore"]
        ),

        // Developer tool that prints Accessibility trees (stands in for Xcode's Accessibility Inspector).
        .executableTarget(name: "AXDump", dependencies: ["SightlinePlatform", "SightlineCore"], path: "Sources/ax-dump"),

        .testTarget(
            name: "SightlineCoreTests",
            dependencies: ["SightlineCore"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
