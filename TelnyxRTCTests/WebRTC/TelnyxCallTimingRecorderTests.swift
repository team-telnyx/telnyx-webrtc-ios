//
//  TelnyxCallTimingRecorderTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import TelnyxWebRTC
@testable import TelnyxRTC

final class IceRestartDiagnosticsTests: XCTestCase {
    func testComparesCompleteUfragsWithoutSerializingSecrets() throws {
        let attempt = IceRestartDiagnosticAttempt(localSDP: "a=ice-ufrag:abc+old/=\r\n", remoteSDP: "a=ice-ufrag:remote")
        let context = attempt.context(phase: "remoteSDPApplied", localSDP: "a=ice-ufrag:abc+new/=\r\na=ice-pwd:secret", remoteSDP: "a=ice-ufrag:remote")
        XCTAssertEqual(context["localUfragChanged"] as? Bool, true)
        XCTAssertEqual(context["remoteUfragChanged"] as? Bool, false)
        let json = String(data: try JSONSerialization.data(withJSONObject: context), encoding: .utf8)!
        XCTAssertFalse(json.contains("abc+"))
        XCTAssertFalse(json.contains("secret"))
    }

    func testMissingUfragsAreUnknownNotChanges() {
        let attempt = IceRestartDiagnosticAttempt(localSDP: nil, remoteSDP: "a=ice-ufrag:old")
        let context = attempt.context(phase: "remoteSDPApplied", localSDP: "a=ice-ufrag:new", remoteSDP: nil)
        XCTAssertNil(context["localUfragChanged"])
        XCTAssertNil(context["remoteUfragChanged"])
        XCTAssertEqual(context["remoteUfragAvailable"] as? Bool, false)
    }

    func testMultipleMediaUfragsAreComparedIndependentOfOrdering() {
        let attempt = IceRestartDiagnosticAttempt(localSDP: "a=ice-ufrag:audio\na=ice-ufrag:video", remoteSDP: nil)
        let same = attempt.context(phase: "test", localSDP: "a=ice-ufrag:video\na=ice-ufrag:audio", remoteSDP: nil)
        let changed = attempt.context(phase: "test", localSDP: "a=ice-ufrag:audio\na=ice-ufrag:video2", remoteSDP: nil)
        XCTAssertEqual(same["localUfragChanged"] as? Bool, false)
        XCTAssertEqual(changed["localUfragChanged"] as? Bool, true)
    }

    func testAttemptIdentityIsIsolatedAndStableAcrossPhases() {
        let first = IceRestartDiagnosticAttempt(localSDP: nil, remoteSDP: nil)
        let second = IceRestartDiagnosticAttempt(localSDP: nil, remoteSDP: nil)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.context(phase: "beforeRestart", localSDP: nil, remoteSDP: nil)["restartAttemptId"] as? String, first.id)
        XCTAssertEqual(first.context(phase: "remoteSDPApplied", localSDP: nil, remoteSDP: nil)["restartAttemptId"] as? String, first.id)
    }

    func testCountersAreAllowlistedFiniteAndJSONSafe() throws {
        let sample = IceRestartDiagnosticAttempt.safeSample(type: "inbound-rtp", values: ["packetsReceived": NSNumber(value: 12), "jitter": NSNumber(value: Double.nan), "ip": "private" as NSString, "credential": "secret" as NSString])!
        XCTAssertEqual(sample["packetsReceived"] as? Int, 12)
        XCTAssertNil(sample["jitter"])
        XCTAssertNil(sample["ip"])
        XCTAssertNil(sample["credential"])
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: sample))
        XCTAssertNil(IceRestartDiagnosticAttempt.safeSample(type: "local-candidate", values: [:]))
    }
}

/// Row pattern the portal uses to parse `[CallTimings]` lines, anchored to the full row.
private let callTimingsRowPattern = try! NSRegularExpression(
    pattern: #"^\[CallTimings\]\[(outbound|inbound)\]\[(trickle|standard)\]\s{2}(.+?)\s{2,}([\d.]+ms|-)\s{2,}([\d.]+ms)$"#
)

