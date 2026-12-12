//
//  CallReportV2RecoveryTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import TelnyxWebRTC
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

    /// The event's occurred-at stamp (ISO-8601), whichever key the frame carries it under.
    private func stamp(of event: [String: Any]) -> String? {
        for key in ["occurred_at", "ts", "timestamp"] {
            if let value = event[key] as? String { return value }
        }
        XCTFail("no timestamp key in event: \(event.keys.sorted())")
        return nil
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
        // JS telemetry never records recovering as last_state: the replaced segment
        // reports the state it was in before recovery (JS 07b6e4b3 seq 788,
        // d6c00243 seq 1763: last_state active).
        XCTAssertEqual(ended["last_state"] as? String, "active")
        // JS stamps the old segment's call_ended before the reattached call_started.
        let endedEvent = events.first { $0["name"] as? String == "call_ended" } ?? [:]
        let reattachStarted = events.last { $0["name"] as? String == "call_started" } ?? [:]
        if let endedAt = stamp(of: endedEvent), let startedAt = stamp(of: reattachStarted) {
            XCTAssertLessThanOrEqual(endedAt, startedAt,
                                     "the replaced segment ends no later than the reattached one starts")
        }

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

    /// JS `finalUsed`: a final read counts only with at least the newest tick's RTP
    /// packets (a closed peer's stats lack the RTP streams, which zeroed iOS prod
    /// a8b5f41b's attach-recovery totals).
    func testFinalStatsRulesFollowJS() {
        XCTAssertFalse(NativeV2FinalStats.isUsable(final: nil, lastTickPackets: 10))
        XCTAssertTrue(NativeV2FinalStats.isUsable(final: [:], lastTickPackets: nil),
                      "JS `final != null`: a read without RTP rows still counts before any tick")
        let stale = ["in.packetsReceived": 4.0, "out.packetsSent": 5.0]
        XCTAssertEqual(NativeV2FinalStats.packets(stale), 9)
        XCTAssertFalse(NativeV2FinalStats.isUsable(final: stale, lastTickPackets: 10),
                       "a final read behind the last tick is not used")
        XCTAssertTrue(NativeV2FinalStats.isUsable(final: stale, lastTickPackets: 9))
        XCTAssertTrue(NativeV2FinalStats.isUsable(final: ["tr.bytesSent": 1], lastTickPackets: nil))
        XCTAssertFalse(NativeV2FinalStats.isUsable(final: ["tr.bytesSent": 1], lastTickPackets: 3),
                       "a closed peer's transport-only stats never replace the RTP totals")
    }

    /// JS 07b6e4b3 seq 788: the attach-recovery segment's call_ended carries the same
    /// extra as any call_ended (final_stats, ice_restarts, candidate counts, the peer
    /// states read before the close, peer_connections, stats_failures).
    @available(iOS 13.0, *)
    func testAttachRecoverySegmentCarriesTheJSEndedExtra() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        let factory = RTCPeerConnectionFactory()
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with: RTCConfiguration(), constraints: constraints, delegate: nil) else {
            return XCTFail("no peer connection")
        }
        let original = report.begin(id: "segment-extra", outbound: true, reattach: false, trickleIce: true,
                                    forceRelay: false, iceServerCount: 1)
        original.start(peer: peer)
        original.state(.ACTIVE)
        original.state(.DROPPED(reason: .networkLost))
        _ = waitForFrames(report)
        // Call.endForAttachCall: the report reads the peer, then the SDK closes it.
        original.peerClosing(peer)
        peer.close()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))

        let reattached = report.begin(id: "segment-extra", outbound: true, reattach: true, trickleIce: true,
                                      forceRelay: false, iceServerCount: 1)
        reattached.state(.ACTIVE)
        let extra = endedPayload(waitForFrames(report))["extra"] as? [String: Any] ?? [:]
        XCTAssertEqual(extra["hangup_initiator"] as? String, "sdk:attach-recovery")
        for key in ["final_stats", "ice_restarts", "local_candidates", "remote_candidates",
                    "peer_connections", "stats_failures", "peer",
        ] {
            XCTAssertNotNil(extra[key], "attach-recovery call_ended.extra.\(key) is missing")
        }
        XCTAssertEqual((extra["peer_connections"] as? NSNumber)?.doubleValue, 1)
        let peerStates = extra["peer"] as? [String: Any] ?? [:]
        XCTAssertNotEqual(peerStates["signaling_state"] as? String, "closed",
                          "the peer states are the ones read before the close")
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
        XCTAssertEqual(ended["last_state"] as? String, "active",
                       "JS last_state skips recovering: the call was active before it was lost")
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

    @available(iOS 13.0, *)
    func testHeldCallLostInRecoveryReportsHeldAsLastState() {
        let report = makeCaptureOnlyReport()
        let call = report.begin(id: "held-lost-call", outbound: true, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        call.state(.ACTIVE)
        call.state(.HELD)
        call.state(.DROPPED(reason: .networkLost))
        call.state(.RECONNECTING(reason: .networkLost))
        call.state(.DONE())
        call.finish(peer: nil, reason: CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                    local: true, sdkInitiated: false) {}
        let ended = endedPayload(waitForFrames(report))
        XCTAssertEqual(ended["end_reason"] as? String, "network_lost")
        XCTAssertEqual(ended["last_state"] as? String, "held")
    }

    @available(iOS 13.0, *)
    func testReattachedSegmentLostBeforeActiveReportsNew() {
        CallReportV2.disablePathMonitorForTesting = true
        defer { CallReportV2.disablePathMonitorForTesting = false }
        let report = makeCaptureOnlyReport()
        let original = report.begin(id: "relost-call", outbound: true, reattach: false, trickleIce: true,
                                    forceRelay: false, iceServerCount: 1)
        original.state(.ACTIVE)
        original.state(.DROPPED(reason: .networkLost))
        _ = waitForFrames(report)
        // JS: the attach-built call starts at new and onState(recovering) is not a
        // last_state, so a reattach that never reaches active ends with last_state new.
        let reattached = report.begin(id: "relost-call", outbound: true, reattach: true, trickleIce: true,
                                      forceRelay: false, iceServerCount: 1)
        reattached.state(.DONE())
        reattached.finish(peer: nil, reason: CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                          local: true, sdkInitiated: false) {}
        let events = waitForFrames(report)
        let ended = events.filter { $0["name"] as? String == "call_ended" }
            .compactMap { $0["payload"] as? [String: Any] }
        XCTAssertEqual(ended.count, 2)
        XCTAssertEqual(ended.first?["last_state"] as? String, "active")
        XCTAssertEqual(ended.last?["end_reason"] as? String, "network_lost")
        XCTAssertEqual(ended.last?["last_state"] as? String, "new")
    }

    @available(iOS 13.0, *)
    func testDoneBeforeFinishKeepsTheLastLiveStateNotHangup() {
        let report = makeCaptureOnlyReport()
        let call = report.begin(id: "done-first-call", outbound: true, reattach: false, trickleIce: true,
                                forceRelay: false, iceServerCount: 1)
        call.state(.ACTIVE)
        call.state(.DONE())
        call.finish(peer: nil, reason: CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                    local: true, sdkInitiated: false) {}
        let events = waitForFrames(report)
        let ended = endedPayload(events)
        // JS telemetry never records hangup as last_state.
        XCTAssertEqual(ended["last_state"] as? String, "active")
        XCTAssertEqual(states(events), ["<null>->active", "active->hangup", "hangup->destroy"])
    }
    #endif
}

