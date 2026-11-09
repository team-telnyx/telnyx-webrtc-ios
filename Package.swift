// swift-tools-version: 5.7
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

// Development-only artifact; no package release is required to exercise the integration.
let localV2 = ProcessInfo.processInfo.environment["TELNYX_KMP_LOCAL"] == "1"
let localTargets: [Target] = localV2 ? [
    .binaryTarget(name: "TelnyxSharedModule", path: "LocalArtifacts/TelnyxSharedModule.xcframework")
] : []
let localDependencies: [Target.Dependency] = localV2 ? [.target(name: "TelnyxSharedModule")] : []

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
            ] + localDependencies,
            path: "TelnyxRTC",
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: localV2 ? [.define("TELNYX_CALL_REPORT_V2")] : []
        )
    ] + localTargets,
    swiftLanguageVersions: [.v5]
)