/// Step labels of the rows in a `[CallTimings]` block, in order.
private func stepLabels(_ lines: [String]) -> [String] {
    lines.compactMap { line in
        let range = NSRange(line.startIndex..., in: line)
        guard let match = callTimingsRowPattern.firstMatch(in: line, range: range),
              let stepRange = Range(match.range(at: 3), in: line) else {
            return nil
        }
        return String(line[stepRange])
    }
}

class TelnyxCallTimingRecorderTests: XCTestCase {

    private var currentTime: TimeInterval = 100

    private func makeRecorder(direction: TelnyxCallTimingRecorder.Direction,
                              useTrickleIce: Bool = true) -> TelnyxCallTimingRecorder {
        TelnyxCallTimingRecorder(direction: direction, useTrickleIce: useTrickleIce) { [unowned self] in
            self.currentTime
        }
    }

    private func advance(ms: Double) {
        currentTime += ms / 1000
    }

    func testBlockMatchesCallTimingsLogFormat() {
        let recorder = makeRecorder(direction: .outbound)
        advance(ms: 10)
        recorder.record(.peerCreated)
        advance(ms: 6)
        recorder.record(.localSdpCreated)

        let separator = "[CallTimings][outbound][trickle] " + String(repeating: "-", count: 74)
        XCTAssertEqual(recorder.callTimingsLines(), [
            "[CallTimings][outbound][trickle] Call establishment timing breakdown:",
            "[CallTimings][outbound][trickle]  Step  Delta  From Start",
            separator,
            "[CallTimings][outbound][trickle]  Call Start  -  0.00ms",
            "[CallTimings][outbound][trickle]  Peer object created  10.00ms  10.00ms",
            "[CallTimings][outbound][trickle]  SDP offer generated  6.00ms  16.00ms",
            separator
        ])
    }

    func testEveryOutboundStepRowMatchesPortalPattern() {
        let recorder = makeRecorder(direction: .outbound)
        let milestones: [CallTimingMilestone] = [
            .peerCreated, .mediaDevicesAcquired, .peerSetupComplete, .sdpNegotiationStarted,
            .localSdpCreated, .localSdpSet, .iceGatheringStarted, .inviteSent, .firstIceCandidate,
            .firstSrflxRelayCandidate, .remoteRinging, .earlyMedia, .remoteSdpReceived, .remoteSdpSet,
            .iceGatheringComplete, .iceConnected, .dtlsConnected, .callAnsweredByRemote, .callActive
        ]
        var lines: [String] = []
        recorder.onCallTimingsReady = { lines = $0 }
        milestones.forEach {
            advance(ms: 1)
            recorder.record($0)
        }

        XCTAssertEqual(stepLabels(lines), [
            "Call Start", "Peer object created", "Media devices acquired", "Peer setup complete",
            "SDP negotiation started", "SDP offer generated", "Local description applied",
            "ICE candidate gathering started", "SDP sent to server", "First ICE candidate found",
            "First server-reflexive/relay candidate found", "Remote side ringing",
            "Early media received from server", "Remote SDP received", "Remote description applied",
            "All ICE candidates gathered", "ICE connection established",
            "Secure media channel established (DTLS)", "Call answered by remote side", "Call is active"
        ])
    }

