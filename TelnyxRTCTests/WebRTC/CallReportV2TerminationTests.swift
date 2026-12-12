//
//  CallReportV2TerminationTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// The JS `mapEndReason` parity matrix for the native termination classifier:
/// the local side keeps app-initiator semantics, a server cause follows the
/// remote rules (busy/no_answer causes, SIP 486/600 vs 480/408, answered first),
/// and only SDK-initiated failures may classify as `failed`.
@available(iOS 13.0, *)
final class CallReportV2TerminationTests: XCTestCase {

    // MARK: - Local side (app initiator)

    func testLocalAnsweredIsLocalHangup() {
        XCTAssertEqual(NativeV2Termination.classify(reason: CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                                                    local: true, outbound: true, answered: true), .localHangup)
        XCTAssertEqual(NativeV2Termination.classify(reason: nil, local: true, outbound: false, answered: true), .localHangup)
    }

    func testLocalBeforeAnswerIsRejectedForInbound() {
        XCTAssertEqual(NativeV2Termination.classify(reason: nil, local: true, outbound: false, answered: false), .rejected)
    }

    func testLocalBeforeAnswerIsCancelledForOutbound() {
        XCTAssertEqual(NativeV2Termination.classify(reason: nil, local: true, outbound: true, answered: false), .cancelled)
    }

    // MARK: - Remote side (JS remote: initiator rules, answered first)

    func testRemoteAnsweredAlwaysRemoteHangup() {
        // The answer overrides every cause: the remote side hung up an active call.
        for reason in [CallTerminationReason(cause: "USER_BUSY", causeCode: 17, sipCode: 486),
                       CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16, sipCode: 500),
                       nil] {
            XCTAssertEqual(NativeV2Termination.classify(reason: reason, local: false, outbound: false, answered: true),
                           .remoteHangup)
        }
    }

    func testRemoteBusyCausesAndSipCodes() {
        for reason in [CallTerminationReason(cause: "USER_BUSY", causeCode: 17),
                       CallTerminationReason(cause: "CALL_REJECTED_BUSY", causeCode: 17),
                       CallTerminationReason(sipCode: 486),
                       CallTerminationReason(sipCode: 600)] {
            XCTAssertEqual(NativeV2Termination.classify(reason: reason, local: false, outbound: false, answered: false),
                           .busy)
        }
    }

    func testRemoteNoAnswerCausesAndSipCodes() {
        for reason in [CallTerminationReason(cause: "NO_ANSWER", causeCode: 19),
                       CallTerminationReason(cause: "NO_USER_RESPONSE", causeCode: 18),
                       CallTerminationReason(cause: "ORIGINATOR_CANCEL_TIMEOUT"),
                       CallTerminationReason(sipCode: 480),
                       CallTerminationReason(sipCode: 408)] {
            XCTAssertEqual(NativeV2Termination.classify(reason: reason, local: false, outbound: false, answered: false),
                           .noAnswer)
        }
    }

    func testRemoteOtherCausesAreRemoteHangup() {
        // JS maps every unmatched remote cause to remote_hangup.
        for reason in [CallTerminationReason(cause: "ORIGINATOR_CANCEL", causeCode: 487, sipCode: 487),
                       CallTerminationReason(cause: "NORMAL_CLEARING", causeCode: 16),
                       CallTerminationReason(cause: "UNALLOCATED_NUMBER", causeCode: 1, sipCode: 404),
                       CallTerminationReason(causeCode: 17),
                       CallTerminationReason(sipCode: 603),
                       nil] {
            XCTAssertEqual(NativeV2Termination.classify(reason: reason, local: false, outbound: false, answered: false),
                           .remoteHangup)
        }
    }

    func testRemoteCausesMatchCaseInsensitively() {
        // The JS server causes arrive uppercase; the native boundary uppercases
        // the cause before the string comparisons.
        XCTAssertEqual(NativeV2Termination.classify(reason: CallTerminationReason(cause: "user_busy"),
                                                    local: false, outbound: false, answered: false), .busy)
        XCTAssertEqual(NativeV2Termination.classify(reason: CallTerminationReason(cause: "no_answer"),
                                                    local: false, outbound: false, answered: false), .noAnswer)
    }

    // MARK: - SDK-initiated failures only

    func testSdkInitiatedFailureIsFailed() {
        XCTAssertEqual(NativeV2Termination.classify(reason: nil, local: false, outbound: true, answered: false,
                                                    sdkInitiated: true), .failed)
        XCTAssertEqual(NativeV2Termination.classify(reason: CallTerminationReason(cause: "USER_BUSY", causeCode: 17, sipCode: 486),
                                                    local: false, outbound: false, answered: false,
                                                    sdkInitiated: true), .failed)
    }

    func testRemoteCausesNeverClassifyAsFailed() {
        // The old mapping turned remote 4xx/5xx into `failed`; JS parity keeps
        // those on the remote rules.
        for reason in [CallTerminationReason(sipCode: 403),
                       CallTerminationReason(sipCode: 500),
                       CallTerminationReason(cause: "NORMAL_TEMPORARY_FAILURE", causeCode: 41),
                       CallTerminationReason(cause: "MANDATORY_IE_MISSING", causeCode: 96)] {
            let reason = NativeV2Termination.classify(reason: reason, local: false, outbound: false, answered: false)
            XCTAssertNotEqual(reason, .failed)
        }
    }
}
