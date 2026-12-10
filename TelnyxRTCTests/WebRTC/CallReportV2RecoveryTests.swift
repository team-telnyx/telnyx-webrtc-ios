//
//  CallReportV2RecoveryTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// FIX4B B4: a dropped/recovering call is not terminal. The report stays in recovery
/// while the SDK reconnects; a recovery reattach ends the previous segment
/// `network_lost`/NORMAL_CLEARING with the `sdk:attach-recovery` initiator, and a
/// reconnection give-up ends it `network_lost`/RECOVERY_ON_TIMER_EXPIRE(102) with the
/// `sdk:reconnection-timeout` initiator. The client-level reconnection error is no
/// longer re-recorded call-less right after `call_ended`.
final class CallReportV2RecoveryTests: XCTestCase {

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
        let events_ = events
        lock.unlock()
        return events_
    }

    private func endedPayload(_ events: [[String: Any]]) -> [String: Any] {
        events.first { $0["name"] as? String == "call_ended" }?["payload"] as? [String: Any] ?? [:]
    }

    private func states(_ events: [[String: Any]]) -> [String] {
        events.filter { $0["name"] as? String == "call_state" }.map { event -> String in
            let payload = event["payload"] as? [String: Any] ?? [:]
            return "\(payload["previous_state"] ?? NSNull())->\(payload["state"] ?? "")"
        }
    }

    // MARK: - Drop keeps recovering; reattach ends the segment

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    func testDropKeepsTheCallRecoveringAndReattachEndsTheSegmentLikeJS() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        let original = report.begin(id: "recovered-call", outbound: true, reattach: false, trickleIce: true,
                                    forceRelay: false, iceServerCount: 1)
        original.state(.ACTIVE)
        original.state(.DROPPED(reason: .networkLost))
        var events = waitForFrames(report)
        var names = events.map { $0["name"] as? String }
        XCTAssertFalse(names.contains("call_ended"),
                       "a dropped network must not end the call")

        let reattached = report.begin(id: "recovered-call", outbound: true, reattach: true, trickleIce: true,
                                      forceRelay: false, iceServerCount: 1)
        reattached.state(.ACTIVE)
        events = waitForFrames(report)
        names = events.map { $0["name"] as? String }

        let ended = endedPayload(events)
        XCTAssertEqual(ended["end_reason"] as? String, "network_lost")
        XCTAssertEqual(ended["cause"] as? String, "NORMAL_CLEARING")
        XCTAssertEqual((ended["cause_code"] as? NSNumber)?.doubleValue ?? 0, 16.0, accuracy: 0.01)
        XCTAssertEqual(((ended["extra"] as? [String: Any])?["hangup_initiator"] as? String) ?? "",
                       "sdk:attach-recovery")
        XCTAssertEqual(ended["last_state"] as? String, "recovering")

        XCTAssertEqual(states(events), ["<null>->active", "active->recovering",
                                        "new->recovering", "recovering->active"])
        let order = names.compactMap { $0 }
        if let endIndex = order.lastIndex(of: "call_started"),
           let endedIndex = order.firstIndex(of: "call_ended") {
            XCTAssertLessThan(endedIndex, endIndex,
                              "the recovered segment ends before the reattached one starts")
        } else {
            XCTFail("expected one call_ended and two call_started events")
        }
        XCTAssertTrue(events
            .filter { ["call_started", "call_state", "call_ended"].contains(($0["name"] as? String) ?? "") }
            .allSatisfy { callId(of: $0) == "recovered-call" })
    }

    @available(iOS 13.0, *)
    func testReconnectionGivingUpOnARecoveringCallEndsItNetworkLost() {
        let report = makeCaptureOnlyReport()
        let call = report.begin(id: "lost-call", outbound: false, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        call.state(.ACTIVE)
        call.state(.DROPPED(reason: .networkLost))
        call.state(.DONE())
        call.finish(peer: nil, reason: CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                    local: true, sdkInitiated: false) {}
        let events = waitForFrames(report)

        let ended = endedPayload(events)
        XCTAssertEqual(ended["end_reason"] as? String, "network_lost")
        XCTAssertEqual(ended["cause"] as? String, "RECOVERY_ON_TIMER_EXPIRE")
        XCTAssertEqual((ended["cause_code"] as? NSNumber)?.doubleValue ?? 0, 102.0, accuracy: 0.01)
        XCTAssertEqual(ended["last_state"] as? String, "recovering")
        XCTAssertEqual(((ended["extra"] as? [String: Any])?["hangup_initiator"] as? String) ?? "",
                       "sdk:reconnection-timeout")
        XCTAssertTrue(callId(of: events.first { $0["name"] as? String == "call_ended" } ?? [:]) == "lost-call")
    }

    @available(iOS 13.0, *)
    func testGiveUpDoesNotRecordTheClientLevelErrorAgain() {
        let report = makeCaptureOnlyReport()
        let call = report.begin(id: "exhausted-call", outbound: false, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        call.state(.ACTIVE)
        call.state(.DROPPED(reason: .networkLost))
        call.state(.DONE())
        call.finish(peer: nil, reason: CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                    local: true, sdkInitiated: false) {}
        // The reconnect-timeout client error is app-facing only: every recovering call
        // already recorded its own terminal network_lost.
        report.error(TxError.callFailed(reason: .reconnectFailed), isFatal: true, recordInReport: false)
        let events = waitForFrames(report)
        XCTAssertFalse(events.contains { $0["name"] as? String == "error" },
                       "no call-less fatal error may follow the terminal call_ended")
    }
    #endif
}