    func testEveryInboundStepRowMatchesPortalPattern() {
        let recorder = makeRecorder(direction: .inbound, useTrickleIce: false)
        let milestones: [CallTimingMilestone] = [
            .inviteReceived, .answerInitiated, .peerCreated, .mediaDevicesAcquired, .peerSetupComplete,
            .sdpNegotiationStarted, .localSdpCreated, .localSdpSet, .iceGatheringStarted,
            .firstIceCandidate, .firstSrflxRelayCandidate, .answerSent, .remoteSdpReceived,
            .remoteSdpSet, .iceGatheringComplete, .iceConnected, .dtlsConnected, .callActive
        ]
        var lines: [String] = []
        recorder.onCallTimingsReady = { lines = $0 }
        milestones.forEach {
            advance(ms: 1)
            recorder.record($0)
        }

        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("[CallTimings][inbound][standard]") })
        XCTAssertEqual(stepLabels(lines), [
            "Call Start", "Invite received", "Answer initiated", "Peer object created",
            "Media devices acquired", "Peer setup complete", "SDP negotiation started",
            "SDP answer generated", "Local description applied", "ICE candidate gathering started",
            "First ICE candidate found", "First server-reflexive/relay candidate found",
            "Answer sent to server", "Remote SDP received", "Remote description applied",
            "All ICE candidates gathered", "ICE connection established",
            "Secure media channel established (DTLS)", "Call is active"
        ])
    }

    func testStepsFromTheOtherDirectionAreLeftOut() {
        let recorder = makeRecorder(direction: .inbound)
        advance(ms: 1)
        recorder.record(.remoteRinging)
        recorder.record(.callAnsweredByRemote)
        recorder.record(.inviteSent)
        recorder.record(.answerSent)

        XCTAssertEqual(stepLabels(recorder.callTimingsLines()), ["Call Start", "Answer sent to server"])
    }

    func testRowsFollowTheTimeEachStepHappened() {
        let recorder = makeRecorder(direction: .outbound)
        advance(ms: 10)
        recorder.record(.dtlsConnected)
        advance(ms: 10)
        recorder.record(.iceConnected)

        let lines = recorder.callTimingsLines()
        XCTAssertEqual(stepLabels(lines), [
            "Call Start", "Secure media channel established (DTLS)", "ICE connection established"
        ])
        XCTAssertTrue(lines.contains("[CallTimings][outbound][trickle]  ICE connection established  10.00ms  20.00ms"))
    }

    func testMilestoneKeepsTheFirstRecordedTime() {
        let recorder = makeRecorder(direction: .outbound)
        advance(ms: 10)
        recorder.record(.peerCreated)
        advance(ms: 40)
        recorder.record(.peerCreated)

        XCTAssertTrue(recorder.callTimingsLines().contains("[CallTimings][outbound][trickle]  Peer object created  10.00ms  10.00ms"))
    }

    func testEmitsOnceWhenCallIsActiveAndDtlsConnectedInEitherOrder() {
        for order in [[CallTimingMilestone.callActive, .dtlsConnected], [.dtlsConnected, .callActive]] {
            let recorder = makeRecorder(direction: .outbound)
            var emitted: [[String]] = []
            recorder.onCallTimingsReady = { emitted.append($0) }

            recorder.record(order[0])
            XCTAssertTrue(emitted.isEmpty, "Must wait for both active and DTLS")
            recorder.record(order[1])
            recorder.record(.iceConnected)

            XCTAssertEqual(emitted.count, 1)
            XCTAssertTrue(stepLabels(emitted.first ?? []).contains("Call is active"))
        }
    }

    func testReadingLinesDoesNotEmit() {
        let recorder = makeRecorder(direction: .outbound)
        var emitted: [[String]] = []
        recorder.onCallTimingsReady = { emitted.append($0) }
        advance(ms: 5)
        recorder.record(.peerCreated)

        XCTAssertEqual(stepLabels(recorder.callTimingsLines()), ["Call Start", "Peer object created"])
        XCTAssertTrue(emitted.isEmpty)
    }
}

// MARK: - Peer milestones

class PeerCallTimingTests: XCTestCase {

    private var peer: Peer?
    private var currentTime: TimeInterval = 100

    override func tearDown() {
        peer?.connection?.close()
        peer = nil
        super.tearDown()
    }

    private func makeRecorder(direction: TelnyxCallTimingRecorder.Direction = .outbound) -> TelnyxCallTimingRecorder {
        TelnyxCallTimingRecorder(direction: direction, useTrickleIce: true) { [unowned self] in
            self.currentTime
        }
    }

    private func advance(ms: Double) {
        currentTime += ms / 1000
    }

