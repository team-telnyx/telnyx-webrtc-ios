//
//  PeerConnectionTests.swift
//  TelnyxRTCTests
//
//  Created by Guillermo Battistel on 19/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import XCTest
import AVFoundation
import WebRTC
@testable import TelnyxRTC

class PeerConnectionTests: XCTestCase {
    private var peerConnection: Peer?

    override func setUpWithError() throws {
        print("PeerConnectionTests:: setUpWithError")
        //Setup the SDK
        let config = InternalConfig.default
        self.peerConnection = Peer(iceServers: config.prodWebRTCIceServers)
    }

    override func tearDownWithError() throws {
        print("PeerConnectionTests:: tearDownWithError")
        self.peerConnection?.connection?.close()
        self.peerConnection = nil
    }

    /**
     Test peer initialization. We are checkin if Peer is fully configured
     */
    func testPeerInit() {
        //Check if connection was created
        XCTAssertNotNil(self.peerConnection?.connection)

        //Check valid semantics
        // The sdk currently only supports audio
        let semantics = self.peerConnection?.connection?.configuration.sdpSemantics
        XCTAssertEqual(semantics, .unifiedPlan) //Currently we support planB for video calls.
                                          //Unified plan for video calls is currently not supported from the backend.

        //Check valid audio sender
        let audio = self.peerConnection?.connection?.senders
            .compactMap { return $0.track as? RTCAudioTrack }.first // Search for Audio track
        XCTAssertNotNil(audio)
    }

    func testPeerConnectionStateCallbackForwardsFailure() {
        var receivedState: RTCPeerConnectionState?
        self.peerConnection?.onPeerConnectionStateChange = { state in
            receivedState = state
        }

        guard let peerConnection = self.peerConnection,
              let connection = peerConnection.connection else {
            return XCTFail("Expected peer connection")
        }

        peerConnection.peerConnection(connection, didChange: RTCPeerConnectionState.failed)

        XCTAssertEqual(receivedState, .failed)
    }

    /**
     Test offer creation.
     - We should get an SDP if everythigng is correctly setup
     - Wait until ICE negotiation finishes onICECandidate should be called after that
     */
    func testCreateOffer() {
        //SDP should be nil when creating the first offer
        let sdpPreviousNegotiation = self.peerConnection?.connection?.localDescription
        XCTAssertNil(sdpPreviousNegotiation)
        self.peerConnection?.offer(completion: { (sdp, error)  in

            if let error = error {
                print("Error creating the offer: \(error)")
                return
            }

            guard let sdp = sdp else {
                return
            }
            print("Error creating the offer: \(sdp)")
        })

        // Creating an offer takes a short time, lets wait a few seconds for it.
        sleep(5)
        //SDP should contain ICE Candidates. At least one is required to start calling
        let sdpAfterNegotiation = self.peerConnection?.connection?.localDescription
        XCTAssertNotNil(sdpAfterNegotiation)
        XCTAssertTrue(sdpAfterNegotiation?.sdp.contains("ice-") ?? false)
    }

    /**
     Test Peer create answer after receiving a remote SDP
     - Set the remote description.
     - Create the answer and wait for the local SDP after the ICE negotiation
     */
    func testCreateAnwser() {
        // Create SDP from file.
        let remoteDescription = RTCSessionDescription(type: .offer, sdp: TestConstants.REMOTE_SDP)

        //Set the incoming remote SDP
        self.peerConnection?.connection?.setRemoteDescription(remoteDescription, completionHandler: { (error) in
            guard let error = error else {
                return
            }
            print("Error setting remote description: \(error)")
        })

        //Answer the call
        self.peerConnection?.answer(callLegId: "",completion: { (sdp, error)  in

            if let error = error {
                print("Error creating the answering: \(error)")
                return
            }

            guard let sdp = sdp else {
                return
            }
            print("Answer completed >> SDP: \(sdp)")
        })

        // Creating an offer takes a short time, lets wait a few seconds for it.
        sleep(5)

        //SDP should contain ICE Candidates. At least one is required to start calling
        let sdpAfterNegotiation = self.peerConnection?.connection?.localDescription
        XCTAssertNotNil(sdpAfterNegotiation)
        XCTAssertTrue(sdpAfterNegotiation?.sdp.contains("ice-") ?? false)
    }
}

/// Tests for the audio-session ownership contract (VSDK-1262).
///
/// The SDK drives the shared audio session by default: a non-attach peer applies its
/// WebRTC audio configuration at call setup and the audio/ICE recovery paths reconfigure
/// the session, including activation/deactivation cycles. These tests pin the SDK-managed
/// contract and the recovery contract: an audio-reset sequence that is queued before call
/// teardown must report its completion — so `TxClient` resumes audio-route monitoring —
/// and must never overwrite app-owned session settings afterwards.
final class AudioSessionManagementPeerTests: XCTestCase {
    private var peer: Peer?

    override func tearDownWithError() throws {
        self.peer?.connection?.close()
        self.peer = nil
    }

