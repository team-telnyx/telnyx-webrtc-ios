//
//  CallReportV2MediaPermissionTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// FIX4B B3: `media_permission {kind: microphone, granted, after_recovery}` is recorded
/// once per call attempt (invite, answer, recovery reattach) and stamped with that
/// call's call_id, mirroring the JS `mediaPermission` contract and the Android FIX4 port.
final class CallReportV2MediaPermissionTests: XCTestCase {

    // MARK: - Helpers

    private var client: TxClient!
    private var socket: RecordingSocket!
    private var report: CallReportV2!

    override func setUp() {
        super.setUp()
        socket = RecordingSocket()
        report = CallReportV2()
        socket.callReportV2 = report
        client = TxClient()
        client.injectSignalingForTesting(socket: socket, sessionId: "session-1")
        client.delegate = NoopDelegate()
        CallMicrophonePermission.setTestingProbe(nil)
        CallMicrophonePermission.setTestingRequest(nil)
    }

    override func tearDown() {
        CallMicrophonePermission.setTestingProbe(nil)
        CallMicrophonePermission.setTestingRequest(nil)
        for call in client.calls.values {
            call.peer?.dispose()
        }
        client.calls.removeAll()
        client.delegate = nil
        client = nil
        socket = nil
        report = nil
        super.tearDown()
    }

    private func decode(_ frames: [String]) -> [[String: Any]] {
        frames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return rpc["params"] as? [String: Any]
        }
    }

    private func waitForFrames(_ report: CallReportV2, timeout: TimeInterval = 10) -> [[String: Any]] {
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

    private func configureCapture() {
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        report.configure(config, environment: "development")
    }

    private func makeOutboundCall(callId: UUID) -> Call {
        let call = Call(callId: callId, sessionId: "session-1", socket: socket,
                        delegate: client, iceServers: [])
        client.calls[callId] = call
        return call
    }

    private func makeInboundCall(callId: UUID) -> Call {
        let call = Call(callId: callId,
                        remoteSdp: "v=0",
                        sessionId: "session-1",
                        socket: socket,
                        delegate: client,
                        iceServers: [])
        client.calls[callId] = call
        return call
    }

    private func permissionEvents(in events: [[String: Any]]) -> [[String: Any]] {
        events.filter { $0["name"] as? String == "media_permission" }
    }

    private func granted(_ payload: [String: Any]?) -> Bool? {
        (payload?["granted"] as? NSNumber)?.boolValue
    }

    // MARK: - Granted / requested / reattach emission

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    func testOutboundInviteEmitsMediaPermissionForTheCall() throws {
        configureCapture()
        let callId = UUID()
        let call = makeOutboundCall(callId: callId)
        CallMicrophonePermission.setTestingProbe(.granted)

        call.newCall(callerName: "Probe", callerNumber: "+100",
                     destinationNumber: "+199", clientState: nil)
        let events = waitForFrames(report)

        let records = permissionEvents(in: events)
        XCTAssertEqual(records.count, 1, "one media_permission per call attempt")
        XCTAssertEqual((records.first?["ids"] as? [String: Any])?["call_id"] as? String,
                       callId.uuidString.lowercased())
        let payload = records.first?["payload"] as? [String: Any]
        XCTAssertEqual(payload?["kind"] as? String, "microphone")
        XCTAssertEqual(granted(payload), true)
        XCTAssertEqual(((payload?["after_recovery"] as? NSNumber)?.boolValue) ?? nil, false)
        XCTAssertNil(payload?["error"])
    }

    @available(iOS 13.0, *)
    func testUndeterminedOutboundInviteRequestsPermissionAndReportsTheAnswer() throws {
        configureCapture()
        let call = makeOutboundCall(callId: UUID())
        CallMicrophonePermission.setTestingProbe(.undetermined)
        let requestExpectation = expectation(description: "permission requested")
        CallMicrophonePermission.setTestingRequest { completion in
            requestExpectation.fulfill()
            completion(true)
        }

        call.newCall(callerName: "Probe", callerNumber: "+100",
                     destinationNumber: "+199", clientState: nil)
        wait(for: [requestExpectation], timeout: 5)
        let events = waitForFrames(report)

        let records = permissionEvents(in: events)
        XCTAssertEqual(records.count, 1, "the resolved request is reported once")
        XCTAssertEqual(granted(records.first?["payload"] as? [String: Any]), true)
    }

    @available(iOS 13.0, *)
    func testInboundAnswerEmitsMediaPermission() throws {
        configureCapture()
        let callId = UUID()
        let call = makeInboundCall(callId: callId)
        CallMicrophonePermission.setTestingProbe(.granted)

        call.answer { _ in }
        let events = waitForFrames(report)

        let records = permissionEvents(in: events)
        XCTAssertEqual(records.count, 1, "media_permission must be emitted at the answer attempt")
        XCTAssertEqual((records.first?["ids"] as? [String: Any])?["call_id"] as? String,
                       callId.uuidString.lowercased())
        XCTAssertEqual(granted(records.first?["payload"] as? [String: Any]), true)
    }

    @available(iOS 13.0, *)
    func testReattachAttemptMarksAfterRecovery() throws {
        configureCapture()
        let call = makeInboundCall(callId: UUID())
        CallMicrophonePermission.setTestingProbe(.granted)

        call.acceptReAttach(peer: nil)
        let events = waitForFrames(report)

        let records = permissionEvents(in: events)
        XCTAssertEqual(records.count, 1)
        let payload = records.first?["payload"] as? [String: Any]
        XCTAssertEqual(((payload?["after_recovery"] as? NSNumber)?.boolValue) ?? nil, true,
                       "the recovery reattach attempt is marked after_recovery")
        XCTAssertEqual(granted(payload), true)
    }
    #endif
}

/// Socket fixture that records what the SDK could have sent; these call attempts only
/// need the `callReportV2` wiring.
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

/// Minimal delegate for call flows driven by these tests.
private final class NoopDelegate: TxClientDelegate {
    func onSocketConnected() {}
    func onSocketDisconnected() {}
    func onClientError(error: Error) {}
    func onClientReady() {}
    func onPushDisabled(success: Bool, message: String) {}
    func onSessionUpdated(sessionId: String) {}
    func onIncomingCall(call: Call) {}
    func onPushCall(call: Call) {}
    func onCallStateUpdated(callState: CallState, callId: UUID) {}
    func onRemoteCallEnded(callId: UUID, reason: CallTerminationReason?) {}
}