    private func makePeer(_ recorder: TelnyxCallTimingRecorder) throws -> (Peer, RTCPeerConnection) {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, timingRecorder: recorder)
        self.peer = peer
        return (peer, try XCTUnwrap(peer.connection))
    }

    func testPeerRecordsSetupMilestonesDuringInit() throws {
        let recorder = TelnyxCallTimingRecorder(direction: .outbound, useTrickleIce: true)
        _ = try makePeer(recorder)

        let labels = stepLabels(recorder.callTimingsLines())
        XCTAssertTrue(labels.contains("Peer object created"))
        XCTAssertTrue(labels.contains("Media devices acquired"))
        XCTAssertTrue(labels.contains("Peer setup complete"))
    }

    func testIceCompletedDoesNotCountAsDtlsConnected() throws {
        let recorder = TelnyxCallTimingRecorder(direction: .outbound, useTrickleIce: true)
        let (peer, connection) = try makePeer(recorder)

        peer.peerConnection(connection, didChange: RTCIceConnectionState.completed)

        let labels = stepLabels(recorder.callTimingsLines())
        XCTAssertTrue(labels.contains("ICE connection established"))
        XCTAssertFalse(labels.contains("Secure media channel established (DTLS)"))
    }

    func testDtlsConnectedComesFromPeerConnectionState() throws {
        let recorder = TelnyxCallTimingRecorder(direction: .outbound, useTrickleIce: true)
        let (peer, connection) = try makePeer(recorder)

        peer.peerConnection(connection, didChange: RTCPeerConnectionState.connected)

        XCTAssertTrue(stepLabels(recorder.callTimingsLines()).contains("Secure media channel established (DTLS)"))
    }

    /// The peer connection reaches connected only once ICE is connected, so the ICE
    /// milestone is recorded here as well when the dedicated ICE-state callback has not
    /// delivered it earlier (first-wins keeps the real ICE time).
    func testPeerConnectedAlsoAnchorsIceConnectedBeforeDtls() throws {
        let recorder = makeRecorder()
        var milestones: [CallTimingMilestone] = []
        recorder.onMilestone = { milestone, _ in milestones.append(milestone) }
        let (peer, connection) = try makePeer(recorder)

        peer.peerConnection(connection, didChange: RTCPeerConnectionState.connected)

        XCTAssertEqual(Array(milestones.suffix(2)), [.iceConnected, .dtlsConnected])
        XCTAssertEqual(milestones.filter { $0 == .iceConnected }.count, 1)
        XCTAssertEqual(stepLabels(recorder.callTimingsLines()).filter { ["ICE connection established", "Secure media channel established (DTLS)"].contains($0) },
                       ["ICE connection established", "Secure media channel established (DTLS)"])
    }

    /// An earlier ICE-state callback keeps its own (earlier) time; the connected-state
    /// fallback never overwrites it and never fires twice.
    func testIceStateCallbackKeepsItsEarlierTimeOverTheConnectedFallback() throws {
        let recorder = makeRecorder()
        var events: [(CallTimingMilestone, Double)] = []
        recorder.onMilestone = { events.append(($0, $1)) }
        let (peer, connection) = try makePeer(recorder)

        advance(ms: 10)
        peer.peerConnection(connection, didChange: RTCIceConnectionState.connected)
        advance(ms: 10)
        peer.peerConnection(connection, didChange: RTCPeerConnectionState.connected)

        let ice = events.filter { $0.0 == .iceConnected }
        XCTAssertEqual(ice.count, 1)
        XCTAssertEqual(try XCTUnwrap(ice.first).1, 10, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(events.first { $0.0 == .dtlsConnected }).1, 20, accuracy: 0.001)
    }

    /// The first remote audio receiver anchors `first_remote_track_ms`; a video
    /// receiver never does.
    func testFirstRemoteAudioReceiverAnchorsTheRemoteTrackMilestone() throws {
        let fixtureReceivers = try makeRemoteReceiversAfterApplyingRemoteOffer()
        defer { fixtureReceivers.connection.close() }

        let recorder = makeRecorder(direction: .inbound)
        var events: [CallTimingMilestone] = []
        recorder.onMilestone = { event, _ in events.append(event) }
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, timingRecorder: recorder)
        self.peer = peer
        let connection = try XCTUnwrap(peer.connection)

        peer.peerConnection(connection, didAdd: try XCTUnwrap(fixtureReceivers.receivers.first { $0.track?.kind == "video" }), streams: [])
        XCTAssertFalse(events.contains(.firstRemoteTrack), "a video receiver is not a remote audio track")

        advance(ms: 10)
        peer.peerConnection(connection, didAdd: try XCTUnwrap(fixtureReceivers.receivers.first { $0.track?.kind == "audio" }), streams: [])
        XCTAssertEqual(events.filter { $0 == .firstRemoteTrack }.count, 1)
    }

    /// Applies the fixture remote offer to a recorder-less peer connection so the test
    /// can borrow its real audio/video `RTCRtpReceiver` objects for direct delegate calls.
    private func makeRemoteReceiversAfterApplyingRemoteOffer() throws -> (connection: RTCPeerConnection, receivers: [RTCRtpReceiver]) {
        let fixture = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        let connection = try XCTUnwrap(fixture.connection)
        let applied = expectation(description: "remote offer applied")
        connection.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: TestConstants.REMOTE_SDP),
                                       completionHandler: { error in
            XCTAssertNil(error)
            applied.fulfill()
        })
        wait(for: [applied], timeout: 10)
        let receivers = Array(connection.receivers)
        return (connection, receivers)
    }

    /// The stats reporter owns these callbacks; timing must work without replacing them.
    func testTimingDoesNotReplaceExistingPeerCallbacks() throws {
        let recorder = TelnyxCallTimingRecorder(direction: .outbound, useTrickleIce: true)
        let (peer, connection) = try makePeer(recorder)
        var iceConnectionEvents = 0
        var iceGatheringEvents = 0
        peer.onIceConnectionChange = { _ in iceConnectionEvents += 1 }
        peer.onIceGatheringChange = { _ in iceGatheringEvents += 1 }

        peer.peerConnection(connection, didChange: RTCIceGatheringState.gathering)
        peer.peerConnection(connection, didChange: RTCIceGatheringState.complete)
        peer.peerConnection(connection, didChange: RTCIceConnectionState.connected)

        XCTAssertEqual(iceGatheringEvents, 2)
        XCTAssertEqual(iceConnectionEvents, 1)
        let labels = stepLabels(recorder.callTimingsLines())
        XCTAssertTrue(labels.contains("ICE candidate gathering started"))
        XCTAssertTrue(labels.contains("All ICE candidates gathered"))
        XCTAssertTrue(labels.contains("ICE connection established"))
    }

    func testServerReflexiveOrRelayCandidateDetection() {
        let base = "candidate:842163049 1 udp 1677729535 203.0.113.7 54321 typ"
        XCTAssertTrue(Peer.isServerReflexiveOrRelay("\(base) srflx raddr 0.0.0.0 rport 0 generation 0"))
        XCTAssertTrue(Peer.isServerReflexiveOrRelay("\(base) relay raddr 198.51.100.2 rport 3478"))
        XCTAssertFalse(Peer.isServerReflexiveOrRelay("\(base) host generation 0"))
        XCTAssertFalse(Peer.isServerReflexiveOrRelay("\(base) prflx"))
        XCTAssertFalse(Peer.isServerReflexiveOrRelay("candidate:1 1 udp 1 203.0.113.7 54321"))
    }
}

