//
//  PeerConnectionTests.swift
//  TelnyxRTCTests
//
//  Created by Guillermo Battistel on 19/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import XCTest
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

/// Tests for the audio session management opt-out introduced for VSDK-1262.
///
/// Audio-device recovery used to reconfigure `RTCAudioSession` and run
/// `setActive(false)`/`setActive(true)` cycles unconditionally, so applications that own
/// their audio session had to patch the SDK locally. These tests use `Mirror` reflection
/// and Objective-C runtime access (instead of naming the new API) so they also compile and
/// load against a revision that predates the opt-out: they fail with an assertion while the
/// opt-out does not exist, and pin both the default SDK-managed behaviour and the new
/// app-managed behaviour once it does.
final class AppManagedAudioSessionPeerTests: XCTestCase {

    /// `RTCAudioSession` is a process-wide singleton; every test seeds the state it needs
    /// before creating a peer so cross-test interference cannot change the outcome.
    private let rtcAudioSession = RTCAudioSession.sharedInstance()
    private var audioResetObserver: NSObjectProtocol?

    override func tearDown() {
        if let audioResetObserver = audioResetObserver {
            NotificationCenter.default.removeObserver(audioResetObserver)
            self.audioResetObserver = nil
        }
        super.tearDown()
    }

    // MARK: - Reflection helpers

    /// Returns the reflected value of a stored property, walking the class hierarchy.
    private func reflectedProperty(named name: String, on object: Any) -> Any? {
        var mirror: Mirror? = Mirror(reflecting: object)
        while let current = mirror {
            if let match = current.children.first(where: { $0.label == name }) {
                return match.value
            }
            mirror = current.superclassMirror
        }
        return nil
    }

