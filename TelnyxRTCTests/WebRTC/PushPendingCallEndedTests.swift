//
//  PushPendingCallEndedTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import CallKit
import TelnyxWebRTC
@testable import TelnyxRTC

/// A push-pending call (VoIP push, app killed, CallKit ringing) that ends before the user
/// answers or declines must produce exactly one `call_ended` V2 record with
/// `answered=false`, and a `call_state` transition to DONE, for every terminal path the
/// SDK can observe: the remote `telnyx_rtc.bye` (caller cancelled), a BYE whose callID the
/// client never mapped, and the post-attach INVITE watchdog.
final class PushPendingCallEndedTests: XCTestCase {

    private var client: TxClient!
    private var socket: PushPendingSocket!
    private var report: CallReportV2!
    private var delegate: PushPendingDelegate!

    override func setUp() {
        super.setUp()
        socket = PushPendingSocket()
        report = CallReportV2()
        socket.callReportV2 = report
        client = TxClient()
        client.injectSignalingForTesting(socket: socket, sessionId: "session-1")
        delegate = PushPendingDelegate()
        client.delegate = delegate
    }

    override func tearDown() {
        for call in client.calls.values {
            call.peer?.dispose()
        }
        client.calls.removeAll()
        client.delegate = nil
        client = nil
        delegate = nil
        socket = nil
        report = nil
        super.tearDown()
    }

    // MARK: - Remote cancel (telnyx_rtc.bye) on a push-pending call

