// swift-tools-version: 5.7
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

// The published TelnyxSharedModule 0.2.11 carries the shared Call Report V2
// runtime. TELNYX_KMP_LOCAL=1 opts a development checkout into the locally
// built XCFramework instead of the published release.
let localV2 = ProcessInfo.processInfo.environment["TELNYX_KMP_LOCAL"] == "1"
let sharedModuleTarget: Target = localV2
    ? .binaryTarget(name: "TelnyxSharedModule", path: "LocalArtifacts/TelnyxSharedModule.xcframework")
    : .binaryTarget(
        name: "TelnyxSharedModule",
        url: "https://github.com/team-telnyx/telnyx-shared-module/releases/download/0.2.11/TelnyxSharedModule-0.2.11.xcframework.zip",
        checksum: "7b5b03bf845916157ff9aede5afe97ce4262073cb8a41c81df374bb1ce075869")
let sharedModuleDependency: [Target.Dependency] = [.target(name: "TelnyxSharedModule")]

let package = Package(
    name: "telnyx-webrtc-ios",
    products: [
        .library(
            name: "telnyx-webrtc-ios",
            targets: ["TelnyxRTC"]),
        .library(
            name: "TelnyxSharedModule",
            targets: ["TelnyxSharedModule"]),
    ],
    dependencies: [
        .package(url: "https://github.com/daltoniam/Starscream.git", from: "4.0.8"),
        .package(url: "https://github.com/team-telnyx/ios-webrtc-library.git", from: "150.0.1")
    ],
    targets: [
        .target(
            name: "TelnyxRTC",
            dependencies: [
                .product(name: "Starscream", package: "Starscream"),
                .product(name: "TelnyxWebRTC", package: "ios-webrtc-library")
            ] + sharedModuleDependency,
            path: "TelnyxRTC",
            resources: [.copy("PrivacyInfo.xcprivacy")],
            swiftSettings: [.define("TELNYX_CALL_REPORT_V2")]),
        sharedModuleTarget
    ],
    swiftLanguageVersions: [.v5]
)
