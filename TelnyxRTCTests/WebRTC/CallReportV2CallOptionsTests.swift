//
//  CallReportV2CallOptionsTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// Regressions for the t025 call_started parity slice: the sanitized
/// `raw_call_options` (whole options, credentials redacted, SDPs dropped), the
/// typed option extraction (caller/destination strings, preferred codec names,
/// custom header names), and the Kotlin-owned `JsonElement` bridge for the
/// report payload.
final class CallReportV2CallOptionsTests: XCTestCase {

    // MARK: - raw_call_options sanitization

    func testRawCallOptionsRedactsCredentialHeaders() {
        let options: [String: Any] = [
            "callerName": "John Doe",
            "callerNumber": "15550001111",
            "customHeaders": [
                "X-Telnyx-Token": "secret-value",
                "X-Custom-Header": "value",
                "X-Carrier": "Bearer \(["eyJhbGciOiJIUzI1NiJ9", "eyJzdWIiOiIxMjM0NTY3ODkwIn0", "sig"].joined(separator: "."))"
            ]
        ]
        let sanitized = NativeV2RawCallOptions.sanitized(options)
        let headers = sanitized["customHeaders"] as? [String: String]
        XCTAssertEqual(headers?["X-Telnyx-Token"], "[REDACTED]")
        XCTAssertEqual(headers?["X-Custom-Header"], "value")
        XCTAssertEqual(headers?["X-Carrier"], "Bearer [REDACTED]")
    }

    func testRawCallOptionsRedactsNameValueHeaderPairs() {
        let options: [String: Any] = [
            "customHeaders": [
                ["name": "Authorization", "value": "Bearer abc.def"],
                ["name": "X-Plain", "value": "eyJpayload.sig"]
            ]
        ]
        let sanitized = NativeV2RawCallOptions.sanitized(options)
        let headers = sanitized["customHeaders"] as? [[String: String]]
        XCTAssertEqual(headers?.count, 2)
        XCTAssertEqual(headers?.first { $0["name"] == "Authorization" }?["value"], "[REDACTED]")
        XCTAssertEqual(headers?.first { $0["name"] == "X-Plain" }?["value"], "[REDACTED]")
    }

    func testRawCallOptionsDropsSdpKeysAndSecretKeys() {
        let options: [String: Any] = [
            "remoteSdp": "v=0 o=- 1 1 IN",
            "localSdp": "v=0 o=- 1 1 IN",
            "sdp": "v=0 o=- 1 1 IN",
            "password": "hunter2",
            "login_token": "tok",
            "callerNumber": "15550001111"
        ]
        let sanitized = NativeV2RawCallOptions.sanitized(options)
        XCTAssertNil(sanitized["remoteSdp"])
        XCTAssertNil(sanitized["localSdp"])
        XCTAssertNil(sanitized["sdp"])
        XCTAssertEqual(sanitized["password"] as? String, "[REDACTED]")
        XCTAssertEqual(sanitized["login_token"] as? String, "[REDACTED]")
        XCTAssertEqual(sanitized["callerNumber"] as? String, "15550001111")
    }

    func testRawCallOptionsKeepsMeasuredShape() {
        let options: [String: Any] = [
            "destinationNumber": "18004377950",
            "debug": true,
            "clientState": "c3RhdGU=",
            "preferredCodecs": [["mimeType": "audio/opus", "clockRate": 48000, "channels": 2]]
        ]
        let sanitized = NativeV2RawCallOptions.sanitized(options)
        XCTAssertEqual(sanitized["destinationNumber"] as? String, "18004377950")
        XCTAssertEqual((sanitized["debug"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual(sanitized["clientState"] as? String, "c3RhdGU=")
        let codecs = sanitized["preferredCodecs"] as? [[String: Any]]
        XCTAssertEqual(codecs?.count, 1)
        XCTAssertEqual(codecs?.first?["mimeType"] as? String, "audio/opus")
    }

    func testRawCallOptionsRemovesUnserializableValues() {
        let options: [String: Any] = [
            "callerNumber": "15550001111",
            "clockRate": Double.nan
        ]
        let sanitized = NativeV2RawCallOptions.sanitized(options)
        XCTAssertEqual(sanitized["callerNumber"] as? String, "15550001111")
        XCTAssertNil(sanitized["clockRate"])
    }

    // MARK: - Typed option extraction

    func testOptionStringOmitsMissingAndBlank() {
        let options: [String: Any] = ["callerName": "", "callerNumber": "15550001111"]
        XCTAssertNil(NativeV2RawCallOptions.optionString(options, "callerName"))
        XCTAssertNil(NativeV2RawCallOptions.optionString(options, "destinationNumber"))
        XCTAssertEqual(NativeV2RawCallOptions.optionString(options, "callerNumber"), "15550001111")
    }

    func testPreferredCodecNamesFollowJsShape() {
        let options: [String: Any] = [
            "preferredCodecs": [
                ["mimeType": "audio/opus", "clockRate": 48000, "channels": 2],
                ["mimeType": "audio/PCMU", "clockRate": 8000, "channels": 1],
                ["mimeType": "", "clockRate": 48000],
                ["mimeType": "audio/G722", "clockRate": 8000]
            ]
        ]
        XCTAssertEqual(NativeV2RawCallOptions.preferredCodecNames(options),
                       ["audio/opus/48000.0/2", "audio/PCMU/8000.0", "audio/G722/8000.0"])
        XCTAssertNil(NativeV2RawCallOptions.preferredCodecNames([:]))
    }

    func testCustomHeaderNamesOnly() {
        let options: [String: Any] = ["customHeaders": ["X-Custom-Header": "value", "X-Telnyx-Token": "secret"]]
        XCTAssertEqual(NativeV2RawCallOptions.customHeaderNames(options),
                       ["X-Custom-Header", "X-Telnyx-Token"])
        XCTAssertNil(NativeV2RawCallOptions.customHeaderNames([:]))
    }

    // MARK: - Kotlin JsonElement bridge

    #if canImport(TelnyxSharedModule)
    /// The sanitized options must survive the Kotlin-owned `jsonObject` bridge:
    /// a Foundation dictionary round-trips into Kotlin `JsonElement` values
    /// without being downgraded to an empty struct.
    @available(iOS 13.0, *)
    func testKotlinOptionsDecodeJsonElements() {
        let sanitized: [String: Any] = [
            "callerName": "John Doe",
            "debug": true,
            "preferredCodecs": [["mimeType": "audio/opus", "clockRate": 48000]]
        ]
        let raw = NativeV2RawCallOptions.kotlinOptions(sanitized)
        XCTAssertEqual(Set(raw.keys), Set(["callerName", "debug", "preferredCodecs"]))
        let empty = NativeV2RawCallOptions.kotlinOptions([:])
        XCTAssertTrue(empty.isEmpty)
    }
    #endif
}
