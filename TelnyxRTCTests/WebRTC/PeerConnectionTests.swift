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

/// VSDK-1262: the SDK must support an app-managed audio session mode where it
/// never writes the `AVAudioSession` (category, mode, options, activation
/// state) at call setup or during audio-device recovery, while the default
/// SDK-managed mode keeps the historical behavior.
///
/// These tests are deliberately written against the pre-existing API surface:
/// CI runs them on the base commit before the fix, where the new configuration
/// symbol does not exist yet, so they must not reference it at compile time.
/// The policy is therefore probed and applied at runtime (key-value coding and
/// runtime reflection), which makes every test fail with a clear assertion
/// while the opt-out is missing.
final class AudioSessionManagementPeerTests: XCTestCase {

    private static let usesAppOwnedAudioSessionKey = "usesAppOwnedAudioSession"
    private static let setUsesAppOwnedAudioSessionSelector =
        NSSelectorFromString("setUsesAppOwnedAudioSession:")

    private var rtcAudioSession: RTCAudioSession!
    private var avAudioSession: AVAudioSession!
    private var originalCategory: AVAudioSession.Category!
    private var originalMode: AVAudioSession.Mode!
    private var originalCategoryOptions: AVAudioSession.CategoryOptions!
    private var originalUseManualAudio: Bool!
    private var originalIsAudioEnabled: Bool!
    private var peers: [Peer] = []

    private var acmResetStartedCount = 0
    private var acmResetCompletedCount = 0
    private var acmResetCompletedUserInfo: [AnyHashable: Any]?
    private var acmResetCompletedExpectation: XCTestExpectation?
    private var acmResetCompletedNotificationHandled = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        rtcAudioSession = RTCAudioSession.sharedInstance()
        avAudioSession = AVAudioSession.sharedInstance()
        originalCategory = avAudioSession.category
        originalMode = avAudioSession.mode
        originalCategoryOptions = avAudioSession.categoryOptions
        originalUseManualAudio = rtcAudioSession.useManualAudio
        originalIsAudioEnabled = rtcAudioSession.isAudioEnabled

