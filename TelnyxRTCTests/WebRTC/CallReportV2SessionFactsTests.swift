//
//  CallReportV2SessionFactsTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import UIKit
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
        // Two sockets: one that never opened (socket_failed), one that opened (socket_closed).
        report.socketStarted(url: URL(string: "wss://loopback.invalid/failed")!)
        report.socketClosed(code: 1006, local: false, reconnect: true, transportError: true)
        report.socketStarted(url: URL(string: "wss://loopback.invalid/closed")!)
        report.opened()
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
        // JS SignalingHealthMonitor: exactly one NETWORK_OFFLINE per offline edge (the
        // repeated noConnection is no edge), stage socket, non-fatal, after network_changed.
        let offline = errors.filter { errorCode(of: $0) == "48001" }
        XCTAssertEqual(offline.count, 1)
        let offlinePayload = offline.first?["payload"] as? [String: Any]
        XCTAssertEqual(offlinePayload?["stage"] as? String, "socket")
        XCTAssertEqual((offlinePayload?["is_fatal"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((offlinePayload?["error"] as? [String: Any])?["name"] as? String, "NETWORK_OFFLINE")
        let names = events.compactMap { $0["name"] as? String }
        let offlineAt = events.firstIndex { errorCode(of: $0) == "48001" } ?? -1
        XCTAssertEqual(offlineAt > 0 ? names[offlineAt - 1] : nil, "network_changed")

        for name in ["socket_closed", "socket_failed"] {
            let event = events.first { $0["name"] as? String == name }
            XCTAssertNotNil(event, "\(name) must be captured")
            XCTAssertEqual(callId(of: event ?? [:]), "live-call")
        }
        _ = call
    }

    /// A reconnect while a call is live (net-loss recovery): every session lifecycle fact JS stamps
    /// with the active call (socket_connect_started/connected, login_*, gateway_*, client_ready,
    /// session_timings, device changes) carries that call's id; before the call they stay call-less.
    @available(iOS 13.0, *)
    func testReconnectSessionFactsDuringACallCarryTheActiveCallId() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        func connect(_ cycle: Int) {
            report.socketStarted(url: URL(string: "wss://loopback.invalid/\(cycle)")!)
            report.opened()
            report.signaling("{\"id\":\"login-\(cycle)\",\"method\":\"login\",\"params\":{\"login\":\"probe\",\"passwd\":\"pw\"}}",
                             outbound: true)
            report.signaling("{\"id\":\"login-\(cycle)\",\"result\":{\"sessid\":\"session-\(cycle)\"}}", outbound: false)
            report.gatewayCheckStarted(id: "gw-\(cycle)")
            report.gatewayCheckResult(.REGED, id: "gw-\(cycle)", params: ["state": "REGED"])
            report.gateway(.REGED)
            report.ready()
        }
        connect(1)
        let call = report.begin(id: "live-call", outbound: true, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        report.socketClosed(code: 1006, local: false, reconnect: true)
        connect(2)
        report.inputDevice(id: "mic-2", label: "Headset Microphone")
        report.outputDevice(id: "out-2", label: "Headphones")
        let events = waitForFrames(report)

        let lifecycle = ["socket_connect_started", "socket_connected", "login_started", "login_succeeded",
                         "gateway_check_started", "gateway_check_succeeded", "gateway_state", "client_ready",
                         "session_timings",
        ]
        for name in lifecycle {
            let stamps = events.filter { $0["name"] as? String == name }.map { callId(of: $0) }
            XCTAssertEqual(stamps, [nil, "live-call"],
                           "\(name): call-less before the call, stamped with the live call on the reconnect")
        }
        // Only the devices this test selects: the simulator's own route facts may also land.
        for (name, id) in [("input_device_changed", "mic-2"), ("output_device_changed", "out-2")] {
            let stamps = events.filter {
                $0["name"] as? String == name
                    && (($0["payload"] as? [String: Any])?["device"] as? [String: Any])?["id"] as? String == id
            }.map { callId(of: $0) }
            XCTAssertFalse(stamps.isEmpty, "\(name) must be captured")
            XCTAssertTrue(stamps.allSatisfy { $0 == "live-call" }, "\(name) during the call carries its id")
        }
        _ = call
    }

    /// JS `_sendInitialDevices` (call.ts) / Android 68a62415: each call announces the microphone
    /// and output it starts with, `initial = true`, stamped with that call. PROD 08474300 had
    /// one owner-wide initial on the call-less configure-time route, so 2 of 3
    /// output_device_changed were call-less (stamp PARTIAL). Route changes between calls stay
    /// call-less without `initial`; in-call changes are stamped without `initial`.
    @available(iOS 13.0, *)
    func testEachCallAnnouncesItsInitialDevicesStampedWithItsId() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        report.inputDevice(id: "mic-1", label: "iPhone Microphone")
        report.outputDevice(id: "spk-1", label: "Speaker")
        let call = report.begin(id: "live-call", outbound: true, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        report.outputDevice(id: "rcv-1", label: "Receiver")
        let events = waitForFrames(report)

        func device(_ event: [String: Any]) -> String? {
            ((event["payload"] as? [String: Any])?["device"] as? [String: Any])?["id"] as? String
        }
        func initial(_ event: [String: Any]) -> Bool? {
            ((event["payload"] as? [String: Any])?["initial"] as? NSNumber)?.boolValue
        }
        for (name, preCallId) in [("input_device_changed", "mic-1"), ("output_device_changed", "spk-1")] {
            let changes = events.filter { $0["name"] as? String == name }
            let initials = changes.filter { initial($0) == true }
            XCTAssertEqual(initials.map { callId(of: $0) }, ["live-call"],
                           "\(name): exactly one initial, and it belongs to the call")
            let preCall = changes.filter { device($0) == preCallId && callId(of: $0) == nil }
            XCTAssertFalse(preCall.isEmpty, "\(name): the configure-time route is a call-less session fact")
            XCTAssertTrue(preCall.allSatisfy { initial($0) == nil }, "\(name): a session-level change has no initial")
        }
        let inCall = events.filter { $0["name"] as? String == "output_device_changed" && device($0) == "rcv-1" }
        XCTAssertEqual(inCall.map { callId(of: $0) }, ["live-call"])
        XCTAssertNil(inCall.first.flatMap { initial($0) }, "a mid-call route change is not the call's initial")
        let outputs = events.filter { $0["name"] as? String == "output_device_changed" }
        XCTAssertGreaterThanOrEqual(Double(outputs.filter { callId(of: $0) == "live-call" }.count) / Double(max(outputs.count, 1)),
                                    0.5, "most output changes of a call's report carry its id (scorer stamp)")
        _ = call
    }

    /// The coded socket-stage errors (JS 45002/45003 `telnyx.error`) ride the live call with
    /// stage socket; only the reconnection give-up is fatal.
    @available(iOS 13.0, *)
    func testSocketStageErrorsAreCodedAndStampedWithTheLiveCall() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        let call = report.begin(id: "live-call", outbound: true, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        report.socketError(.websocketError)
        report.socketError(.reconnectionExhausted)
        let events = waitForFrames(report)
        let errors = events.filter { $0["name"] as? String == "error" }
        XCTAssertEqual(errors.map { errorCode(of: $0) }, ["45002", "45003"])
        for event in errors {
            let payload = event["payload"] as? [String: Any]
            XCTAssertEqual(payload?["stage"] as? String, "socket")
            XCTAssertEqual(callId(of: event), "live-call")
        }
        let fatal = errors.map { (($0["payload"] as? [String: Any])?["is_fatal"] as? NSNumber)?.boolValue }
        XCTAssertEqual(fatal, [false, true])
        XCTAssertEqual(((errors.first?["payload"] as? [String: Any])?["error"] as? [String: Any])?["name"] as? String,
                       "WEBSOCKET_ERROR")
        _ = call
    }

    private func errorCode(of event: [String: Any]) -> String? {
        guard event["name"] as? String == "error" else { return nil }
        return ((event["payload"] as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
    }

    @available(iOS 13.0, *)
    func testSessionFactsStayCallLessWithoutActiveCalls() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        report.network(.wifi)
        report.network(.noConnection)
        report.error(TxError.socketConnectionFailed(reason: .socketNotConnected), isFatal: true)
        report.socketClosed(code: nil, local: true, reconnect: false, transportError: false)
        let events = waitForFrames(report)
        let stampable = events.filter { ["network_changed", "socket_closed", "socket_failed", "error"].contains($0["name"] as? String) }
        XCTAssertTrue(stampable.allSatisfy { callId(of: $0) == nil },
                      "with no active call the shared facts stay call-less")
    }

    /// The first app-state edge names the state it left (JS seeds it from page visibility):
    /// a background notification means the app was in the foreground.
    @available(iOS 13.0, *)
    func testFirstAppStateEdgeNamesItsPreviousState() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        let transitions = waitForFrames(report)
            .filter { $0["name"] as? String == "app_state_changed" }
            .compactMap { $0["payload"] as? [String: Any] }
            .map { "\($0["previous_state"] ?? "nil")->\($0["state"] ?? "nil")" }
        XCTAssertEqual(transitions, ["foreground->background", "background->foreground"])
    }

    // MARK: - One end per socket (JS session.ts socketEnded)

    private func close(reason: String? = nil, wasClean: Bool?) -> NativeV2SocketClose {
        NativeV2SocketClose(reason: reason, wasClean: wasClean, bufferedAmount: 0, framesSent: 3,
                            framesReceived: 4, sinceLastSentMs: 10, sinceLastReceivedMs: 20,
                            attemptElapsedMs: 500)
    }

    private func socketEnds(_ events: [[String: Any]]) -> [(name: String, payload: [String: Any])] {
        events.compactMap { event in
            guard let name = event["name"] as? String, ["socket_closed", "socket_failed"].contains(name) else { return nil }
            return (name, event["payload"] as? [String: Any] ?? [:])
        }
    }

    /// PROD c03 net-loss (OVN-SEQ-1 00:31Z): an open socket errored ("Network is down") and
    /// Starscream then reported its own `.cancelled`; iOS recorded socket_failed AND a client
    /// socket_closed. JS records one socket_closed: no close frame, so 1006 / network / unclean.
    @available(iOS 13.0, *)
    func testOpenSocketTransportErrorClosesOnceAsNetwork() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        report.socketStarted(url: URL(string: "wss://loopback.invalid/open")!)
        report.opened()
        report.socketClosed(code: nil, local: false, reconnect: true, transportError: true,
                            close: close(wasClean: false))
        report.socketClosed(code: nil, local: true, reconnect: true, close: close(wasClean: nil))
        let ends = socketEnds(waitForFrames(report))
        XCTAssertEqual(ends.map { $0.name }, ["socket_closed"], "one end per socket, and it opened")
        let payload = ends.first?.payload ?? [:]
        XCTAssertEqual((payload["close_code"] as? NSNumber)?.intValue, 1006)
        XCTAssertEqual(payload["closed_by"] as? String, "network")
        XCTAssertEqual(((payload["extra"] as? [String: Any])?["was_clean"] as? NSNumber)?.boolValue, false)
        XCTAssertNil(payload["reason"])
    }

    /// JS d6c00243: a server close frame (4014 gateway_down) is the socket's end; the
    /// teardown Starscream reports after it adds nothing.
    @available(iOS 13.0, *)
    func testServerCloseIsTheOnlyEndOfItsSocket() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        report.socketStarted(url: URL(string: "wss://loopback.invalid/server-close")!)
        report.opened()
        report.socketClosed(code: 4014, local: false, reconnect: true,
                            close: close(reason: "gateway_down", wasClean: true))
        report.socketClosed(code: nil, local: true, reconnect: true, close: close(wasClean: nil))
        let ends = socketEnds(waitForFrames(report))
        XCTAssertEqual(ends.map { $0.name }, ["socket_closed"])
        let payload = ends.first?.payload ?? [:]
        XCTAssertEqual((payload["close_code"] as? NSNumber)?.intValue, 4014)
        XCTAssertEqual(payload["reason"] as? String, "gateway_down")
        XCTAssertEqual(payload["closed_by"] as? String, "server")
        XCTAssertEqual(((payload["extra"] as? [String: Any])?["was_clean"] as? NSNumber)?.boolValue, true)
    }

    /// A socket that never opened fails once, whichever Starscream event ends it; the next
    /// socket gets its own end.
    @available(iOS 13.0, *)
    func testNeverOpenedSocketFailsOnceAndTheNextSocketEndsAgain() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        report.socketStarted(url: URL(string: "wss://loopback.invalid/1")!)
        report.socketClosed(code: nil, local: false, reconnect: true, transportError: true,
                            close: close(wasClean: false))
        report.socketClosed(code: nil, local: true, reconnect: true, close: close(wasClean: nil))
        report.socketStarted(url: URL(string: "wss://loopback.invalid/2")!)
        report.socketClosed(code: nil, local: true, reconnect: false, close: close(wasClean: nil))
        let ends = socketEnds(waitForFrames(report))
        XCTAssertEqual(ends.map { $0.name }, ["socket_failed", "socket_failed"],
                       "a client teardown before open is a failed attempt too (JS openedAt)")
        XCTAssertEqual((ends.first?.payload["attempt"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((ends.last?.payload["attempt"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(((ends.first?.payload["error"] as? [String: Any])?["code"] as? String), "45001")
    }
    #endif
}
