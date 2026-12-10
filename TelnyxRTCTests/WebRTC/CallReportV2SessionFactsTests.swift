//
//  CallReportV2SessionFactsTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// FIX4B B1/B2: shared session facts raised while a call is live (socket closed/failed,
/// untokenized session errors, network changes) are stamped with that call's call_id by
/// the recorder fan-out, like JS stamping the active call; the network offline/online
/// edge names its trigger and never re-emits an unchanged state.
final class CallReportV2SessionFactsTests: XCTestCase {

    // MARK: - Helpers

    private func decode(_ frames: [String]) -> [[String: Any]] {
        frames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return rpc["params"] as? [String: Any]
        }
    }

    private func callId(of event: [String: Any]) -> String? {
        (event["ids"] as? [String: Any])?["call_id"] as? String
    }

    private func makeCaptureOnlyReport() -> CallReportV2 {
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        let report = CallReportV2()
        report.configure(config, environment: "development")
        return report
    }

    /// Waits for the owner queue to fully drain, then snapshots the capture.
    private func waitForFrames(_ report: CallReportV2, timeout: TimeInterval = 30) -> [[String: Any]] {
        let drained = expectation(description: "owner queue drained")
        report.whenDrainedForTesting { drained.fulfill() }
        wait(for: [drained], timeout: timeout)
        let lock = NSLock()
        var events: [[String: Any]] = []
        let framesExpectation = expectation(description: "captured frames")
        report.capturedFrames { frames in
            lock.lock()
            events = self.decode(frames)
            lock.unlock()
            framesExpectation.fulfill()
        }
        wait(for: [framesExpectation], timeout: timeout)
        lock.lock()
        let decoded = events
        lock.unlock()
        return decoded
    }

    // MARK: - In-call session facts carry the active call id

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    func testSessionSocketAndNetworkFactsDuringACallCarryTheActiveCallId() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        report.network(.wifi)
        let call = report.begin(id: "live-call", outbound: true, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        report.socketClosed(code: 1006, local: false, reconnect: true, failed: true)
        report.socketClosed(code: 1001, local: false, reconnect: true)
        report.error(TxError.socketConnectionFailed(reason: .socketNotConnected), isFatal: true)
        report.network(.noConnection)
        report.network(.noConnection)
        report.network(.wifi)
        let events = waitForFrames(report)

        let network = events.filter { $0["name"] as? String == "network_changed" }
        XCTAssertEqual(network.map { callId(of: $0) }, [nil, "live-call", "live-call"],
                       "the initial fact stays SDK-scoped; in-call transitions are stamped")
        let triggers = network.compactMap { (($0["payload"] as? [String: Any])?["extra"] as? [String: Any])?["trigger"] as? String }
        XCTAssertEqual(triggers, ["initial", "offline", "online"])
        XCTAssertEqual((network[1]["payload"] as? [String: Any])?["network_type"] as? String, "none")
        XCTAssertEqual(((network[1]["payload"] as? [String: Any])?["online"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual(network.count, 3, "an unchanged state never re-emits")

        let errors = events.filter { $0["name"] as? String == "error" }
        XCTAssertFalse(errors.isEmpty)
        XCTAssertTrue(errors.allSatisfy { callId(of: $0) == "live-call" })

        for name in ["socket_closed", "socket_failed"] {
            let event = events.first { $0["name"] as? String == name }
            XCTAssertNotNil(event, "\(name) must be captured")
            XCTAssertEqual(callId(of: event ?? [:]), "live-call")
        }
        _ = call
    }

    @available(iOS 13.0, *)
    func testSessionFactsStayCallLessWithoutActiveCalls() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        report.network(.wifi)
        report.network(.noConnection)
        report.error(TxError.socketConnectionFailed(reason: .socketNotConnected), isFatal: true)
        report.socketClosed(code: nil, local: true, reconnect: false, failed: false)
        let events = waitForFrames(report)
        let stampable = events.filter { ["network_changed", "socket_closed", "socket_failed", "error"].contains($0["name"] as? String) }
        XCTAssertTrue(stampable.allSatisfy { callId(of: $0) == nil },
                      "with no active call the shared facts stay call-less")
    }
    #endif
}
