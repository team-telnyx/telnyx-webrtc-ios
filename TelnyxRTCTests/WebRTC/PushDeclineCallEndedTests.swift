//
//  PushDeclineCallEndedTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import CallKit
@testable import TelnyxRTC

/// FIX4B DECLINE: a user decline of an incoming (CallKit) call must submit
/// `call_ended rejected` before the disconnect parks the telemetry sender, so the
/// terminal record leaves the device instead of waiting for a reconnect that never
/// comes (W32-INBOX). The disconnect retires every live call first and defers the
/// park behind a bounded flush window held by a UIKit background task.
final class PushDeclineCallEndedTests: XCTestCase {

    private var client: TxClient!
    private var socket: RecordingSocket!
    private var report: CallReportV2!
    private var delegate: RecordingDelegate!

    override func setUp() {
        super.setUp()
        socket = RecordingSocket()
        report = CallReportV2()
        socket.callReportV2 = report
        client = TxClient()
        client.injectSignalingForTesting(socket: socket, sessionId: "session-1")
        client.makeSocket = { RecordingSocket() }
        delegate = RecordingDelegate()
        client.delegate = delegate
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        report.configure(config, environment: "development")
    }

    override func tearDown() {
        for call in client.calls.values {
            call.peer?.dispose()
        }
        client.calls.removeAll()
        client.delegate = nil
        client = nil
        socket = nil
        report = nil
        delegate = nil
        super.tearDown()
    }

    private func decode(_ frames: [String]) -> [[String: Any]] {
        frames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return rpc["params"] as? [String: Any]
        }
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
        let decoded = events
        lock.unlock()
        return decoded
    }

    @discardableResult
    private func startPushFlow(callId: UUID) throws {
        try client.processVoIPNotification(
            txConfig: TxConfig(sipUser: "test_user", password: "test-password"),
            serverConfiguration: TxServerConfiguration(),
            pushMetaData: [
                "voice_sdk_id": "test-sdk-id",
                "call_id": callId.uuidString
            ]
        )
    }

    // MARK: - The ringing decline

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    func testCallKitDeclineOfRingingCallDeliversCallEndedRejected() throws {
        let callId = UUID()
        try startPushFlow(callId: callId)
        let call = Call(callId: callId,
                        remoteSdp: "v=0",
                        sessionId: "session-1",
                        socket: socket,
                        delegate: client,
                        iceServers: [])
        client.calls[callId] = call
        call.updateCallState(callState: .RINGING)

        let endAction = CXEndCallAction(call: callId)
        client.endCallFromCallkit(endAction: endAction, callId: callId)

        // The decline_push login is sent now; the disconnect follows ~1s later and the
        // park is deferred behind the flush window.
        let disconnected = expectation(description: "decline disconnect completed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { disconnected.fulfill() }
        wait(for: [disconnected], timeout: 10)
        XCTAssertTrue(client.calls.isEmpty)

        let events = waitForFrames(report)
        let endedEvent = events.first { $0["name"] as? String == "call_ended" }
        let ended = endedEvent?["payload"] as? [String: Any]
        XCTAssertEqual(ended?["end_reason"] as? String, "rejected")
        XCTAssertEqual(ended?["cause"] as? String, "USER_BUSY")
        XCTAssertEqual((ended?["cause_code"] as? NSNumber)?.doubleValue ?? 0, 17.0, accuracy: 0.01)
        XCTAssertEqual((ended?["answered"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((ended?["last_state"] as? String) ?? "", "ringing")
        // JS: the user's decline is the app's own hangup.
        XCTAssertEqual(((ended?["extra"] as? [String: Any])?["hangup_initiator"] as? String) ?? "", "app:call.hangup")
        XCTAssertEqual((endedEvent?["ids"] as? [String: Any])?["call_id"] as? String ?? "",
                       callId.uuidString.lowercased())
        // The terminal BYE went out while the socket was still up, before the disconnect
        // closed it.
        XCTAssertTrue(socket.sentMessages.contains { $0.contains("telnyx_rtc.bye") })
    }
    #endif
}

/// Socket fixture that records what the SDK could have sent.
private final class RecordingSocket: Socket {
    private(set) var sentMessages: [String] = []

    override init() {
        super.init()
        isConnected = true
    }

    override func sendMessage(message: String?) {
        guard isConnected, let message = message else { return }
        sentMessages.append(message)
    }
}

private final class RecordingDelegate: TxClientDelegate {
    private(set) var clientErrors: [Error] = []
    private(set) var doneEvents: [(callId: UUID, reason: CallTerminationReason?)] = []

    func onClientError(error: Error) { clientErrors.append(error) }
    func onCallStateUpdated(callState: CallState, callId: UUID) {
        if case .DONE(let reason) = callState { doneEvents.append((callId, reason)) }
    }
    func onSocketConnected() {}
    func onSocketDisconnected() {}
    func onClientReady() {}
    func onPushDisabled(success: Bool, message: String) {}
    func onSessionUpdated(sessionId: String) {}
    func onIncomingCall(call: Call) {}
    func onPushCall(call: Call) {}
    func onRemoteCallEnded(callId: UUID, reason: CallTerminationReason?) {}
}

/// A call that ends while offline (the 60 s reconnect give-up, PROD net-loss-75) queues
/// its terminal `call_ended` with no reachable transport. The disconnect flush must not
/// park the sender while that record is undelivered, or nothing ever sends it.
final class DisconnectParkPolicyTests: XCTestCase {
    private func decide(
        pending: Int,
        sends: Bool = true,
        saw: Bool = false,
        now: TimeInterval = 10,
        deadline: TimeInterval = 310
    ) -> V2DisconnectParkPolicy.Decision {
        V2DisconnectParkPolicy.decide(pendingCount: pending, sendsToServer: sends, sawUndelivered: saw,
                                      now: now, deadline: deadline)
    }

    func testNothingPendingParksAfterTheFlushWindow() {
        XCTAssertEqual(decide(pending: 0), .park)
    }

    func testUndeliveredTerminalRecordKeepsTheSenderRetrying() {
        XCTAssertEqual(decide(pending: 1), .wait)
    }

    func testRecordThatJustLeftGetsOneMoreTransmitWindow() {
        XCTAssertEqual(decide(pending: 0, saw: true), .linger)
    }

    func testBoundParksWithRecordsKeptForTheNextConnect() {
        XCTAssertEqual(decide(pending: 3, now: 310), .park)
    }

    func testCaptureOnlyOrServerDisabledParksImmediately() {
        XCTAssertEqual(decide(pending: 3, sends: false), .park)
    }
}

/// Owner wiring: with records still pending on an unreachable telemetry transport, the
/// disconnect flush keeps the sender unparked instead of parking after the grace window.
final class DisconnectFlushUndeliveredTests: XCTestCase {
    func testDisconnectFlushDoesNotParkWhileRecordsArePending() throws {
        let report = CallReportV2()
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = false
        // Nothing listens here: the sender keeps the records pending, no network is used.
        config.callReportsV2Endpoint = "ws://127.0.0.1:9"
        report.configure(config, environment: "development")
        guard report.ingressStateForTesting() != nil else {
            throw XCTSkip("No live V2 owner in this build")
        }
        report.socketError(.websocketError)
        let decided = expectation(description: "first park decision")
        var decisions: [V2DisconnectParkPolicy.Decision] = []
        report.observeDisconnectParkForTesting { decision in
            decisions.append(decision)
            if decisions.count == 1 { decided.fulfill() }
        }
        report.suspendAfterTerminalFlush()
        wait(for: [decided], timeout: 10)
        XCTAssertEqual(decisions.first, .wait)
    }
}
