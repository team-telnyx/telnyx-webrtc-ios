//
//  CallReportV2CallTimingsTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// The V2 `call_timings` payload carries the ICE-connected and first-remote-audio-track
/// milestones with the Android `AndroidV2Capture.kt` semantics: one coalesced record,
/// anchored at the call's start, emitted when the call is active and DTLS has connected,
/// and late milestones follow the existing behaviour (no second record, no delay).
@available(iOS 13.0, *)
final class CallReportV2CallTimingsTests: XCTestCase {

    // MARK: - Fixtures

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

    /// The milestone sequence of an inbound call in establishment order, ending with
    /// the two that trigger the single coalesced record.
    private static let establishmentOrder: [(CallTimingMilestone, Double)] = [
        (.inviteReceived, 0.0),
        (.answerInitiated, 217.0),
        (.peerCreated, 227.0),
        (.mediaDevicesAcquired, 234.0),
        (.peerSetupComplete, 234.5),
        (.sdpNegotiationStarted, 236.5),
        (.remoteSdpSet, 246.0),
        (.firstRemoteTrack, 250.0),
        (.localSdpCreated, 247.0),
        (.localSdpSet, 280.0),
        (.answerSent, 283.0),
        (.iceGatheringStarted, 292.5),
        (.callActive, 286.0),
        (.firstIceCandidate, 297.5),
        (.firstSrflxRelayCandidate, 343.5),
        (.iceConnected, 650.0),
        (.dtlsConnected, 1410.5)
    ]

    // MARK: - The payload carries both milestones

    #if canImport(TelnyxSharedModule)
    func testCallTimingsCarryIceConnectedAndFirstRemoteTrack() {
        let report = makeCaptureOnlyReport()
        let call = report.begin(id: "timings-call", outbound: false, reattach: false,
                                trickleIce: true, forceRelay: false, iceServerCount: 2)
        Self.establishmentOrder.forEach { call.milestone($0.0, elapsed: $0.1) }

        let events = waitForFrames(report)
        let timings = payload(named: "call_timings", in: events)
        XCTAssertEqual(timings?["complete"] as? Bool, true)

        let expected: [String: Double] = [
            "answer_called_ms": 217.0,
            "peer_created_ms": 227.0,
            "media_devices_acquired_ms": 234.0,
            "peer_setup_complete_ms": 234.5,
            "sdp_negotiation_started_ms": 236.5,
            "sdp_local_created_ms": 247.0,
            "local_description_applied_ms": 280.0,
            "ice_gathering_started_ms": 292.5,
            "sdp_sent_ms": 283.0,
            "first_ice_candidate_ms": 297.5,
            "first_srflx_or_relay_candidate_ms": 343.5,
            "remote_description_applied_ms": 246.0,
            "call_active_ms": 286.0,
            "first_remote_track_ms": 250.0,
            "ice_connected_ms": 650.0,
            "dtls_connected_ms": 1410.5
        ]
        for (key, value) in expected {
            XCTAssertEqual((timings?[key] as? NSNumber)?.doubleValue ?? -1, value,
                           accuracy: 0.001, "call_timings[\(key)] must carry the recorded milestone")
        }
        for absent in ["remote_ringing_ms", "early_media_ms", "remote_answered_ms",
                       "all_ice_candidates_gathered_ms", "first_packet_received_ms"] {
            XCTAssertNil(timings?[absent], "inbound call_timings must not carry \(absent)")
        }
    }

    // MARK: - Late milestones follow the existing behaviour

    func testLateMilestonesDoNotResendOrDelayTheCoalescedRecord() {
        let report = makeCaptureOnlyReport()
        let call = report.begin(id: "late-timings-call", outbound: false, reattach: false,
                                trickleIce: true, forceRelay: false, iceServerCount: 2)
        call.milestone(.answerInitiated, elapsed: 217.0)
        call.milestone(.callActive, elapsed: 286.0)
        call.milestone(.dtlsConnected, elapsed: 1410.5)

        // The record is already out when the trailing milestones arrive.
        call.milestone(.iceConnected, elapsed: 650.0)
        call.milestone(.firstRemoteTrack, elapsed: 250.0)

        let events = waitForFrames(report)
        let timingsEvents = events.filter { $0["name"] as? String == "call_timings" }
        XCTAssertEqual(timingsEvents.count, 1, "exactly one coalesced call_timings record")
        let timings = timingsEvents.first?["payload"] as? [String: Any]
        XCTAssertEqual(timings?["complete"] as? Bool, true)
        XCTAssertNil(timings?["ice_connected_ms"], "a late ICE milestone is not rewritten into the record")
        XCTAssertNil(timings?["first_remote_track_ms"], "a late remote-track milestone is not rewritten into the record")
        XCTAssertEqual((timings?["dtls_connected_ms"] as? NSNumber)?.doubleValue ?? -1, 1410.5, accuracy: 0.001)
    }
    #endif
}