    func testRemoteCancelByeEndsPendingPushCallWithSingleTerminalFlush() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.onMessageReceived(message: bye(callId: callId,
                                              cause: "ORIGINATOR_CANCEL",
                                              causeCode: 487,
                                              sipCode: 487,
                                              sipReason: "Request Terminated"))
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1,
                       "the push-pending call must reach the terminal flush exactly once")
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.doneEvents.first?.callId, callId)
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertEqual(delegate.remoteEndedEvents.first?.callId, callId)
        XCTAssertEqual(delegate.remoteEndedEvents.first?.reason?.cause, "ORIGINATOR_CANCEL")
        XCTAssertTrue(client.calls.isEmpty)
    }

    func testDuplicateByeDoesNotProduceSecondTerminalFlush() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.onMessageReceived(message: bye(callId: callId, cause: "ORIGINATOR_CANCEL", causeCode: 487))
        waitForTerminalFlush()
        client.onMessageReceived(message: bye(callId: callId, cause: "ORIGINATOR_CANCEL", causeCode: 487))
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1,
                       "a duplicate BYE must not produce a second terminal flush")
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertTrue(client.calls.isEmpty)
    }

    // MARK: - BYE whose callID the client never mapped

    func testUnmappedByeCallIDStillEndsPendingPushCall() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        // The backend cancels with a callID the client never mapped (no INVITE was
        // replayed yet, so the placeholder keeps the push call_id).
        client.onMessageReceived(message: bye(callId: UUID(),
                                              cause: "ORIGINATOR_CANCEL",
                                              causeCode: 487,
                                              sipCode: 487,
                                              sipReason: "Request Terminated"))
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1)
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.doneEvents.first?.callId, callId,
                       "the pending push call must end, not the unmapped callID")
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertTrue(client.calls.isEmpty)
    }

    func testUnmappedByeDoesNotEndAnsweredPushCall() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)
        pendingCall.updateCallState(callState: .ACTIVE)

        client.onMessageReceived(message: bye(callId: UUID(), cause: "NORMAL_CLEARING", causeCode: 16))
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 0,
                       "an active call must not be terminalized by an unmapped BYE")
        XCTAssertTrue(delegate.doneEvents.isEmpty)
        XCTAssertTrue(delegate.remoteEndedEvents.isEmpty)
        XCTAssertNotNil(client.calls[callId])
    }

    // MARK: - Post-attach INVITE watchdog

    func testInviteWatchdogEndsPendingCallWithSingleTerminalFlush() throws {
        client.inviteTimeoutInterval = 0.01
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.onMessageReceived(message: """
        {"jsonrpc":"2.0","result":{"params":{"state":"REGED"}}}
        """)
        wait(for: [delegate.doneExpectation], timeout: 5.0)
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1,
                       "the watchdog must finish the V2 report exactly once")
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.doneEvents.first?.callId, callId)
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertEqual(delegate.remoteEndedEvents.first?.reason?.causeCode, 487)
        XCTAssertTrue(client.calls.isEmpty)
    }

    // MARK: - Attach rejected by the server

    func testAttachErrorEndsPendingCallWithSingleTerminalFlush() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.onMessageReceived(message: """
        {"jsonrpc":"2.0","result":{"params":{"state":"REGED"}}}
        """)
        let attachId = try XCTUnwrap(client.pendingAttachCallIdForTesting)
        client.onMessageReceived(message: """
        {"jsonrpc":"2.0","id":"\(attachId)","error":{"code":-1,"message":"Call failed"}}
        """)
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1,
                       "a rejected attach must finish the push-pending call's V2 report once")
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.doneEvents.first?.callId, callId)
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertTrue(client.calls.isEmpty)
    }

    // MARK: - Missed push (host-reported end)

    func testMissedPushEndsPendingCallWithSingleTerminalFlush() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.reportPushCallEnded(callId: callId, reason: .unanswered)
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1,
                       "the missed push must reach the terminal flush exactly once")
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.doneEvents.first?.callId, callId)
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertEqual(delegate.remoteEndedEvents.first?.reason?.cause, "ORIGINATOR_CANCEL")
        XCTAssertTrue(client.calls.isEmpty)
    }

    func testMissedPushSecondCallIsNoOp() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.reportPushCallEnded(callId: callId, reason: .unanswered)
        waitForTerminalFlush()
        client.reportPushCallEnded(callId: callId, reason: .unanswered)
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1,
                       "a repeated missed-push report must not produce a second terminal flush")
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertTrue(client.calls.isEmpty)
    }

    func testMissedPushUnknownCallIdIsNoOp() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.reportPushCallEnded(callId: UUID(), reason: .unanswered)
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 0,
                       "an unknown call ID must not terminalize anything")
        XCTAssertTrue(delegate.doneEvents.isEmpty)
        XCTAssertTrue(delegate.remoteEndedEvents.isEmpty)
        XCTAssertNotNil(client.calls[callId])
    }

    func testMissedPushAfterByeIsNoOp() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.onMessageReceived(message: bye(callId: callId, cause: "ORIGINATOR_CANCEL", causeCode: 487))
        waitForTerminalFlush()
        client.reportPushCallEnded(callId: callId, reason: .unanswered)
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1,
                       "the BYE must have consumed the only terminal flush")
        XCTAssertEqual(delegate.doneEvents.count, 1)
        XCTAssertEqual(delegate.remoteEndedEvents.count, 1)
        XCTAssertTrue(client.calls.isEmpty)
    }

    func testAnsweredElsewherePushEndsPendingCallAsCancelled() throws {
        let callId = try startPushFlow()
        let pendingCall = attachPendingCall(callId: callId)

        client.reportPushCallEnded(callId: callId, reason: .answeredElsewhere)
        waitForTerminalFlush()

        XCTAssertEqual(pendingCall.v2CallForTesting?.finishRequestCount, 1)
        XCTAssertEqual(delegate.remoteEndedEvents.first?.reason?.cause, "CALL_ANSWERED_ELSEWHERE")
        XCTAssertEqual(delegate.remoteEndedEvents.first?.reason?.causeCode, 487)
        XCTAssertTrue(client.calls.isEmpty)
    }

    // MARK: - Termination classification (runs wherever the V2 capture compiles)

    #if canImport(TelnyxSharedModule)
    /// The JS `mapEndReason` remote rules apply: a plain ORIGINATOR_CANCEL BYE
    /// (answered elsewhere) before the answer is the remote side hanging up, and
    /// a local end is rejected before the answer and a local hangup after it.
    @available(iOS 13.0, *)
    func testMissedCallClassification() {
        let cancel = CallTerminationReason(cause: "ORIGINATOR_CANCEL",
                                           causeCode: 487,
                                           sipCode: 487,
                                           sipReason: "Request Terminated")
        XCTAssertEqual(NativeV2Termination.classify(reason: cancel,
                                                    local: false,
                                                    outbound: false,
                                                    answered: false), .remoteHangup)
        XCTAssertEqual(NativeV2Termination.classify(reason: nil,
                                                    local: true,
                                                    outbound: false,
                                                    answered: false), .rejected)
        XCTAssertEqual(NativeV2Termination.classify(reason: nil,
                                                    local: true,
                                                    outbound: false,
                                                    answered: true), .localHangup)
    }

    /// The classification reaches the wire: a 486 BYE on a push-pending call
    /// reports `end_reason: busy` in the captured terminal record. The assertions
    /// run on the test thread after the wait, so a slow runner can never attribute
    /// this test's failures to a later test.
    @available(iOS 13.0, *)
    func testBusyByeReportsBusyOnTheWire() throws {
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        report.configure(config, environment: "development")
        let callId = try startPushFlow()
        _ = attachPendingCall(callId: callId)

        client.onMessageReceived(message: bye(callId: callId, cause: "USER_BUSY", causeCode: 17, sipCode: 486))
        waitForTerminalFlush()

        let lock = NSLock()
        var events: [[String: Any]] = []
        let framesExpectation = expectation(description: "captured call_ended")
        report.capturedFrames { frames in
            lock.lock()
            events = frames.compactMap { frame -> [String: Any]? in
                guard let data = frame.data(using: .utf8),
                      let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return rpc["params"] as? [String: Any]
            }
            lock.unlock()
            framesExpectation.fulfill()
        }
        wait(for: [framesExpectation], timeout: 5)
        lock.lock()
        let decoded = events
        lock.unlock()
        let ended = decoded.first { $0["name"] as? String == "call_ended" }?["payload"] as? [String: Any]
        XCTAssertEqual(ended?["end_reason"] as? String, "busy")
        XCTAssertEqual((ended?["answered"] as? NSNumber)?.boolValue, false)
    }
    #endif

    // MARK: - Helpers

    @discardableResult
    private func startPushFlow() throws -> UUID {
        let callId = UUID()
        try client.processVoIPNotification(
            txConfig: TxConfig(sipUser: "test_user", password: "test-password"),
            serverConfiguration: TxServerConfiguration(),
            pushMetaData: [
                "voice_sdk_id": "test-sdk-id",
                "call_id": callId.uuidString
            ]
        )
        return callId
    }

    /// `processVoIPNotification` binds its placeholder to the live socket it created; bind
    /// an equivalent pending call to the recording socket so the terminal flush boundary
    /// can be observed. The placeholder is replaced, not duplicated, as the push flow does.
    private func attachPendingCall(callId: UUID) -> Call {
        let call = Call(callId: callId,
                        remoteSdp: "",
                        sessionId: "session-1",
                        socket: socket,
                        delegate: client,
                        iceServers: [],
                        enableCallReports: false)
        client.calls[callId] = call
        return call
    }

    private func bye(callId: UUID,
                     cause: String? = nil,
                     causeCode: Int? = nil,
                     sipCode: Int? = nil,
                     sipReason: String? = nil) -> String {
        var params: [String: Any] = ["callID": callId.uuidString]
        if let cause = cause { params["cause"] = cause }
        if let causeCode = causeCode { params["causeCode"] = causeCode }
        if let sipCode = sipCode { params["sipCode"] = sipCode }
        if let sipReason = sipReason { params["sipReason"] = sipReason }
        let frame: [String: Any] = [
            "jsonrpc": "2.0",
            "id": UUID().uuidString.lowercased(),
            "method": Method.BYE.rawValue,
            "params": params
        ]
        let data = try! JSONSerialization.data(withJSONObject: frame)
        return String(data: data, encoding: .utf8)!
    }

    /// The terminal flush completion is synchronous without the shared capture and
    /// asynchronous with it, so the assertions wait briefly in both lanes.
    private func waitForTerminalFlush() {
        let expectation = expectation(description: "Terminal flush drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { expectation.fulfill() }
        wait(for: [expectation], timeout: 1.0)
    }
}

