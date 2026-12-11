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

    /// Prompt race: the user hangs up while the system mic prompt is still up and then
    /// denies. The ended attempt records nothing more: no media_permission, no 42001 error,
    /// no second end, nothing after call_ended.
    @available(iOS 13.0, *)
    func testPromptAnsweredAfterHangupRecordsNothingPostTerminal() throws {
        configureCapture()
        let callId = UUID()
        let call = makeOutboundCall(callId: callId)
        CallMicrophonePermission.setTestingProbe(.undetermined)
        var pending: ((Bool) -> Void)?
        let requestExpectation = expectation(description: "permission requested")
        CallMicrophonePermission.setTestingRequest { completion in
            pending = completion
            requestExpectation.fulfill()
        }

        call.newCall(callerName: "Probe", callerNumber: "+100",
                     destinationNumber: "+199", clientState: nil)
        wait(for: [requestExpectation], timeout: 5)
        call.hangup()
        pending?(false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let events = waitForFrames(report)

        XCTAssertTrue(permissionEvents(in: events).isEmpty, "a late answer is not part of the ended attempt")
        XCTAssertTrue(events.filter { $0["name"] as? String == "error" }.isEmpty, "no 42001 after the hangup")
        let names = events.compactMap { $0["name"] as? String }
        XCTAssertEqual(names.filter { $0 == "call_ended" }.count, 1, "the call ends once")
        if let end = events.firstIndex(where: { $0["name"] as? String == "call_ended" }) {
            // Session facts (devices, logs) may follow; nothing stamped with this call may.
            let after = events[(end + 1)...].filter {
                ($0["ids"] as? [String: Any])?["call_id"] as? String == callId.uuidString.lowercased()
            }.compactMap { $0["name"] as? String }.filter { !["call_timings", "call_summary"].contains($0) }
            XCTAssertTrue(after.isEmpty, "nothing call-scoped after call_ended: \(after)")
        }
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

    /// TxClient builds the ATTACH call (whose init already begins the reattach segment with
    /// the attach's options) and then calls acceptReAttach: one reattach = one call_started.
    @available(iOS 13.0, *)
    func testAttachConstructedCallEmitsOneReattachCallStarted() throws {
        configureCapture()
        let callId = UUID()
        let call = Call(callId: callId, remoteSdp: "v=0", sessionId: "session-1", socket: socket,
                        delegate: client, iceServers: [], isAttach: true,
                        telemetryCallOptions: ["callerName": "Probe", "customHeaders": ["X-Probe": "1"]])
        client.calls[callId] = call
        CallMicrophonePermission.setTestingProbe(.granted)

        call.acceptReAttach(peer: nil)
        let events = waitForFrames(report)

        let started = events.filter { $0["name"] as? String == "call_started" }
        XCTAssertEqual(started.count, 1, "the ATTACH init and acceptReAttach share one reattach segment")
        let options = (started.first?["payload"] as? [String: Any])?["options"] as? [String: Any]
        XCTAssertEqual((options?["is_reattach"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual(permissionEvents(in: events).count, 1, "the reattach attempt still records media_permission")
    }

    // MARK: - E5: denial is recorded and the call ends failed

    @available(iOS 13.0, *)
    func testDeniedPermissionRecordsDenialErrorAndEndsCallAsFailed() throws {
        configureCapture()
        let delegate = RecordingDelegate()
        client.delegate = delegate
        let callId = UUID()
        let call = makeOutboundCall(callId: callId)
        CallMicrophonePermission.setTestingProbe(.denied)

        call.newCall(callerName: "Probe", callerNumber: "+100",
                     destinationNumber: "+199", clientState: nil)
        // The terminal chain hops sample queue → final stats read → owner queue, and the
        // call's DONE is delivered only after it observed call_ended. Draining before that
        // hop landed returned a capture without the call_ended (as in RemoteByeTests).
        let deadline = Date().addingTimeInterval(10)
        while delegate.doneEvents.isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let events = waitForFrames(report)

        let records = permissionEvents(in: events)
        XCTAssertEqual(records.count, 1, "the denial is recorded as media_permission")
        let payload = records.first?["payload"] as? [String: Any]
        XCTAssertEqual(granted(payload), false)
        let denialError = payload?["error"] as? [String: Any]
        XCTAssertEqual(denialError?["name"] as? String, "MEDIA_MICROPHONE_PERMISSION_DENIED")
        XCTAssertEqual(denialError?["code"] as? String, "42001")

        let errors = events.filter { $0["name"] as? String == "error" }
        XCTAssertEqual(errors.count, 1, "exactly one coded error on the call's report")
        let errorInfo = (errors.first?["payload"] as? [String: Any])?["error"] as? [String: Any]
        XCTAssertEqual(errorInfo?["code"] as? String, "42001")
        XCTAssertEqual(((errors.first?["payload"] as? [String: Any])?["is_fatal"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((errors.first?["ids"] as? [String: Any])?["call_id"] as? String,
                       callId.uuidString.lowercased())

        let ended = events.first { $0["name"] as? String == "call_ended" }?["payload"] as? [String: Any]
        XCTAssertEqual(ended?["end_reason"] as? String, "failed")
        XCTAssertEqual(ended?["cause"] as? String, "MEDIA_MICROPHONE_PERMISSION_DENIED")
        XCTAssertEqual((ended?["cause_code"] as? NSNumber)?.doubleValue ?? 0, 42001.0, accuracy: 0.01)
        XCTAssertEqual((ended?["answered"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((ended?["last_state"] as? String) ?? "", "new")

        XCTAssertEqual(delegate.doneEvents.count, 1, "the call reaches DONE exactly once")
        XCTAssertTrue(delegate.clientErrors.isEmpty,
                      "the denial error is not pushed to the app-facing error callback")
        XCTAssertTrue(socket.sentMessages.isEmpty,
                      "no BYE is sent: the SDK never negotiated media")
    }
    #endif
}

private final class RecordingDelegate: NoopDelegate {
    private(set) var clientErrors: [Error] = []
    private(set) var doneEvents: [(callId: UUID, reason: CallTerminationReason?)] = []

    override func onClientError(error: Error) { clientErrors.append(error) }
    override func onCallStateUpdated(callState: CallState, callId: UUID) {
        if case let .DONE(reason) = callState { doneEvents.append((callId, reason)) }
    }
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
private class NoopDelegate: TxClientDelegate {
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
