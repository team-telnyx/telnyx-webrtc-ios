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

/// VSDK-1262: the SDK automatically configures the shared audio session when each
/// non-attach peer connection is created and reconfigures/reactivates it during
/// audio recovery. The SDK-managed behavior must keep working by default, attach
/// peer setup must keep leaving the session to the app, and queued recovery work
/// must stop once the call is torn down.
final class AudioSessionManagementPeerTests: XCTestCase {

    private var initialManualAudio: Bool = false
    private var initialAudioEnabled: Bool = false

    override func setUp() {
        super.setUp()
        let session = RTCAudioSession.sharedInstance()
        initialManualAudio = session.useManualAudio
        initialAudioEnabled = session.isAudioEnabled
    }

    override func tearDown() {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        session.useManualAudio = initialManualAudio
        session.isAudioEnabled = initialAudioEnabled
        session.unlockForConfiguration()
        super.tearDown()
    }

    /// Runs the main run loop while waiting for the asynchronous peer audio setup.
    private func waitUntilAudioSetupSettled(_ condition: () -> Bool, timeout: TimeInterval = 5.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    /// Non-attach peers gate WebRTC audio behind manual-audio control so CallKit
    /// activation (the app calling `enableAudioSession`) is what starts it.
    func testSdkManagedPeerSetupConfiguresSharedAudioSession() {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        session.useManualAudio = false
        session.isAudioEnabled = false
        session.unlockForConfiguration()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        waitUntilAudioSetupSettled { session.useManualAudio && !session.isAudioEnabled }

        XCTAssertTrue(session.useManualAudio, "SDK-managed peer setup must defer audio activation to CallKit")
        XCTAssertFalse(session.isAudioEnabled, "SDK-managed peer setup must start with audio disabled")
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)
    }

    /// Attach/reconnect peers are not configured by the SDK at all: the session the
    /// app configured before the reattach must survive.
    func testAttachPeerSetupDoesNotConfigureSharedAudioSession() {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        session.useManualAudio = false
        session.unlockForConfiguration()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true)
        defer { peer.dispose() }

        // Give the audio queue ample time to run any (unexpected) configuration.
        waitUntilAudioSetupSettled({ session.useManualAudio }, timeout: 1.0)

        XCTAssertFalse(session.useManualAudio, "Attach peer setup must leave the shared audio session to the app")
    }

    /// Reproduction for VSDK-1262: audio recovery schedules its mute/unmute steps and
    /// session resets on the run loop, so a reset queued right before a teardown used
    /// to keep running and reactivate the shared audio session after the call ended.
    func testQueuedAudioRecoveryStopsAfterCallTeardown() {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        session.useManualAudio = false
        session.isAudioEnabled = false
        session.unlockForConfiguration()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        waitUntilAudioSetupSettled { session.useManualAudio && !session.isAudioEnabled }
        XCTAssertTrue(session.useManualAudio)
        XCTAssertFalse(session.isAudioEnabled)

        guard let track = peer.localStream?.audioTracks.first else {
            return XCTFail("Expected a local audio track")
        }
        XCTAssertTrue(track.isEnabled)

        // Start an audio recovery reset and tear the call down right away: the queued
        // steps must stop instead of re-enabling audio behind the app's back.
        peer.resetAudioDeviceModule()
        peer.dispose()

        let recoveryWindow = expectation(description: "recovery window elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            recoveryWindow.fulfill()
        }
        wait(for: [recoveryWindow], timeout: 4.0)

        XCTAssertFalse(track.isEnabled,
                       "Queued recovery steps must not re-enable the audio track after disposal")
        XCTAssertFalse(session.isAudioEnabled,
                       "Queued recovery must not re-enable the shared audio session after disposal")
    }
}