/// Socket that records the calls the SDK could have sent; the push-pending call ends
/// without any outgoing message, so only `callReportV2` matters here.
private final class PushPendingSocket: Socket {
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

private struct PushPendingEndEvent {
    let callId: UUID
    let reason: CallTerminationReason?
}

private final class PushPendingDelegate: TxClientDelegate {
    private(set) var doneEvents: [(callId: UUID, reason: CallTerminationReason?)] = []
    private(set) var remoteEndedEvents: [PushPendingEndEvent] = []
    let doneExpectation = XCTestExpectation(description: "Call state reached DONE")

    func onCallStateUpdated(callState: CallState, callId: UUID) {
        if case .DONE(let reason) = callState {
            doneEvents.append((callId, reason))
            doneExpectation.fulfill()
        }
    }

    func onRemoteCallEnded(callId: UUID, reason: CallTerminationReason?) {
        remoteEndedEvents.append(PushPendingEndEvent(callId: callId, reason: reason))
    }

    func onSocketConnected() {}
    func onSocketDisconnected() {}
    func onClientError(error: Error) {}
    func onClientReady() {}
    func onPushDisabled(success: Bool, message: String) {}
    func onSessionUpdated(sessionId: String) {}
    func onIncomingCall(call: Call) {}
    func onPushCall(call: Call) {}
}