        acmResetStartedCount = 0
        acmResetCompletedCount = 0
        acmResetCompletedUserInfo = nil
        acmResetCompletedExpectation = nil
        acmResetCompletedNotificationHandled = false

        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleAcmResetStarted),
                                               name: NSNotification.Name(InternalConfig.NotificationNames.acmResetStarted),
                                               object: nil)
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleAcmResetCompleted),
                                               name: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
                                               object: nil)
    }

    override func tearDownWithError() throws {
        NotificationCenter.default.removeObserver(self,
                                                 name: NSNotification.Name(InternalConfig.NotificationNames.acmResetStarted),
                                                 object: nil)
        NotificationCenter.default.removeObserver(self,
                                                 name: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
                                                 object: nil)
        // The audio session is process-global: restore whatever the fixture saw
        // so neighboring tests are not affected by the recovery cycles.
        try? avAudioSession.setCategory(originalCategory, mode: originalMode, options: originalCategoryOptions)
        rtcAudioSession.useManualAudio = originalUseManualAudio
        rtcAudioSession.isAudioEnabled = originalIsAudioEnabled
        peers.forEach { $0.dispose() }
        peers.removeAll()
        try super.tearDownWithError()
    }

    // MARK: - ACM notification tracking

    @objc private func handleAcmResetStarted(_ notification: Notification) {
        acmResetStartedCount += 1
    }

    @objc private func handleAcmResetCompleted(_ notification: Notification) {
        acmResetCompletedCount += 1
        if acmResetCompletedUserInfo == nil {
            acmResetCompletedUserInfo = notification.userInfo
        }
        // Fulfill once: the SDK posts a single completion per recovery sequence,
        // but a late retry from an abandoned sequence must not crash the wait.
        if !acmResetCompletedNotificationHandled {
            acmResetCompletedNotificationHandled = true
            acmResetCompletedExpectation?.fulfill()
        }
    }

    // MARK: - Helpers (existing API only)

    /// Applies the app-managed policy at runtime. Returns `true` when the
    /// runtime knows the property, `false` (after a failing assertion) on the
    /// base commit where the opt-out does not exist yet.
    @discardableResult
    private func setAppOwnedAudioSession(_ peer: Peer, _ enabled: Bool) -> Bool {
        guard peer.responds(to: Self.setUsesAppOwnedAudioSessionSelector) else {
            XCTFail("Peer must expose the app-managed audio session policy (VSDK-1262)")
            return false
        }
        peer.setValue(NSNumber(value: enabled), forKey: Self.usesAppOwnedAudioSessionKey)
        return true
    }

    /// Reads the peer's audio-session ownership flag at runtime, or `nil`
    /// (after a failing assertion) on the base commit.
    private func appOwnedAudioSession(_ peer: Peer) -> Bool? {
        guard peer.responds(to: Self.setUsesAppOwnedAudioSessionSelector) else {
            XCTFail("Peer must expose the app-managed audio session policy (VSDK-1262)")
            return nil
        }
        return (peer.value(forKey: Self.usesAppOwnedAudioSessionKey) as? NSNumber)?.boolValue
    }

    /// Reads `audioSessionManagement` through the runtime and normalizes the
    /// enum case name, so the same sources compile on the base commit too.
    private func storedAudioSessionManagement(of instance: Any) -> String? {
        guard let value = Mirror(reflecting: instance)
            .children
            .first(where: { $0.label == "audioSessionManagement" })?.value else {
            return nil
        }
        let description = String(describing: value)
        if description.hasSuffix("sdkManaged") {
            return "sdkManaged"
        }
        if description.hasSuffix("appManaged") {
            return "appManaged"
        }
        return description
    }

    private func makePeer(isAttach: Bool) -> Peer {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: isAttach)
        peers.append(peer)
        return peer
    }

    // MARK: - Configuration surface

    /// Both authentication paths must expose the SDK/app-managed choice, and
    /// the default must keep the SDK-managed behavior.
    func testTxConfigExposesAudioSessionManagementForBothAuthPaths() {
        let configs = [
            TxConfig(sipUser: "sipUser", password: "password"),
            TxConfig(token: "token")
        ]
        for config in configs {
            XCTAssertEqual(storedAudioSessionManagement(of: config), "sdkManaged",
                           "TxConfig must expose audioSessionManagement and default to sdkManaged (VSDK-1262)")
        }
    }

    /// The policy must travel from the configuration surface down to the peer.
    func testCallExposesAudioSessionManagementDefault() {
        let client = TxClient()
        let call = Call(callId: UUID(), sessionId: "session", socket: Socket(), delegate: client, iceServers: [])
        XCTAssertEqual(storedAudioSessionManagement(of: call), "sdkManaged",
                       "Call must expose audioSessionManagement and default to sdkManaged (VSDK-1262)")
    }

    /// The peer must know which policy it was created with, so the wiring
    /// TxConfig -> TxClient -> Call -> Peer stays verifiable for both modes.
    func testPeerDefaultsToSdkManagedAudioSession() {
        let peer = makePeer(isAttach: true)
        XCTAssertEqual(appOwnedAudioSession(peer), false,
                       "Peer must default to the SDK-managed audio session (VSDK-1262)")
    }

    /// An app-managed peer must not touch the `AVAudioSession` at setup: the
    /// category, options and the RTCAudioSession audio-enable/manual-audio
    /// flags stay exactly as the application left them.
    func testAppManagedPeerLeavesSessionUntouchedAtSetup() {
        // `isAttach: true` keeps `init` from queueing the SDK-managed setup on
        // the audio queue: the test flips the policy before configuring
        // anything, which keeps the assertions deterministic.
        let peer = makePeer(isAttach: true)
        guard setAppOwnedAudioSession(peer, true) else { return }
        XCTAssertEqual(appOwnedAudioSession(peer), true)

        peer.configureAudioSession()

        XCTAssertEqual(avAudioSession.category, originalCategory,
                       "App-managed setup must not change the audio session category")
        XCTAssertEqual(avAudioSession.categoryOptions, originalCategoryOptions,
                       "App-managed setup must not change the audio session options")
        XCTAssertEqual(rtcAudioSession.useManualAudio, originalUseManualAudio,
                       "App-managed setup must not write the manual-audio flag")
        XCTAssertEqual(rtcAudioSession.isAudioEnabled, originalIsAudioEnabled,
                       "App-managed setup must not write the audio-enable flag")
    }

    /// An app-managed peer must not run SDK recovery cycles: no
    /// `acmResetStarted` is posted and the app-owned session is untouched.
    func testAppManagedPeerSkipsAudioDeviceRecovery() {
        let peer = makePeer(isAttach: true)
        guard setAppOwnedAudioSession(peer, true) else { return }

        peer.resetAudioDeviceModule()

        XCTAssertEqual(acmResetStartedCount, 0,
                       "App-managed recovery must not run SDK-driven cycles (VSDK-1262)")
        XCTAssertEqual(rtcAudioSession.isAudioEnabled, originalIsAudioEnabled,
                       "App-managed recovery must not write the audio-enable flag")
        XCTAssertEqual(avAudioSession.category, originalCategory,
                       "App-managed recovery must not change the audio session category")
    }

    /// Recovery queued before a policy change: the remaining queued steps must
    /// leave the app-owned session alone and still notify `TxClient`, so its
    /// `isACMResetInProgress` bookkeeping is released.
    ///
    /// On the base commit the policy cannot be changed yet, so the sequence
    /// keeps running the SDK-managed recovery: the test waits for it to finish
    /// (keeping the shared audio session settled for the next test) and the
    /// stale-session assertions then fail, which is the reproduction of the
    /// missing opt-out.
    func testPolicyChangeAfterQueuedRecoverySkipsSessionWritesAndNotifiesCompletion() {
        let peer = makePeer(isAttach: true)
        acmResetCompletedExpectation = expectation(description: "acm reset completed")

        peer.resetAudioDeviceModule()
        XCTAssertEqual(acmResetStartedCount, 1,
                       "SDK-managed recovery starts with a reset notification")

        // The application takes the audio session over while the recovery
        // steps are still queued on the main queue.
        setAppOwnedAudioSession(peer, true)

        wait(for: [acmResetCompletedExpectation!], timeout: 10)

        XCTAssertEqual(rtcAudioSession.isAudioEnabled, originalIsAudioEnabled,
                       "Abandoned recovery steps must not write the audio-enable flag")
        XCTAssertEqual(avAudioSession.category, originalCategory,
                       "Abandoned recovery steps must not change the audio session category")
        XCTAssertNotNil(acmResetCompletedUserInfo?["restoreSpeakerphone"] as? Bool,
                        "Completion must carry the restoreSpeakerphone flag")
        XCTAssertNotNil(acmResetCompletedUserInfo?["wasSpeakerActive"] as? Bool,
                        "Completion must carry the captured speaker state")
    }

    // MARK: - Default SDK-managed behavior

    /// The SDK-managed default keeps configuring the audio session at call
    /// setup, exactly as before the opt-out existed.
    func testSdkManagedPeerConfiguresSessionAtSetup() {
        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = false

        _ = makePeer(isAttach: false)

        // `configureAudioSession()` runs on the audio queue; give it a moment.
        sleep(1)
        XCTAssertTrue(rtcAudioSession.useManualAudio,
                      "SDK-managed setup must keep the manual-audio flag enabled")
        XCTAssertFalse(rtcAudioSession.isAudioEnabled,
                       "SDK-managed setup must keep the audio-enable flag disabled until CallKit activates")
    }

    /// A recovery sequence that is abandoned by teardown must still notify
    /// `TxClient`, so `isACMResetInProgress` never stays stuck and audio route
    /// monitoring keeps working after the call is gone.
    func testDisposedPeerStillNotifiesAcmResetCompletion() {
        let peer = makePeer(isAttach: true)
        acmResetCompletedExpectation = expectation(description: "acm reset completed")

        peer.resetAudioDeviceModule()
        peer.dispose()

        wait(for: [acmResetCompletedExpectation!], timeout: 10)
        XCTAssertGreaterThanOrEqual(acmResetCompletedCount, 1,
                                    "Disposed recovery must notify TxClient that the reset ended")
    }
}