// MARK: - Call report wiring

class CallTimingsReportTests: XCTestCase {

    private func makeInboundCall(callReportLogLevel: String = "debug", isAttach: Bool = false) -> Call {
        Call(callId: UUID(),
             remoteSdp: "v=0\r\n",
             sessionId: "<sessionId>",
             socket: Socket(),
             delegate: self,
             iceServers: InternalConfig.default.prodWebRTCIceServers,
             isAttach: isAttach,
             callReportLogLevel: callReportLogLevel)
    }

    private func callTimingsMessages(_ call: Call) -> [String] {
        (call.callReportCollector?.getLogs() ?? [])
            .map(\.message)
            .filter { $0.hasPrefix("[CallTimings]") }
    }

    func testClientCellularRadioObservationReachesCallReport() {
        let client = TxClient()
        let call = makeInboundCall(callReportLogLevel: "info")
        client.calls[call.callInfo!.callId] = call
        let context: [String: Any] = [
            "kind": "radioTechnologyChanged", "previousRadioTechnology": "NR", "radioTechnology": "NRNSA"
        ]
        let forwarded = expectation(description: "radio observation forwarded on main")
        client.networkMonitor.cellularRadioMonitor.onObservation?(context)
        DispatchQueue.main.async { forwarded.fulfill() }
        wait(for: [forwarded], timeout: 1)
        XCTAssertTrue(call.callReportCollector?.getLogs().contains {
            $0.message == "Cellular radio observed"
        } ?? false)
    }

