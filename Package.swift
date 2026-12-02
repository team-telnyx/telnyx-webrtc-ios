// swift-tools-version: 5.7
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

// The published TelnyxSharedModule 0.2.4 carries the shared Call Report V2
// runtime. TELNYX_KMP_LOCAL=1 opts a development checkout into the locally
// built XCFramework instead of the published release.
let localV2 = ProcessInfo.processInfo.environment["TELNYX_KMP_LOCAL"] == "1"
let sharedModuleTarget: Target = localV2
    ? .binaryTarget(name: "TelnyxSharedModule", path: "LocalArtifacts/TelnyxSharedModule.xcframework")
    : .binaryTarget(
        name: "TelnyxSharedModule",
        url: "https://github.com/team-telnyx/telnyx-shared-module/releases/download/0.2.4/TelnyxSharedModule-0.2.4.xcframework.zip",
        checksum: "91790ffb4912f3bbeaf3e95134b41c82b00b09f01f05d1395541ae1b08e1e866")
let sharedModuleDependency: [Target.Dependency] = [.target(name: "TelnyxSharedModule")]

let package = Package(
    name: "telnyx-webrtc-ios",
    products: [
        .library(
            name: "telnyx-webrtc-ios",
            targets: ["TelnyxRTC"]),
    ],
    dependencies: [
        .package(url: "https://github.com/daltoniam/Starscream.git", from: "4.0.8"),
        .package(url: "https://github.com/stasel/WebRTC.git", from: "150.0.0")
    ],
    targets: [
        .target(
            name: "TelnyxRTC",
            dependencies: [
                .product(name: "Starscream", package: "Starscream"),
                .product(name: "WebRTC", package: "WebRTC")
            ] + sharedModuleDependency,
            path: "TelnyxRTC",
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: [.define("TELNYX_CALL_REPORT_V2")]),
        sharedModuleTarget
    ],
    swiftLanguageVersions: [.v5]
)
