//
//  CallReportV2ErrorEventsTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// Coded `error` events raised from real `TxError` values (name/code/message with
/// the SDK code families); error-level SDK log lines stay `logs` (JS parity).
@available(iOS 13.0, *)
final class CallReportV2ErrorEventsTests: XCTestCase {

    // MARK: - TxError coded mapping

    func testTxErrorTelemetryMapping() {
        XCTAssertEqual(TxError.callFailed(reason: .reconnectFailed).telemetryName, "TxError")
        XCTAssertEqual(TxError.callFailed(reason: .reconnectFailed).telemetryCode, "44000")
        XCTAssertEqual(TxError.callFailed(reason: .destinationNumberIsRequired).telemetryCode, "44000")
        XCTAssertEqual(TxError.socketConnectionFailed(reason: .socketNotConnected).telemetryCode, "45000")
        XCTAssertEqual(TxError.clientConfigurationFailed(reason: .tokenIsRequired).telemetryCode, "46000")
        XCTAssertEqual(TxError.serverError(reason: .gatewayNotRegistered).telemetryCode, "46000")
        let server = TxError.serverError(reason: .signalingServerError(message: "bad request", code: "-32000"))
        XCTAssertEqual(server.telemetryCode, "45000")
        XCTAssertEqual(server.telemetryServerCode, "-32000")
        XCTAssertEqual(server.telemetryMessage.contains("bad request"), true)
    }

    func testTxErrorMessageScrubsCredentials() {
        let bearer = TxError.serverError(reason: .signalingServerError(
            message: "Bearer \(["eyJhbGciOiJIUzI1NiJ9", "eyJzdWIiOiIxMjM0NTY3ODkwIn0", "sig"].joined(separator: "."))", code: "1"))
        XCTAssertFalse(bearer.telemetryMessage.contains("eyJzdWIiOiIxMjM0NTY3ODkwIn0.sig"))
        XCTAssertTrue(bearer.telemetryMessage.contains("Bearer [REDACTED]"))
    }

    // MARK: - The event reaches the capture

    private func decode(_ frames: [String]) -> [[String: Any]] {
        frames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return rpc["params"] as? [String: Any]
        }
    }

    #if canImport(TelnyxSharedModule)
    /// The coded error event reaches the capture: the owner queue must drain (the
    /// drain hook is the real completion signal for every queued observation) before
    /// the frames snapshot, and the assertions run on the test thread after the wait
    /// so a slow runner can never attribute this test's failures to a later test.
    func testErrorEventCarriesCodedInfo() {
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        let report = CallReportV2()
        report.configure(config, environment: "development")
        report.error(TxError.callFailed(reason: .reconnectFailed), isFatal: true)
        let drained = expectation(description: "owner queue drained")
        report.whenDrainedForTesting { drained.fulfill() }
        wait(for: [drained], timeout: 30)
        var events: [[String: Any]] = []
        let lock = NSLock()
        let expectation = expectation(description: "captured error event")
        report.capturedFrames { frames in
            lock.lock()
            events = self.decode(frames)
            lock.unlock()
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 10)
        lock.lock()
        let decoded = events
        lock.unlock()
        let errorEvent = decoded.first { $0["name"] as? String == "error" }?["payload"] as? [String: Any]
        let info = errorEvent?["error"] as? [String: Any]
        XCTAssertEqual(info?["name"] as? String, "TxError")
        XCTAssertEqual(info?["code"] as? String, "44000")
        XCTAssertEqual((errorEvent?["is_fatal"] as? NSNumber)?.boolValue, true)
    }
    #endif
}
