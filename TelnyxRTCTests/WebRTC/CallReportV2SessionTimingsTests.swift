//
//  CallReportV2SessionTimingsTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// Regressions for the t025 session-timings parity slice: `time_to_ready_ms`
/// measures from client creation (not socket start), `connect_to_ready_ms` keeps
/// its socket anchor, and the server's `reattached_sessions` reach the
/// `client_ready` payload as `reattached_call_ids` for exactly one connect cycle.
final class CallReportV2SessionTimingsTests: XCTestCase {

    // MARK: - Event decoding

    private func decode(_ frames: [String]) -> [[String: Any]] {
        frames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return rpc["params"] as? [String: Any]
        }
    }

    private func payload(named name: String, in events: [[String: Any]]) -> [String: Any]? {
        events.first { $0["name"] as? String == name }?["payload"] as? [String: Any]
    }

    // MARK: - Ready chain driver

    /// Drives one connect cycle through the owner: socket start, open, login and
    /// its confirmed result, then REGED. `reattachedSessions` may be armed before
    /// the ready to emulate the CLIENT_READY message.
    @available(iOS 13.0, *)
    private func connectCycle(_ report: CallReportV2, cycle: Int, reattached: [Any]? = nil) {
        report.socketStarted(url: URL(string: "wss://loopback.invalid/\(cycle)")!)
        report.opened()
        report.signaling("{\"id\":\"login-\(cycle)\",\"method\":\"login\",\"params\":{\"login\":\"probe\",\"passwd\":\"pw\"}}",
                         outbound: true)
        report.signaling("{\"id\":\"login-\(cycle)\",\"result\":{\"sessid\":\"session-\(cycle)\"}}", outbound: false)
        if let reattached = reattached { report.reattachedSessions(reattached) }
        report.ready()
    }

    private func makeCaptureOnlyReport() -> CallReportV2 {
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        let report = CallReportV2()
        report.configure(config, environment: "development")
        return report
    }

    /// Waits for the owner queue to fully drain (the real completion signal for
    /// every queued observation), then returns the captured frames. Assertions run
    /// on the test thread after the wait so a slow runner can never attribute this
    /// suite's failures to a later test.
    private func waitForFrames(_ report: CallReportV2, timeout: TimeInterval = 30) -> [[String: Any]] {
        let drained = expectation(description: "owner queue drained")
        report.whenDrainedForTesting { drained.fulfill() }
        wait(for: [drained], timeout: timeout)
        let lock = NSLock()
        var decoded: [[String: Any]] = []
        let expectation = expectation(description: "captured frames")
        report.capturedFrames { frames in
            lock.lock()
            decoded = self.decode(frames)
            lock.unlock()
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: timeout)
        lock.lock()
        let events = decoded
        lock.unlock()
        return events
    }

    // MARK: - time_to_ready_ms from client creation

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    func testTimeToReadyMeasuresFromClientCreation() {
        let report = makeCaptureOnlyReport()
        connectCycle(report, cycle: 1)
        let events = waitForFrames(report)
        let timings = payload(named: "session_timings", in: events)
        XCTAssertNotNil(timings, "session_timings must be emitted after REGED")
        let timeToReady = (timings?["time_to_ready_ms"] as? NSNumber)?.doubleValue
        let connectToReady = (timings?["connect_to_ready_ms"] as? NSNumber)?.doubleValue
        let socketConnect = (timings?["socket_connect_ms"] as? NSNumber)?.doubleValue
        XCTAssertGreaterThan(timeToReady ?? 0, 0)
        XCTAssertGreaterThan(connectToReady ?? 0, 0)
        // time_to_ready covers the whole client lifetime, so it is never shorter
        // than the socket-anchored connect_to_ready of the same cycle.
        XCTAssertGreaterThanOrEqual(timeToReady ?? 0, connectToReady ?? 0)
        XCTAssertGreaterThanOrEqual(connectToReady ?? 0, socketConnect ?? 0)
        XCTAssertEqual((timings?["is_reconnect"] as? NSNumber)?.boolValue, false)
    }

    // MARK: - reattached_sessions propagation

    @available(iOS 13.0, *)
    func testReattachedSessionsReachClientReadyForOneCycle() {
        let report = makeCaptureOnlyReport()
        connectCycle(report, cycle: 1, reattached: ["call-a", 42, "call-b", "call-a"])
        let events = waitForFrames(report)
        let ready = payload(named: "client_ready", in: events)
        XCTAssertEqual(ready?["reattached_call_ids"] as? [String], ["call-a", "call-b", "call-a"],
                       "only string entries survive, in server order")
    }

    @available(iOS 13.0, *)
    func testReattachedSessionsClearAfterEachReady() {
        let report = makeCaptureOnlyReport()
        connectCycle(report, cycle: 1, reattached: ["call-a", "call-b"])
        connectCycle(report, cycle: 2)
        let events = waitForFrames(report)
        let readyEvents = events.filter { $0["name"] as? String == "client_ready" }
        XCTAssertEqual(readyEvents.count, 2, "one client_ready per connect cycle")
        let first = readyEvents[0]["payload"] as? [String: Any]
        let second = readyEvents[1]["payload"] as? [String: Any]
        XCTAssertEqual(first?["reattached_call_ids"] as? [String], ["call-a", "call-b"])
        XCTAssertEqual(second?["reattached_call_ids"] as? [String], [],
                       "the list is consumed by its own cycle and cleared")
        XCTAssertEqual((second?["is_reconnect"] as? NSNumber)?.boolValue, true,
                       "the second cycle reconnects")
    }
    #endif
}
