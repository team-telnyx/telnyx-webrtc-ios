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

    // MARK: - W39 group B: JS session extras (groups 5/6/7)

    private func extra(_ name: String, in events: [[String: Any]], at index: Int = 0) -> [String: Any]? {
        let matching = events.filter { $0["name"] as? String == name }
        guard matching.indices.contains(index) else { return nil }
        return (matching[index]["payload"] as? [String: Any])?["extra"] as? [String: Any]
    }

    @available(iOS 13.0, *)
    func testSocketAndLoginCarryAttemptsAndRpcIds() {
        let report = makeCaptureOnlyReport()
        connectCycle(report, cycle: 1)
        connectCycle(report, cycle: 2)
        let events = waitForFrames(report)
        XCTAssertEqual((extra("socket_connect_started", in: events)?["attempt"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((extra("socket_connect_started", in: events)?["online"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((extra("socket_connect_started", in: events, at: 1)?["attempt"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((extra("socket_connected", in: events, at: 1)?["attempt"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(extra("login_started", in: events)?["rpc_id"] as? String, "login-1")
        XCTAssertEqual((extra("login_started", in: events, at: 1)?["attempt"] as? NSNumber)?.intValue, 2)
        let succeeded = extra("login_succeeded", in: events)
        XCTAssertEqual((succeeded?["attempt"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((succeeded?["server_result"] as? [String: Any])?["sessid"] as? String, "session-1")
    }

    @available(iOS 13.0, *)
    func testGatewayResultFeedsCheckAndClientReady() {
        let report = makeCaptureOnlyReport()
        report.socketStarted(url: URL(string: "wss://loopback.invalid/1")!)
        report.opened()
        report.signaling("{\"id\":\"login-1\",\"method\":\"login\",\"params\":{\"login\":\"probe\",\"passwd\":\"pw\"}}", outbound: true)
        report.signaling("{\"id\":\"login-1\",\"result\":{\"sessid\":\"session-1\"}}", outbound: false)
        report.gatewayCheckStarted(id: "gw-1")
        let params: [String: Any] = ["state": "REGED", "call_report_id": "crid-1", "password": "secret"]
        report.gatewayCheckResult(.REGED, id: "gw-1", params: params)
        report.gateway(.REGED)
        report.ready()
        let events = waitForFrames(report)
        XCTAssertEqual(extra("gateway_check_started", in: events)?["rpc_id"] as? String, "gw-1")
        let check = extra("gateway_check_succeeded", in: events)
        XCTAssertEqual(check?["rpc_id"] as? String, "gw-1")
        let checkResult = check?["server_result"] as? [String: Any]
        XCTAssertEqual(checkResult?["call_report_id"] as? String, "crid-1")
        XCTAssertNotEqual(checkResult?["password"] as? String, "secret", "credentials never leave the device")
        let gateway = extra("gateway_state", in: events)
        XCTAssertEqual(gateway?["source"] as? String, "result")
        XCTAssertNil(gateway?["since_previous_ms"], "the first gateway state has no previous")
        let ready = extra("client_ready", in: events)
        XCTAssertEqual(ready?["call_report_id"] as? String, "crid-1")
        XCTAssertEqual(ready?["gateway_state"] as? String, "REGED")
        XCTAssertNotNil(ready?["server_result"] as? [String: Any])
        let timings = payload(named: "session_timings", in: events)
        XCTAssertGreaterThanOrEqual((timings?["app_wait_ms"] as? NSNumber)?.doubleValue ?? -1, 0,
                                    "app_wait_ms is measured on the first connect")
    }

    @available(iOS 13.0, *)
    func testAppWaitIsFirstConnectOnly() {
        let report = makeCaptureOnlyReport()
        connectCycle(report, cycle: 1)
        connectCycle(report, cycle: 2)
        let events = waitForFrames(report)
        let timings = events.filter { $0["name"] as? String == "session_timings" }
            .map { ($0["payload"] as? [String: Any]) ?? [:] }
        XCTAssertEqual(timings.count, 2)
        XCTAssertNotNil(timings.first?["app_wait_ms"] as? NSNumber)
        XCTAssertNil(timings.last?["app_wait_ms"] as? NSNumber, "a reconnect has no app wait")
    }

    /// JS E3 (cell cf9f189c): login_failed per attempt with the JS error shape and
    /// extra.attempt/duration_ms, then the corrected login on the same instance.
    @available(iOS 13.0, *)
    func testBadPasswordThenCorrectedLoginMatchesJsE3() {
        let report = makeCaptureOnlyReport()
        report.socketStarted(url: URL(string: "wss://loopback.invalid/1")!)
        report.opened()
        for attempt in 1...2 {
            report.signaling("{\"id\":\"bad-\(attempt)\",\"method\":\"login\",\"params\":{\"login\":\"probe\",\"passwd\":\"wrong\"}}", outbound: true)
            report.signaling("{\"jsonrpc\":\"2.0\",\"id\":\"bad-\(attempt)\",\"error\":{\"code\":-32001,\"message\":\"Login Incorrect\"}}", outbound: false)
            // TxClient then hands the same server error to the app (and the report).
            report.error(TxError.serverError(reason: .signalingServerError(message: "Login Incorrect", code: "-32001")),
                         rpcId: "bad-\(attempt)")
        }
        report.signaling("{\"id\":\"good\",\"method\":\"login\",\"params\":{\"login\":\"probe\",\"passwd\":\"pw\"}}", outbound: true)
        report.signaling("{\"id\":\"good\",\"result\":{\"sessid\":\"session-1\"}}", outbound: false)
        report.ready()
        let events = waitForFrames(report)
        let failed = events.filter { $0["name"] as? String == "login_failed" }.compactMap { $0["payload"] as? [String: Any] }
        XCTAssertEqual(failed.count, 2, "one login_failed per rejected attempt")
        for (index, payload) in failed.enumerated() {
            let error = payload["error"] as? [String: Any]
            XCTAssertEqual(error?["name"] as? String, "ServerError")
            XCTAssertEqual(error?["message"] as? String, "Login Incorrect")
            XCTAssertEqual(error?["code"] as? String, "46001", "the SDK login-failed code, as JS")
            XCTAssertEqual(error?["server_code"] as? String, "-32001")
            XCTAssertEqual(error?["server_message"] as? String, "Login Incorrect")
            let extra = payload["extra"] as? [String: Any]
            XCTAssertEqual((extra?["attempt"] as? NSNumber)?.intValue, index + 1)
            XCTAssertNotNil(extra?["duration_ms"] as? NSNumber)
        }
        XCTAssertFalse(events.contains { $0["name"] as? String == "error" }, "JS emits no error event for a bad login")
        XCTAssertEqual((extra("login_succeeded", in: events)?["attempt"] as? NSNumber)?.intValue, 3)
        XCTAssertNotNil(payload(named: "client_ready", in: events), "the corrected login reaches ready on the same instance")
    }
    #endif
}