    private func radioRecoveryFixture(state: CallState = .ACTIVE) -> (TxClient, Call) {
        let client = TxClient()
        client.networkMonitor.onNetworkStateChange = nil
        client.networkMonitor.stopMonitoring()
        drainRadioEvents()
        let call = makeInboundCall()
        client.calls[call.callInfo!.callId] = call
        call.updateCallState(callState: state)
        client.networkMonitor.cellularRadioMonitor.start()
        client.networkMonitor.cellularRadioMonitor.updatePath(isCellular: true)
        return (client, call)
    }

    private func drainRadioEvents() {
        let drained = expectation(description: "radio events handled on main")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }

    /// A radio-technology change goes through the signaling health monitor rather
    /// than reconnecting directly. With no socket the probe cannot be sent, so the
    /// monitor falls back to reconnect/reattach.
    func testRadioTechnologyChangeWithoutSignalingReattachesThroughHealthMonitor() {
        let (client, call) = radioRecoveryFixture()
        client.networkMonitor.cellularRadioMonitor.onObservation?(["kind": "radioTechnologyChanged"])
        // The reattach hops from the main queue to the health monitor's queue and
        // back, so poll the run loop briefly instead of using a fixed delay. An
        // NSPredicate expectation only re-evaluates about once per second, which is
        // too coarse for slower CI runners.
        let deadline = Date().addingTimeInterval(10)
        while call.callState != .RECONNECTING(reason: .networkSwitch) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(call.callState, .RECONNECTING(reason: .networkSwitch))
    }

    func testDataSubscriptionChangeRecoversHeldCall() {
        let (client, call) = radioRecoveryFixture(state: .HELD)
        client.networkMonitor.cellularRadioMonitor.onObservation?(["kind": "dataServiceChanged"])
        drainRadioEvents()
        XCTAssertEqual(call.callState, .RECONNECTING(reason: .networkSwitch))
    }

    func testBaselineAndUnavailableDoNotReconnect() {
        let (client, call) = radioRecoveryFixture()
        for kind in ["baseline", "unavailable"] {
            client.networkMonitor.cellularRadioMonitor.onObservation?(["kind": kind])
        }
        drainRadioEvents()
        XCTAssertEqual(call.callState, .ACTIVE)
    }

    func testQueuedRadioChangeIsDiscardedAfterLeavingCellularAndReturning() {
        let (client, call) = radioRecoveryFixture()
        let radio = client.networkMonitor.cellularRadioMonitor
        radio.onObservation?(["kind": "radioTechnologyChanged"])
        radio.updatePath(isCellular: false)
        radio.updatePath(isCellular: true)
        drainRadioEvents()
        XCTAssertEqual(call.callState, .ACTIVE)
    }

    func testQueuedRadioChangeIsDiscardedAfterMonitoringRestart() {
        let (client, call) = radioRecoveryFixture()
        let radio = client.networkMonitor.cellularRadioMonitor
        radio.onObservation?(["kind": "radioTechnologyChanged"])
        radio.stop()
        radio.start()
        radio.updatePath(isCellular: true)
        drainRadioEvents()
        XCTAssertEqual(call.callState, .ACTIVE)
    }

    func testRadioChangeDoesNotReconnectRingingCall() {
        let (client, call) = radioRecoveryFixture(state: .RINGING)
        client.networkMonitor.cellularRadioMonitor.onObservation?(["kind": "radioTechnologyChanged"])
        drainRadioEvents()
        XCTAssertEqual(call.callState, .RINGING)
    }

