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

/// Regression coverage for VSDK-1262: the audio-session recovery handshake between
/// `Peer` and `TxClient` must never be abandoned.
///
/// `Peer.resetAudioDeviceModule` posts `acmResetStarted`, which makes `TxClient` ignore
/// audio route changes until `acmResetCompleted` arrives. The completion was only posted
/// when the whole queued sequence (mute/unmute steps plus the three `RTCAudioSession`
/// reset attempts) ran to completion, so a call torn down mid-recovery left
/// `TxClient.isACMResetInProgress` stuck and every later audio route change on that
/// client was silently ignored. The SDK now completes the handshake when the call is
/// torn down, carrying the speaker state captured when the reset started.
final class AudioSessionRecoveryTeardownTests: XCTestCase {

    func testDisposingPeerDuringQueuedAudioRecoveryCompletesHandshakeWithCapturedSpeakerState() {
        let client = TxClient()
        defer { client.delegate = nil }

        let handshake = expectation(description: "acmResetCompleted posted after dispose")
        var restoreSpeakerphone: Bool?
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: nil
        ) { notification in
            restoreSpeakerphone = notification.userInfo?["restoreSpeakerphone"] as? Bool
            handshake.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Release the peer while recovery steps are still queued, exactly like a call
        // object that is dropped right after `Call.endCall()` disposed its peer.
        var peer: Peer? = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        peer?.resetAudioDeviceModule(preserveSpeakerState: true, forceSpeakerState: true)
        peer?.dispose()
        peer = nil

        wait(for: [handshake], timeout: 5.0)
        XCTAssertEqual(restoreSpeakerphone, true,
                       "the completion must carry the speaker state captured when the reset started")

        // With the handshake completed, audio route changes must be processed again.
        guard AVAudioSession.sharedInstance().currentRoute.outputs.first != nil else { return }
        let routed = expectation(description: "audio route change is processed again")
        let routeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.audioRouteChanged),
            object: nil,
            queue: nil
        ) { _ in
            routed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(routeObserver) }

        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.override.rawValue
            ]
        )

        wait(for: [routed], timeout: 2.0)
    }

    /// The audio-session recovery keeps notifying `TxClient` when it runs to completion
    /// in the default (SDK-managed) mode.
    func testCompletedAudioRecoveryNotifiesCapturedSpeakerState() {
        let completed = expectation(description: "acmResetCompleted posted after the sequence")
        var restoreSpeakerphone: Bool?
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: nil
        ) { notification in
            restoreSpeakerphone = notification.userInfo?["restoreSpeakerphone"] as? Bool
            completed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        peer.resetAudioDeviceModule(preserveSpeakerState: true, forceSpeakerState: true)

        wait(for: [completed], timeout: 10.0)
        XCTAssertEqual(restoreSpeakerphone, true,
                       "a completed recovery must carry the speaker state captured when it started")
    }
}
