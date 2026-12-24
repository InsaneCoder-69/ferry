// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MTPKit",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "MTPKit", targets: ["MTPKit"]),
        .executable(name: "mtpcli", targets: ["mtpcli"]),
        .executable(name: "Ferry", targets: ["Ferry"]),
    ],
    targets: [
        // The transfer engine: pure Swift, links only system frameworks.
        .target(name: "MTPKit", linkerSettings: [.linkedFramework("IOUSBHost"), .linkedFramework("IOKit")]),
        // Command-line front end.
        .executableTarget(name: "mtpcli", dependencies: ["MTPKit"]),

        // App, headless layer: device states, hot-plug, transfer queue, confinement. No views.
        .target(name: "FerryCore", dependencies: ["MTPKit"]),
        // Phone link: wire protocol, crypto, TCP server (docs/LINK-PROTOCOL.md). No UI.
        .target(name: "LinkCore"),
        // Continuity side of the app: menu-bar item, clipboard, notifications, files, ring, lock.
        .target(name: "FerryLink", dependencies: ["LinkCore"], linkerSettings: [.linkedFramework("AVFoundation"), .linkedFramework("CoreMedia"),
                                                                    .linkedFramework("IOUSBHost"), .linkedFramework("IOKit"),
                                                                    .linkedFramework("VideoToolbox"), .linkedFramework("CoreImage"), .linkedFramework("IOBluetooth"), .linkedFramework("CoreAudio"),
                                                                    .linkedFramework("MediaPlayer"), .linkedFramework("ScreenCaptureKit")]),
        // App, AppKit views and controllers.
        .target(name: "FerryUI", dependencies: ["FerryCore", "FerryLink", "MTPKit", "LinkCore"], linkerSettings: [.linkedFramework("AppKit")]),
        // App executable (bundled into Ferry.app by scripts/bundle.sh).
        .executableTarget(name: "Ferry", dependencies: ["FerryUI"]),
        // Wired Internet's root helper (installed once with the user's password): makes the network interface Ferry
        // feeds with the phone's USB tethering. Bundled at Ferry.app/Contents/Helpers/ferry-netd.
        .executableTarget(name: "ferry-netd", linkerSettings: [.linkedFramework("Security"), .linkedFramework("SystemConfiguration")]),

        // Test-only code. Never linked into Ferry or mtpcli.
        .target(name: "FakePhone", dependencies: ["MTPKit", "FerryCore"]),
        .executableTarget(name: "mtpkit-selftest", dependencies: ["MTPKit", "FakePhone"]),
        // Headless tests of FerryCore against the simulated phone.
        .executableTarget(name: "ferry-harness", dependencies: ["FerryCore", "FakePhone", "LinkCore"]),
        // Renders the app's windows against the simulated phone to PNG files, for visual review.
        .executableTarget(name: "ferry-shots", dependencies: ["FerryUI", "FakePhone"]),
        // Drives the real window (drops, drag-out, rename, delete, alerts, Stop, Quit) against the simulated phone,
        // or with --real inside a test folder the app creates and deletes on the connected phone.
        .executableTarget(name: "ferry-uitest", dependencies: ["FerryUI", "FakePhone"]),
    ],
    swiftLanguageModes: [.v5]
)
