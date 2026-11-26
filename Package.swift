// swift-tools-version:5.9
// The Linux command-line build of Services Hub (#28 phase 3): `services-hub`
// with scan, list, favorite, serve, pair and machine. The macOS app and its
// CLI build with `Services Hub.xcodeproj`, not with this package.
//
// The Linux build shares the app's Darwin-free core files (scanner model,
// sections, dashboard check, pairing protocol) by listing them here; it never
// compiles AppKit, SwiftUI or launchd code.
//
// On macOS (#40) plain `swift build` / `swift test` still work: the files in
// Sources/ServicesHubLinux and Tests/Linux are wrapped in `#if os(Linux)`, so
// there they compile just the shared core and Tests/Linux/SharedCoreTests.swift.
// scripts/tests/test_swift_package.py keeps it that way.
import Foundation
import PackageDescription

let sharedCore = [
    "ServicesHub/ControlProtocol.swift",
    "ServicesHub/MachineStore.swift",
    "ServicesHub/PeerHTTP.swift",
    "ServicesHub/PeerScan.swift",
    "ServicesHub/RemoteMachines.swift",
    "ServicesHub/ServiceDiscovery.swift",
    "ServicesHub/ServiceSections.swift",
    "ServicesHub/WebPageProbe.swift",
]

/// Everything else in the app's folder (SwiftUI, AppKit, launchd, resources).
let appFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Sources/ServicesHub").path
let appOnly = ((try? FileManager.default.contentsOfDirectory(atPath: appFolder)) ?? [])
    .map { "ServicesHub/" + $0 }.filter { !sharedCore.contains($0) }.sorted()

/// `-warnings-as-errors` only where this package is the product (Linux). On
/// macOS the shared core is the app's code, whose warnings the Xcode project
/// decides on; this build there is only a compile check.
let strict: [SwiftSetting] = [.unsafeFlags(["-warnings-as-errors"], .when(platforms: [.linux]))]

let package = Package(
    name: "services-hub",
    // The app's deployment target; ignored on Linux.
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "services-hub", targets: ["services-hub"]),
    ],
    targets: [
        .target(
            name: "ServicesHubLinuxKit",
            path: "Sources",
            // The app's resources and other targets are not part of this build.
            exclude: appOnly + ["ServicesHubWidget", "TicToolsTheme", "ServicesHubCLI", "ServicesHubLinuxMain"],
            sources: sharedCore + ["ServicesHubLinux"],
            swiftSettings: strict
        ),
        .executableTarget(
            name: "services-hub",
            dependencies: ["ServicesHubLinuxKit"],
            path: "Sources/ServicesHubLinuxMain",
            swiftSettings: strict
        ),
        .testTarget(
            name: "ServicesHubLinuxTests",
            dependencies: ["ServicesHubLinuxKit"],
            path: "Tests/Linux",
            resources: [.copy("Fixtures")]
        ),
    ]
)