    func testAdditionalRadioChangesDoNotRestartInProgressRecovery() {
        let (client, call) = radioRecoveryFixture()
        let radio = client.networkMonitor.cellularRadioMonitor
        radio.onObservation?(["kind": "dataServiceChanged"])
        radio.onObservation?(["kind": "radioTechnologyChanged"])
        radio.onObservation?(["kind": "dataServiceChanged"])
        drainRadioEvents()
        // Let any recovery queued on the health monitor run before counting.
        let settled = expectation(description: "health monitor settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        let reconnectEntries = call.callReportCollector?.getLogs().filter {
            $0.message == "Call state changed" && String(describing: $0.context).lowercased().contains("reconnecting")
        } ?? []
        XCTAssertEqual(call.callState, .RECONNECTING(reason: .networkSwitch))
        XCTAssertEqual(reconnectEntries.count, 1)
    }

    func testInboundCallAddsCallTimingsBlockWhenActiveAndDtlsConnected() {
        let call = makeInboundCall()

        call.timingRecorder?.record(.dtlsConnected)
        call.updateCallState(callState: .ACTIVE)

        XCTAssertEqual(stepLabels(callTimingsMessages(call)), [
            "Call Start", "Invite received", "Remote SDP received",
            "Secure media channel established (DTLS)", "Call is active"
        ])
    }

    /// Like the JS SDK, a call that ends before it is active has no `[CallTimings]` block.
    func testCallThatEndsBeforeBecomingActiveHasNoCallTimingsBlock() {
        let call = makeInboundCall()

        call.timingRecorder?.record(.dtlsConnected)
        call.updateCallState(callState: .DONE(reason: nil))

        XCTAssertTrue(callTimingsMessages(call).isEmpty)
    }

    func testCallTimingsAreKeptWhenReportLogLevelIsHigher() {
        let call = makeInboundCall(callReportLogLevel: "error")

        call.timingRecorder?.record(.dtlsConnected)
        call.updateCallState(callState: .ACTIVE)

        XCTAssertFalse(callTimingsMessages(call).isEmpty)
        XCTAssertFalse(call.callReportCollector?.getLogs().contains { $0.message == "Call state changed" } ?? true,
                       "Other info logs must still follow the configured level")
    }

    func testReattachedCallsAreNotTimed() {
        let call = makeInboundCall(isAttach: true)

        call.updateCallState(callState: .DONE(reason: nil))

        XCTAssertNil(call.timingRecorder)
        XCTAssertTrue(callTimingsMessages(call).isEmpty)
    }

    func testOutboundCallStartsTimingAtInviteAndPassesItToPeer() {
        let call = Call(callId: UUID(),
                        sessionId: "<sessionId>",
                        socket: Socket(),
                        delegate: self,
                        iceServers: InternalConfig.default.prodWebRTCIceServers)
        XCTAssertNil(call.timingRecorder)

        call.newCall(callerName: "callerName", callerNumber: "callerNumber", destinationNumber: "destinationNumber")

        let lines = call.timingRecorder?.callTimingsLines() ?? []
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("[CallTimings][outbound][standard]") })
        XCTAssertTrue(stepLabels(lines).contains("Peer object created"))
        call.peer?.connection?.close()
    }

    /// The ANSWER that follows early media may carry no SDP, so receipt is taken from MEDIA.
    func testEarlyMediaRecordsRemoteSdpReceived() {
        let call = Call(callId: UUID(),
                        sessionId: "<sessionId>",
                        socket: Socket(),
                        delegate: self,
                        iceServers: InternalConfig.default.prodWebRTCIceServers)
        call.newCall(callerName: "callerName", callerNumber: "callerNumber", destinationNumber: "destinationNumber")
        let txClient = TxClient()

        call.handleVertoMessage(message: Message(["sdp": "v=0\r\n"], method: .MEDIA), dataMessage: "", txClient: txClient)
        call.handleVertoMessage(message: Message([:], method: .ANSWER), dataMessage: "", txClient: txClient)

        let labels = stepLabels(call.timingRecorder?.callTimingsLines() ?? [])
        XCTAssertTrue(labels.contains("Early media received from server"))
        XCTAssertTrue(labels.contains("Remote SDP received"))
        call.peer?.connection?.close()
    }
}

extension CallTimingsReportTests: CallProtocol {
    func callStateUpdated(call: Call) {}
}
