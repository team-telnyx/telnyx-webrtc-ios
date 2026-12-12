//
//  CallReportV2RemoteByeTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import TelnyxWebRTC
import XCTest
@testable import TelnyxRTC

/// FIX4B E1: a server BYE before the answer (outbound call rejected while trying) is
/// `remote_hangup` with the server cause passthrough and the `remote:telnyx_rtc.bye`
/// initiator. The call_state path is new→requesting→trying→hangup→destroy with the
/// terminal states captured before `call_ended`, and the rejected call produces no
/// error events and no second BYE for the already-ended call.
final class CallReportV2RemoteByeTests: XCTestCase {

    // MARK: - Helpers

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
        // The simulator's own path updates call reconnectClient(), which marks every
        // registered call RECONNECTING at a random point; these tests drive the call
        // lifecycle explicitly.
        client.networkMonitor.stopMonitoring()
        client.networkMonitor.onNetworkStateChange = nil
        // A path update delivered before the detach is already queued on main
        // (reconnectClient → RECONNECTING): flush it while no call exists, where it is a no-op.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        delegate = RecordingDelegate()
        client.delegate = delegate
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        report.configure(config, environment: "development")
    }

    override func tearDown() {
        CallMicrophonePermission.setTestingProbe(nil)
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
        // The terminal chain hops sample queue → final stats read → owner queue, and the
        // call's DONE is delivered only after it observed call_ended. Draining before
        // that hop landed returned a capture without the call_ended (seen 1 in 3 runs).
        let deadline = Date().addingTimeInterval(10)
        while delegate.doneEvents.isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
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

    private func outboundCall() -> Call {
        let callId = UUID()
        let call = Call(callId: callId, sessionId: "session-1", socket: socket,
                        delegate: client, iceServers: [])
        client.calls[callId] = call
        CallMicrophonePermission.setTestingProbe(.granted)
        call.newCall(callerName: "Probe", callerNumber: "+100",
                     destinationNumber: "+199", clientState: nil)
        // Real ICE gathering is not deterministic on CI: detach the peer and complete the
        // negotiation directly, which sends the invite.
        call.peer?.delegate = nil
        call.onNegotiationEnded(sdp: RTCSessionDescription(type: .offer, sdp: "v=0"))
        return call
    }

    /// The invite goes out asynchronously (offer + ICE gathering); pump the main run loop
    /// until it is on the socket.
    private func waitForInvite(timeout: TimeInterval = 15) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let invite = socket.sentMessages.first(where: { $0.contains("telnyx_rtc.invite") }) { return invite }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return nil
    }

    private func inviteReply() -> String? {
        guard let invite = waitForInvite(),
              let data = invite.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String else { return nil }
        return """
        {"jsonrpc":"2.0","id":"\(id)","result":{"sessid":"session-replied"}}
        """
    }

    private func states(_ events: [[String: Any]]) -> [String] {
        events.filter { $0["name"] as? String == "call_state" }.map { event -> String in
            let payload = event["payload"] as? [String: Any] ?? [:]
            return "\(payload["previous_state"] ?? NSNull())->\(payload["state"] ?? "")"
        }
    }

    // MARK: - The rejected outbound call

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    func testServerByeBeforeAnswerIsRemoteHangupWithNoErrorEvents() throws {
        let call = outboundCall()
        let reply = try XCTUnwrap(inviteReply())
        client.onMessageReceived(message: reply)
        client.onMessageReceived(message: bye(callId: call.callInfo?.callId ?? UUID(),
                                              cause: "UNALLOCATED_NUMBER",
                                              causeCode: 1,
                                              sipCode: 404,
                                              sipReason: "Invalid destination number D11"))
        call.hangup()
        let events = waitForFrames(report)

        let ended = events.first { $0["name"] as? String == "call_ended" }?["payload"] as? [String: Any]
        XCTAssertEqual(ended?["end_reason"] as? String, "remote_hangup")
        XCTAssertEqual((ended?["answered"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual(ended?["cause"] as? String, "UNALLOCATED_NUMBER")
        XCTAssertEqual((ended?["cause_code"] as? NSNumber)?.doubleValue ?? 0, 1.0, accuracy: 0.01)
        XCTAssertEqual((ended?["sip_code"] as? NSNumber)?.doubleValue ?? 0, 404.0, accuracy: 0.01)
        XCTAssertEqual(ended?["sip_reason"] as? String, "Invalid destination number D11")
        XCTAssertEqual(ended?["last_state"] as? String, "trying")
        XCTAssertEqual(((ended?["extra"] as? [String: Any])?["hangup_initiator"] as? String) ?? "",
                       "remote:telnyx_rtc.bye")
        XCTAssertEqual(states(events), ["<null>->new", "new->requesting", "requesting->trying",
                                        "trying->hangup", "hangup->destroy"])
        XCTAssertEqual(events.filter { $0["name"] as? String == "call_ended" }.count, 1,
                       "the call_ended is terminal exactly once")
        XCTAssertTrue(events.filter { $0["name"] as? String == "error" }.isEmpty,
                      "the rejected call emits no error events")
        XCTAssertFalse(socket.sentMessages.contains { $0.contains("telnyx_rtc.bye") },
                       "a hangup after the server BYE sends no second BYE")
        XCTAssertEqual(delegate.clientErrors.isEmpty, true)
        _ = call
    }

    @available(iOS 13.0, *)
    func testInviteReplyDoesNotMoveATerminalizedCallBackToTrying() throws {
        let call = outboundCall()
        let reply = try XCTUnwrap(inviteReply())
        call.endCall(terminationReason: CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                     remoteBye: false)
        client.onMessageReceived(message: reply)
        client.onMessageReceived(message: bye(callId: call.callInfo?.callId ?? UUID(),
                                              cause: "NORMAL_CLEARING", causeCode: 16))
        let events = waitForFrames(report)
        let lateTrying = events.filter { ($0["payload"] as? [String: Any])?["state"] as? String == "trying" }
        XCTAssertTrue(lateTrying.isEmpty,
                      "a reply after the terminal states must not move the call back to trying")
    }

    // MARK: - W39 group A: initiators, state clock, JS call_ended counters

    private func ended(_ events: [[String: Any]]) -> [String: Any]? {
        events.first { $0["name"] as? String == "call_ended" }?["payload"] as? [String: Any]
    }

    @available(iOS 13.0, *)
    func testAppHangupBeforeAnswerIsCancelledByTheApp() throws {
        let call = outboundCall()
        let reply = try XCTUnwrap(inviteReply())
        client.onMessageReceived(message: reply)
        call.hangup()
        let ended = self.ended(waitForFrames(report))
        XCTAssertEqual(ended?["end_reason"] as? String, "cancelled")
        XCTAssertEqual(((ended?["extra"] as? [String: Any])?["hangup_initiator"] as? String) ?? "", "app:call.hangup")
    }

    @available(iOS 13.0, *)
    func testClientDisconnectRetiresTheCallWithTheDisconnectInitiator() throws {
        let call = outboundCall()
        let reply = try XCTUnwrap(inviteReply())
        client.onMessageReceived(message: reply)
        call.hangup(origin: .connectionTeardown, initiator: NativeV2HangupInitiator.clientDisconnect)
        let ended = self.ended(waitForFrames(report))
        XCTAssertEqual(((ended?["extra"] as? [String: Any])?["hangup_initiator"] as? String) ?? "",
                       "app:client.disconnect")
    }

    @available(iOS 13.0, *)
    func testInitiatorPrecedenceFollowsJs() {
        XCTAssertEqual(NativeV2HangupInitiator.resolve(exhausted: true, explicit: "app:call.hangup",
                                                       remoteBye: true, local: true), NativeV2RecoveryGiveUp.initiator)
        XCTAssertEqual(NativeV2HangupInitiator.resolve(exhausted: false, explicit: "sdk:media-error",
                                                       remoteBye: false, local: true), "sdk:media-error")
        XCTAssertEqual(NativeV2HangupInitiator.resolve(exhausted: false, explicit: nil,
                                                       remoteBye: true, local: false), "remote:telnyx_rtc.bye")
        XCTAssertEqual(NativeV2HangupInitiator.resolve(exhausted: false, explicit: nil,
                                                       remoteBye: false, local: true), "app:call.hangup")
        XCTAssertNil(NativeV2HangupInitiator.resolve(exhausted: false, explicit: nil, remoteBye: false, local: false),
                     "a non-local end with no known origin carries no invented initiator")
    }

    @available(iOS 13.0, *)
    func testCallEndedCarriesJsCountersAndTheStateClock() throws {
        let call = outboundCall()
        let reply = try XCTUnwrap(inviteReply())
        client.onMessageReceived(message: reply)
        client.onMessageReceived(message: bye(callId: call.callInfo?.callId ?? UUID(),
                                              cause: "NORMAL_CLEARING", causeCode: 16))
        let events = waitForFrames(report)
        let extra = try XCTUnwrap(ended(events)?["extra"] as? [String: Any])
        for key in ["peer_connections", "ice_restarts", "local_candidates", "remote_candidates", "stats_failures"] {
            XCTAssertNotNil(extra[key] as? NSNumber, "call_ended.extra.\(key) is a JS counter")
        }
        XCTAssertNotNil(extra["final_stats"] as? Bool, "call_ended.extra.final_stats is the JS final read flag")
        XCTAssertEqual((extra["ice_restarts"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((extra["hangup_initiator"] as? String) ?? "", "remote:telnyx_rtc.bye",
                       "the 0.2.11 merge keeps the host extra next to the totals")

        let stateExtras = events.filter { $0["name"] as? String == "call_state" }
            .map { (($0["payload"] as? [String: Any])?["extra"] as? [String: Any]) ?? [:] }
        XCTAssertEqual(stateExtras.count, 5)
        XCTAssertTrue(stateExtras.allSatisfy { $0["since_call_started_ms"] is NSNumber },
                      "every call_state carries since_call_started_ms")
        XCTAssertNil(stateExtras.first?["since_previous_state_ms"], "the first state has no previous state")
        XCTAssertTrue(stateExtras.dropFirst().allSatisfy { $0["since_previous_state_ms"] is NSNumber })
        let started = stateExtras.compactMap { ($0["since_call_started_ms"] as? NSNumber)?.doubleValue }
        XCTAssertEqual(started, started.sorted(), "the state clock is monotonic")
    }

    @available(iOS 13.0, *)
    func testPeerStatesUseW3cNames() {
        XCTAssertEqual(NativeV2PeerStates.signaling(.haveLocalOffer), "have-local-offer")
        XCTAssertEqual(NativeV2PeerStates.gathering(.complete), "complete")
        XCTAssertEqual(NativeV2PeerStates.iceConnection(.completed), "completed")
        XCTAssertNil(NativeV2PeerStates.iceConnection(.count))
        XCTAssertEqual(NativeV2PeerStates.connection(.connecting), "connecting")
        XCTAssertNil(NativeV2PeerStates.read(nil))
    }
    #endif

    // MARK: - Fixtures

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