/// OVN-IOS-9: recovery warnings 36003/36004 follow JS 2264df45 SignalingHealthMonitor:
/// one 36004 per ICE restart (also after a probe proved stale signaling healthy, JS
/// `_resolveProbe`), the JS reason texts, and the JS `source` values.
final class SignalingHealthMonitorWarningTests: XCTestCase {
    private final class WarningLog {
        private let lock = NSLock()
        private var items: [SignalingHealthMonitor.RecoveryWarning] = []
        func append(_ warning: SignalingHealthMonitor.RecoveryWarning) { lock.lock(); items.append(warning); lock.unlock() }
        var all: [SignalingHealthMonitor.RecoveryWarning] { lock.lock(); defer { lock.unlock() }; return items }
        var media: [String] { all.compactMap { if case .mediaRecoveryRequired(let reason) = $0 { return reason }; return nil } }
        var signaling: [(reason: String, source: String)] {
            all.compactMap { if case .signalingRecoveryRequired(let reason, let source) = $0 { return (reason, source) }; return nil }
        }
    }

    func testFreshSignalingIceFailureRaisesJSMediaReason() {
        let call = makeCall()
        let log = WarningLog()
        let restarted = expectation(description: "ICE restart")
        let monitor = SignalingHealthMonitor(
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restarted.fulfill() },
            requestReattach: { _ in XCTFail("no reattach") },
            onWarning: { _, warning in log.append(warning) }
        )
        monitor.iceConnectionStateDidChange(call, state: .failed)
        wait(for: [restarted], timeout: 2)
        XCTAssertEqual(log.media, ["Peer connection failure (ice_failed)"])
        XCTAssertTrue(log.signaling.isEmpty)
    }

    func testHealthyProbeAfterStaleSignalingRaisesMediaRecoveryWarning() {
        let call = makeCall()
        let log = WarningLog()
        let probed = expectation(description: "probe sent")
        let restarted = expectation(description: "ICE restart after the matching probe response")
        let monitor = SignalingHealthMonitor(
            signalingProbeTimeout: 2,
            recentInboundActivityThreshold: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: { probed.fulfill(); return "probe-1" },
            startIceRestart: { _ in restarted.fulfill() },
            requestReattach: { _ in XCTFail("no reattach") },
            onWarning: { _, warning in log.append(warning) }
        )
        waitPast(0.03)
        monitor.peerConnectionStateDidChange(call, state: .failed)
        wait(for: [probed], timeout: 2)
        XCTAssertTrue(log.all.isEmpty, "no warning while the probe is pending (JS defers the media recovery)")
        monitor.signalingMessageReceived(response(id: "probe-1"))
        wait(for: [restarted], timeout: 2)
        XCTAssertEqual(log.media, ["Peer connection failure (connection_failed)"])
        XCTAssertTrue(log.signaling.isEmpty)
    }

    func testProbeTimeoutRaisesProbeSourcedSignalingWarning() {
        let call = makeCall()
        let log = WarningLog()
        let reattached = expectation(description: "reattach after probe timeout")
        let monitor = SignalingHealthMonitor(
            signalingProbeTimeout: 0.02,
            recentInboundActivityThreshold: 0.01,
            staleInboundActivityThreshold: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-1" },
            startIceRestart: { _ in XCTFail("no ICE restart") },
            requestReattach: { _ in reattached.fulfill() },
            onWarning: { _, warning in log.append(warning) }
        )
        waitPast(0.03)
        monitor.iceConnectionStateDidChange(call, state: .failed)
        wait(for: [reattached], timeout: 2)
        XCTAssertTrue(log.media.isEmpty)
        XCTAssertEqual(log.signaling.map { $0.source }, ["probe"])
        XCTAssertEqual(log.signaling.first?.reason, "Signaling health probe timed out: no inbound WS activity after probe")
    }

    func testPeerFailureWithSignalingDownRaisesPeerFailureSource() {
        let call = makeCall()
        let log = WarningLog()
        let reattached = expectation(description: "reattach")
        let monitor = SignalingHealthMonitor(
            isSignalingAvailable: { false },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in XCTFail("no ICE restart") },
            requestReattach: { _ in reattached.fulfill() },
            onWarning: { _, warning in log.append(warning) }
        )
        monitor.peerConnectionStateDidChange(call, state: .failed)
        wait(for: [reattached], timeout: 2)
        XCTAssertEqual(log.signaling.count, 1)
        XCTAssertEqual(log.signaling.first?.reason, "Peer failure detected (connection_failed) while signaling is unhealthy")
        XCTAssertEqual(log.signaling.first?.source, "peer_failure")
    }

    func testIceRestartRequestFailureNamesTheCall() {
        let call = makeCall()
        let log = WarningLog()
        let restarted = expectation(description: "ICE restart")
        let reattached = expectation(description: "reattach")
        let monitor = SignalingHealthMonitor(
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restarted.fulfill() },
            requestReattach: { _ in reattached.fulfill() },
            onWarning: { _, warning in log.append(warning) }
        )
        monitor.peerConnectionStateDidChange(call, state: .failed)
        wait(for: [restarted], timeout: 2)
        monitor.iceRestartRequestDidFail(for: call, error: NSError(domain: "test", code: 1))
        wait(for: [reattached], timeout: 2)
        XCTAssertEqual(log.media, ["Peer connection failure (connection_failed)"])
        XCTAssertEqual(log.signaling.first?.reason,
                       "ICE restart failed for call \(call.signalingCallId.uuidString.lowercased())")
        XCTAssertEqual(log.signaling.first?.source, "peer_failure")
    }

    func testIceRestartTimeoutIsARequestTimeout() {
        let call = makeCall()
        let log = WarningLog()
        let reattached = expectation(description: "reattach")
        let monitor = SignalingHealthMonitor(
            iceRestartTimeout: 0.02,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in },
            requestReattach: { _ in reattached.fulfill() },
            onWarning: { _, warning in log.append(warning) }
        )
        monitor.iceConnectionStateDidChange(call, state: .failed)
        wait(for: [reattached], timeout: 2)
        XCTAssertEqual(log.signaling.first?.source, "request")
        XCTAssertEqual(log.signaling.first?.reason,
                       "Critical signaling request timed out (method=telnyx_rtc.modify, timeout=20ms)")
    }

    func testNoInboundRtpAfterRestartIsANoRtpRecovery() {
        let call = makeCall()
        let log = WarningLog()
        let restarted = expectation(description: "ICE restart")
        let reattached = expectation(description: "reattach")
        let monitor = SignalingHealthMonitor(
            postIceRestartMediaTimeout: 0.02,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restarted.fulfill() },
            requestReattach: { _ in reattached.fulfill() },
            onWarning: { _, warning in log.append(warning) }
        )
        monitor.peerConnectionStateDidChange(call, state: .failed)
        wait(for: [restarted], timeout: 2)
        monitor.iceRestartDidComplete(for: call)
        wait(for: [reattached], timeout: 2)
        XCTAssertEqual(log.signaling.first?.source, "no_rtp")
        XCTAssertEqual(log.signaling.first?.reason, "No RTP inbound 20ms after ICE restart")
    }

    func testSocketDownDuringActiveCallRaisesNoWarning() {
        let call = makeCall()
        let log = WarningLog()
        let reattached = expectation(description: "reattach")
        reattached.assertForOverFulfill = false
        let monitor = SignalingHealthMonitor(
            signalingHealthCheckInterval: 0.01,
            isSignalingAvailable: { false },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in XCTFail("no ICE restart") },
            requestReattach: { _ in reattached.fulfill() },
            onWarning: { _, warning in log.append(warning) }
        )
        monitor.callStateDidChange(call)
        wait(for: [reattached], timeout: 2)
        XCTAssertTrue(log.all.isEmpty, "JS _check() raises no warning while the socket is down")
    }

    private func waitPast(_ seconds: TimeInterval) {
        let passed = expectation(description: "time passes")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { passed.fulfill() }
        wait(for: [passed], timeout: 2)
    }

    private func response(id: String) -> Message {
        Message().decode(message: "{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{}}")!
    }

    private func makeCall() -> Call {
        let call = Call(
            callId: UUID(),
            remoteSdp: "",
            sessionId: "test-session",
            socket: Socket(),
            delegate: delegate,
            iceServers: []
        )
        call.callState = .ACTIVE
        return call
    }

    private let delegate = WarningTestsCallDelegate()
}

private final class WarningTestsCallDelegate: CallProtocol {
    func callStateUpdated(call: Call) {}
}
