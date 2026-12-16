//
//  CallReportV2AudioEventsTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import AVFoundation
import TelnyxWebRTC
import XCTest
@testable import TelnyxRTC

/// Audio facts on the V2 report: CallKit activation, its result, and interruptions.
final class CallReportV2AudioEventsTests: XCTestCase {

    // MARK: - Interruption fields

    func testInterruptionFields() {
        let began = AudioInterruptionFact.fields([
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
        ])
        XCTAssertEqual(began?["phase"] as? String, "began")
        XCTAssertNil(began?["should_resume"])

        let ended = AudioInterruptionFact.fields([
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
        ])
        XCTAssertEqual(ended?["phase"] as? String, "ended")
        XCTAssertEqual(ended?["should_resume"] as? Bool, true)

        XCTAssertNil(AudioInterruptionFact.fields(nil))
        XCTAssertNil(AudioInterruptionFact.fields([AVAudioSessionInterruptionTypeKey: UInt(99)]))
    }

    // MARK: - Facts on the report

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    private func makeClient() -> TxClient {
        let client = TxClient()
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.captureCallReportsV2Only = true
        client.callReportV2ForTesting.configure(config, environment: "development")
        return client
    }

    private func beginCall(_ report: CallReportV2) -> CallReportV2Call? {
        report.begin(id: "live-call", outbound: true, reattach: false, trickleIce: true,
                     forceRelay: false, iceServerCount: 1)
    }

    /// Every recorded fact with that name, with the call it is stamped with.
    private func facts(_ name: String, in report: CallReportV2) -> [(callId: String?, details: [String: Any])] {
        let drained = expectation(description: "owner queue drained")
        report.whenDrainedForTesting { drained.fulfill() }
        wait(for: [drained], timeout: 30)
        var events: [[String: Any]] = []
        let captured = expectation(description: "captured frames")
        report.capturedFrames { frames in
            events = frames.compactMap { frame in
                guard let data = frame.data(using: .utf8),
                      let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return rpc["params"] as? [String: Any]
            }
            captured.fulfill()
        }
        wait(for: [captured], timeout: 30)
        return events.flatMap { event -> [(callId: String?, details: [String: Any])] in
            let callId = (event["ids"] as? [String: Any])?["call_id"] as? String
            let entries = (event["payload"] as? [String: Any])?["entries"] as? [[String: Any]]
                ?? [event["payload"] as? [String: Any] ?? [:]]
            return entries.compactMap { entry in
                guard let details = entry["details"] as? [String: Any], details["fact"] as? String == name else { return nil }
                return (callId, details)
            }
        }
    }

    @available(iOS 13.0, *)
    func testCallKitActivationAndItsResultBelongToTheLiveCall() throws {
        let client = makeClient()
        let report = client.callReportV2ForTesting
        let call = beginCall(report)
        defer { client.disableAudioSession(audioSession: AVAudioSession.sharedInstance()) }

        client.enableAudioSession(audioSession: AVAudioSession.sharedInstance())

        let activation = facts("callkit_audio_activation", in: report)
        XCTAssertEqual(activation.map { $0.callId }, ["live-call"])
        XCTAssertEqual(activation.first?.details["active"] as? Bool, true)

        let result = try XCTUnwrap(facts("callkit_audio_activation_result", in: report).first)
        XCTAssertEqual(result.callId, "live-call")
        let enabled = RTCAudioSession.sharedInstance().isAudioEnabled
        XCTAssertEqual(result.details["webrtc_audio_enabled"] as? Bool, enabled)
        // A simulator without audio hardware may refuse activation; the result must say so.
        let succeeded = try XCTUnwrap(result.details["succeeded"] as? Bool)
        XCTAssertEqual(succeeded, result.details["error_code"] == nil)
        withExtendedLifetime(call) {}
    }

    @available(iOS 13.0, *)
    func testInterruptionNotificationBelongsToTheLiveCall() {
        let client = makeClient()
        let report = client.callReportV2ForTesting
        let call = beginCall(report)

        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
        ])

        let interruptions = facts("audio_session_interruption", in: report)
        XCTAssertEqual(interruptions.map { $0.callId }, ["live-call"])
        XCTAssertEqual(interruptions.first?.details["phase"] as? String, "began")
        withExtendedLifetime(call) {}
    }

    @available(iOS 13.0, *)
    func testActivationWithoutACallStaysCallLess() {
        let client = makeClient()
        client.disableAudioSession(audioSession: AVAudioSession.sharedInstance())
        XCTAssertEqual(facts("callkit_audio_activation", in: client.callReportV2ForTesting).map { $0.callId }, [nil])
        XCTAssertEqual(facts("callkit_audio_activation_result", in: client.callReportV2ForTesting).map { $0.callId }, [nil])
    }
    #endif
}
