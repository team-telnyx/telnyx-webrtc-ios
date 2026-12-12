//
//  TxServerConfigurationEnvironmentTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

class TxServerConfigurationEnvironmentTests: XCTestCase {

    override func setUpWithError() throws {
        print("TxServerConfigurationEnvironmentTests:: setUpWithError")
    }

    override func tearDownWithError() throws {
        print("TxServerConfigurationEnvironmentTests:: tearDownWithError")
    }

    // MARK: - Init keeps the configured environment

    /**
     Test that passing an environment alongside a custom signalingServer URL is
     stored, instead of silently falling back to `.production`.
     */
    func testInitKeepsConfiguredEnvironmentWhenSignalingServerIsSet() {
        let development = TxServerConfiguration(signalingServer: URL(string: "wss://rtcdev.telnyx.com"),
                                                environment: .development)
        XCTAssertEqual(development.environment, .development)
        XCTAssertEqual(development.signalingServer.host, "rtcdev.telnyx.com")

        let production = TxServerConfiguration(signalingServer: URL(string: "wss://rtc.telnyx.com"),
                                               environment: .production)
        XCTAssertEqual(production.environment, .production)
    }

    /**
     Test that rebuilding a configuration from another configuration's resolved
     `signalingServer` (as `serverConfigurationForConnection` and the push path do)
     keeps the `.development` environment.
     */
    func testRebuiltConfigurationKeepsDevelopmentEnvironment() {
        let original = TxServerConfiguration(environment: .development)
        XCTAssertEqual(original.environment, .development)

        let rebuilt = TxServerConfiguration(signalingServer: original.signalingServer,
                                            webRTCIceServers: original.webRTCIceServers,
                                            environment: original.environment,
                                            pushMetaData: nil,
                                            region: original.region)
        XCTAssertEqual(rebuilt.environment, .development)
        XCTAssertEqual(rebuilt.callReportV2EnvironmentName, "development")
        XCTAssertEqual(rebuilt.signalingServer.host, "rtcdev.telnyx.com")

        let rebuiltFromPush = TxServerConfiguration(signalingServer: original.signalingServer,
                                                    webRTCIceServers: nil,
                                                    environment: original.environment,
                                                    pushMetaData: ["voice_sdk_id": "abc-DEF-123"],
                                                    region: .auto)
        XCTAssertEqual(rebuiltFromPush.environment, .development)
        XCTAssertEqual(rebuiltFromPush.callReportV2EnvironmentName, "development")
    }

    // MARK: - Call Report V2 environment helper

    /**
     Test the helper resolves development for a custom signaling server pointing at
     the bare development host, even when the configured environment stays `.production`.
     */
    func testHelperResolvesDevelopmentForBareRtcdevHost() {
        let environment = TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://rtcdev.telnyx.com"))
        XCTAssertEqual(environment, .development)
    }

    /**
     Test the helper resolves development for region-prefixed development hosts.
     */
    func testHelperResolvesDevelopmentForRegionPrefixedRtcdevHosts() {
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://eu.rtcdev.telnyx.com")), .development)
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://us-central.rtcdev.telnyx.com")), .development)
    }

    /**
     Test the helper resolves production for the production signaling host.
     */
    func testHelperResolvesProductionForProductionHost() {
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://rtc.telnyx.com")), .production)
    }

    /**
     Test the helper never resolves development from a host that merely embeds the
     development host name as a substring: only exact hosts (optionally prefixed with
     a single region label) count.
     */
    func testHelperRejectsEmbeddedRtcdevHosts() {
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://rtcdev.telnyx.com.evil.example")), .production)
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://evil.example/?h=rtcdev.telnyx.com")), .production)
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://sub.domain.rtcdev.telnyx.com")), .production)
    }

    /**
     Test the helper resolves production when no signaling server is set and the
     environment is the default `.production`.
     */
    func testHelperResolvesProductionForNilServerAndProductionEnvironment() {
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: nil), .production)
    }

    /**
     Test an explicitly configured `.development` environment is honored even when the
     signaling host is not a development host.
     */
    func testHelperHonorsExplicitDevelopmentEnvironment() {
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .development,
            signalingServer: URL(string: "wss://rtc.telnyx.com")), .development)
    }

    /**
     Test the host comparison is case-insensitive.
     */
    func testHelperIsCaseInsensitive() {
        XCTAssertEqual(TxServerConfiguration.callReportV2Environment(
            environment: .production,
            signalingServer: URL(string: "wss://RTCDEV.TELNYX.COM")), .development)
    }

    // MARK: - Instance environment name

    /**
     Test the instance name used by `callReportV2.configure(...)` / `anonymous(...)`:
     a custom `.production` configuration pointing at the development host reports
     `development`, while the default configuration reports `production`.
     */
    func testInstanceEnvironmentNameMatchesResolvedEnvironment() {
        XCTAssertEqual(TxServerConfiguration(
            signalingServer: URL(string: "wss://rtcdev.telnyx.com")).callReportV2EnvironmentName,
            "development")
        XCTAssertEqual(TxServerConfiguration().callReportV2EnvironmentName, "production")
        XCTAssertEqual(TxServerConfiguration(
            environment: .development).callReportV2EnvironmentName, "development")
    }
}