    /// SDK-managed peers (the default) keep configuring the shared audio session for calls.
    func testSdkManagedPeerConfiguresTheAudioSessionForCalls() {
        let rtcAudioSession = RTCAudioSession.sharedInstance()

        // Let any audio work queued by earlier tests settle first.
        sleep(1)

        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = true
        defer {
            rtcAudioSession.useManualAudio = true
            rtcAudioSession.isAudioEnabled = false
        }

        self.peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)

        // The SDK audio configuration runs asynchronously on the audio queue.
        sleep(1)

        XCTAssertTrue(rtcAudioSession.useManualAudio,
                      "SDK-managed peers must keep manual control of the WebRTC audio unit")
        XCTAssertFalse(rtcAudioSession.isAudioEnabled,
                       "SDK-managed peers must start muted until the app enables the audio device")
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord,
                       "SDK-managed peers must apply the call audio category")
        XCTAssertTrue(AVAudioSession.sharedInstance().categoryOptions.contains(.allowBluetoothA2DP),
                      "SDK-managed peers must keep the options CallKit speaker sync needs")
    }

    /// Attach (reconnect) peers never reconfigure the shared audio session.
    func testAttachPeerLeavesTheAudioSessionToTheHost() {
        let rtcAudioSession = RTCAudioSession.sharedInstance()

        // Let any audio work queued by earlier tests settle first.
        sleep(1)

        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = true
        defer {
            rtcAudioSession.useManualAudio = true
            rtcAudioSession.isAudioEnabled = false
        }

        // Attach peers skip the SDK audio configuration at init, so the app-owned
        // audio state below must still be intact right after construction.
        self.peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true)

        XCTAssertFalse(rtcAudioSession.useManualAudio,
                       "attach must not apply the SDK audio configuration")
        XCTAssertTrue(rtcAudioSession.isAudioEnabled,
                      "attach must not toggle the audio device state")
    }

    /// A queued audio-reset recovery sequence must be settled when the call tears down:
    /// exactly one completion notification reports the captured speaker state and the
    /// queued recovery work must not overwrite app-owned session settings afterwards.
    func testTeardownDuringQueuedAudioResetReportsCompletionAndLeavesAppOwnedSettingsIntact() throws {
        let avAudioSession = AVAudioSession.sharedInstance()
        let rtcAudioSession = RTCAudioSession.sharedInstance()

        // Simulate app-owned audio settings, as if the host app had configured them.
        try avAudioSession.setActive(true)
        rtcAudioSession.isAudioEnabled = false
        try avAudioSession.setPreferredSampleRate(48_000)
        try avAudioSession.setPreferredIOBufferDuration(0.1)
        defer {
            // Restore the SDK defaults used by the audio recovery for later tests.
            try? avAudioSession.setPreferredSampleRate(16_000)
            try? avAudioSession.setPreferredIOBufferDuration(0.02)
        }

        var reportedCompletions: [Bool] = []
        let completionExpectation = expectation(description: "audio reset completion reported after teardown")
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: nil
        ) { notification in
            let restoreSpeakerphone = notification.userInfo?["restoreSpeakerphone"] as? Bool
            reportedCompletions.append(restoreSpeakerphone ?? false)
            completionExpectation.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Attach peers skip the SDK audio configuration at init, so the settings below
        // are fully app-owned for the duration of the test.
        self.peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true)

        // Queue the audio-reset recovery sequence and tear the call down before it runs.
        self.peer?.resetAudioDeviceModule()
        self.peer?.dispose()

        wait(for: [completionExpectation], timeout: 3)
        XCTAssertEqual(reportedCompletions.count, 1,
                       "exactly one completion must be reported when a sequence is aborted by teardown")

        // The queued recovery steps must not overwrite app-owned settings after teardown.
        XCTAssertFalse(rtcAudioSession.isAudioEnabled,
                       "teardown must not let queued recovery change the app-owned audio device state")
        XCTAssertEqual(avAudioSession.preferredSampleRate, 48_000,
                       "teardown must not let queued recovery overwrite the app-owned sample rate")
        XCTAssertEqual(avAudioSession.preferredIOBufferDuration, 0.1, accuracy: 0.001,
                       "teardown must not let queued recovery overwrite the app-owned buffer duration")
    }

    /// An audio-reset sequence must always report its completion to `TxClient`, even when
    /// speaker-state preservation is disabled, so audio-route monitoring is never left off.
    func testAudioResetWithoutSpeakerPreservationStillReportsCompletion() throws {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.useManualAudio = true
        rtcAudioSession.isAudioEnabled = false
        defer {
            rtcAudioSession.useManualAudio = true
            rtcAudioSession.isAudioEnabled = false
        }

        var reportedCompletions: [Bool] = []
        let completionExpectation = expectation(description: "audio reset completion reported for a sequence without speaker preservation")
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: nil
        ) { notification in
            let restoreSpeakerphone = notification.userInfo?["restoreSpeakerphone"] as? Bool
            reportedCompletions.append(restoreSpeakerphone ?? false)
            completionExpectation.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        self.peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        self.peer?.resetAudioDeviceModule(preserveSpeakerState: false)

        wait(for: [completionExpectation], timeout: 5)
        XCTAssertEqual(reportedCompletions, [false],
                       "the sequence must report that the speaker was not preserved instead of skipping the completion")
    }
}