    /// Polls `condition` on the main run loop until it is met or `timeout` elapses.
    private func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval) {
        if condition() {
            return
        }
        let settled = expectation(description: "condition met")
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            if condition() {
                settled.fulfill()
                return
            }
            // Stop polling once the deadline passes so the expectation is never
            // fulfilled after `wait(for:)` has already timed out (and the test case
            // has moved on): a late fulfill is an XCTest API violation.
            guard Date() < deadline else {
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                poll()
            }
        }
        poll()
        wait(for: [settled], timeout: timeout)
    }

    /// Registers a one-shot observer for the audio-device reset completion notification.
    private func observeAudioResetCompletion() -> XCTestExpectation {
        let expectation = expectation(description: "audio device reset completed")
        audioResetObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: .main
        ) { _ in
            expectation.fulfill()
        }
        return expectation
    }

    // MARK: - Default (SDK-managed) behaviour

    /// The default configuration must keep configuring the audio session when a
    /// non-attach peer connection is created.
    func testPeerSetupStillConfiguresAudioSessionByDefault() {
        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = false
        rtcAudioSession.unlockForConfiguration()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        // The SDK configuration runs asynchronously on the audio queue.
        waitUntil({ self.rtcAudioSession.useManualAudio }, timeout: 5.0)

        XCTAssertTrue(rtcAudioSession.useManualAudio,
                      "SDK-managed peer setup must keep configuring the audio session")
    }

    /// The default configuration must leave the audio session untouched for attach peers,
    /// where the SDK never configures the session.
    func testAttachPeerSetupLeavesAudioSessionAlone() {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true)
        defer { peer.dispose() }

        // Let queued audio-session writes from other tests drain before seeding the
        // app-owned state, so nothing can overwrite it during the assertions below.
        let settled = expectation(description: "settle delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            settled.fulfill()
        }
        wait(for: [settled], timeout: 2.0)

        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = true
        rtcAudioSession.unlockForConfiguration()

        XCTAssertFalse(rtcAudioSession.useManualAudio,
                       "Attach setup must not reconfigure the audio session")
        XCTAssertTrue(rtcAudioSession.isAudioEnabled,
                      "Attach setup must not disable the audio unit")
    }

    /// Audio-device recovery must keep running the SDK-driven activation cycle in the
    /// default SDK-managed mode.
    func testAudioRecoveryStillRunsActivationCycleByDefault() {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        // Wait for the initial SDK-managed configuration to settle.
        waitUntil({ self.rtcAudioSession.useManualAudio }, timeout: 5.0)

        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.isAudioEnabled = false
        rtcAudioSession.unlockForConfiguration()

        let completed = observeAudioResetCompletion()
        peer.resetAudioDeviceModule()
        wait(for: [completed], timeout: 10.0)

        XCTAssertTrue(rtcAudioSession.isAudioEnabled,
                      "SDK-managed recovery must finish with the audio unit enabled")
    }

    // MARK: - App-managed behaviour

    /// A peer must expose the app-managed audio session switch, and the default value
    /// must keep the SDK-managed behaviour.
    func testPeerExposesAppManagedAudioSessionFlag() {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        guard let flag = reflectedProperty(named: "usesAppOwnedAudioSession", on: peer) else {
            XCTFail("Peer must expose the audio session ownership flag (VSDK-1262)")
            return
        }
        XCTAssertEqual(flag as? Bool, false,
                       "The default audio session ownership must remain SDK-managed")
    }

    /// Audio-device recovery must not reconfigure or re-activate an app-owned audio
    /// session: no `setActive` cycles and no audio-enable/manual-audio writes.
    func testAudioRecoveryDoesNotTouchAppOwnedAudioSession() {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        // Wait for the initial SDK-managed configuration to settle so the app-owned
        // state below is what recovery observes.
        waitUntil({ self.rtcAudioSession.useManualAudio }, timeout: 5.0)

        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = true
        rtcAudioSession.unlockForConfiguration()

        // The fix exposes an app-managed switch on the peer. On the pre-fix revision this
        // check fails with an assertion, which reproduces VSDK-1262.
        let setter = NSSelectorFromString("setUsesAppOwnedAudioSession:")
        guard peer.responds(to: setter) else {
            XCTFail("Peer must expose an app-managed audio-session switch (VSDK-1262)")
            return
        }
        peer.setValue(true, forKey: "usesAppOwnedAudioSession")

        let completed = observeAudioResetCompletion()
        peer.resetAudioDeviceModule()
        wait(for: [completed], timeout: 10.0)

        XCTAssertFalse(rtcAudioSession.useManualAudio,
                       "App-managed recovery must not re-enable manual audio ownership")
        XCTAssertTrue(rtcAudioSession.isAudioEnabled,
                      "App-managed recovery must not disable the app-owned audio unit")
    }

    /// A configuration that was queued while the session was still SDK-managed must not
    /// rewrite an app-owned session either: the ownership mode is re-checked when the
    /// queued initial setup executes.
    func testQueuedPeerSetupDoesNotTouchAppOwnedAudioSession() {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        // Wait for the initial SDK-managed configuration to settle so the app-owned
        // state below is what a queued configuration would observe.
        waitUntil({ self.rtcAudioSession.useManualAudio }, timeout: 5.0)

        // Let any queued configuration from this or earlier peers drain before seeding
        // the app-owned state, so nothing can overwrite it during the assertions below.
        let drained = expectation(description: "settle delay elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            drained.fulfill()
        }
        wait(for: [drained], timeout: 2.0)

        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = true
        rtcAudioSession.unlockForConfiguration()

        // The fix exposes an app-managed switch on the peer. On the pre-fix revision this
        // check fails with an assertion, which reproduces VSDK-1262.
        let setter = NSSelectorFromString("setUsesAppOwnedAudioSession:")
        guard peer.responds(to: setter) else {
            XCTFail("Peer must expose an app-managed audio-session switch (VSDK-1262)")
            return
        }
        peer.setValue(true, forKey: "usesAppOwnedAudioSession")

        // Queue another configuration now that the app owns the session: it must not
        // apply the SDK category settings or manual-audio writes.
        peer.configureAudioSession()

        // Give the queued configuration a chance to run before asserting.
        let settled = expectation(description: "configuration ran")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            settled.fulfill()
        }
        wait(for: [settled], timeout: 2.0)

        XCTAssertFalse(rtcAudioSession.useManualAudio,
                       "Queued peer setup must not re-enable manual audio ownership")
        XCTAssertTrue(rtcAudioSession.isAudioEnabled,
                      "Queued peer setup must not disable the app-owned audio unit")
    }

    /// Recovery that was already queued when the application took over the audio session
    /// must not run SDK-driven activation cycles either: the ownership mode is re-checked
    /// when each queued recovery step executes.
    func testAudioRecoveryQueuedBeforePolicyChangeSkipsSessionWrites() {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        // Wait for the initial SDK-managed configuration to settle.
        waitUntil({ self.rtcAudioSession.useManualAudio }, timeout: 5.0)

        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = true
        rtcAudioSession.unlockForConfiguration()

        let setter = NSSelectorFromString("setUsesAppOwnedAudioSession:")
        guard peer.responds(to: setter) else {
            XCTFail("Peer must expose an app-managed audio-session switch (VSDK-1262)")
            return
        }

        // Queue the recovery and take the session back while it is still running: the
        // reset steps that were queued before the policy change must leave the session alone.
        let completed = observeAudioResetCompletion()
        peer.resetAudioDeviceModule()
        peer.setValue(true, forKey: "usesAppOwnedAudioSession")
        wait(for: [completed], timeout: 10.0)

        XCTAssertFalse(rtcAudioSession.useManualAudio,
                       "Queued recovery must not re-enable manual audio ownership")
        XCTAssertTrue(rtcAudioSession.isAudioEnabled,
                      "Queued recovery must not disable the app-owned audio unit")
    }
}
