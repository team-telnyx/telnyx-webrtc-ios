//
//  TxClientRouteObserverTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import AVFoundation
import WebRTC
@testable import TelnyxRTC

/// Regression tests for GitHub issue #377: the CallKit speaker button does not stay in sync
/// with the audio route unless the session allows A2DP.
final class CallAudioCategoryOptionsTests: XCTestCase {

    func testCallOptionsIncludeTheOptionsCallKitSpeakerSyncNeeds() {
        XCTAssertEqual(Peer.callAudioCategoryOptions,
                       [.allowBluetoothA2DP, .duckOthers, .allowBluetooth, .mixWithOthers])
    }

    /// WebRTC reapplies its global configuration when its audio unit starts, so the global
    /// default must hold the same options as the session.
    func testCreatingTxClientSetsWebRTCDefaultOptions() {
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.categoryOptions = [.duckOthers]
        RTCAudioSessionConfiguration.setWebRTC(configuration)

        _ = TxClient()

        XCTAssertEqual(RTCAudioSessionConfiguration.webRTC().categoryOptions,
                       Peer.callAudioCategoryOptions)
    }

    /// `enableAudioSession` applies this inside `provider(_:didActivate:)`, so it must not
    /// remove the options from a session CallKit has just activated.
    func testAudioConfigurationAppliedOnActivationKeepsA2DP() {
        let client = TxClient()
        defer { client.resetAudioConfiguration() }

        client.setupCorrectAudioConfiguration()

        XCTAssertTrue(AVAudioSession.sharedInstance().categoryOptions.contains(.allowBluetoothA2DP))
    }
}

/// Tests for the audio session management opt-out introduced for VSDK-1262.
///
/// The SDK used to always configure and re-activate the shared audio session when a peer
/// connection was created and during audio/ICE recovery, so applications that own their
/// CallKit provider and audio routing had to reapply local patches after every SDK upgrade.
/// These tests reflect over `Mirror` (instead of naming the new API) so they also compile
/// and load against a revision that predates the opt-out: they fail with an assertion while
/// the opt-out does not exist, and pin the default SDK-managed behaviour once it does.
final class AppManagedAudioSessionConfigTests: XCTestCase {

    /// `RTCAudioSession` is a process-wide singleton; seed the state each test needs so
    /// cross-test interference cannot change the outcome.
    private let rtcAudioSession = RTCAudioSession.sharedInstance()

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

    // MARK: - Configuration surface (both authentication paths)

    /// The SIP credential configuration must expose the SDK-managed/app-managed choice.
    func testSipCredentialConfigurationExposesAudioSessionManagementMode() {
        let config = TxConfig(sipUser: "test_user", password: "test_password")

        guard let mode = reflectedProperty(named: "audioSessionManagement", on: config) else {
            XCTFail("TxConfig must expose an audio session management choice (VSDK-1262)")
            return
        }
        XCTAssertEqual(String(describing: mode),
                       "sdkManaged",
                       "The default audio session management mode must keep the SDK-managed behaviour")
    }

    /// The token configuration must expose the SDK-managed/app-managed choice too.
    func testTokenConfigurationExposesAudioSessionManagementMode() {
        let config = TxConfig(token: "test_token")

        guard let mode = reflectedProperty(named: "audioSessionManagement", on: config) else {
            XCTFail("TxConfig must expose an audio session management choice (VSDK-1262)")
            return
        }
        XCTAssertEqual(String(describing: mode),
                       "sdkManaged",
                       "The default audio session management mode must keep the SDK-managed behaviour")
    }

    // MARK: - Initial call setup plumbing

    /// A call created through the regular outbound flow must carry the audio session
    /// management mode into the peer connection setup.
    func testCallCarriesAudioSessionManagementMode() {
        let call = Call(callId: UUID(),
                        sessionId: "session-id",
                        socket: Socket(),
                        delegate: self,
                        iceServers: InternalConfig.default.prodWebRTCIceServers,
                        enableCallReports: false)

        guard let mode = reflectedProperty(named: "audioSessionManagement", on: call) else {
            XCTFail("Call must carry the audio session management mode (VSDK-1262)")
            return
        }
        XCTAssertEqual(String(describing: mode),
                       "sdkManaged",
                       "The default audio session management mode must keep the SDK-managed behaviour")
    }

    // MARK: - App-invoked CallKit helper contract (default SDK-managed mode)

    /// The CallKit helpers are app-invoked in both modes. In the default SDK-managed
    /// mode activation enables the WebRTC audio unit and deactivation disables it.
    /// In app-managed mode the same helpers must only forward CallKit state to WebRTC
    /// and never write the audio session - the application configures and activates it.
    func testCallKitAudioSessionHelpersKeepDefaultContract() {
        let client = TxClient()
        defer { client.resetAudioConfiguration() }

        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = true
        rtcAudioSession.isAudioEnabled = false
        rtcAudioSession.unlockForConfiguration()

        client.enableAudioSession(audioSession: AVAudioSession.sharedInstance())

        XCTAssertTrue(rtcAudioSession.isAudioEnabled,
                      "CallKit activation must enable the WebRTC audio unit in the default SDK-managed mode")

        client.disableAudioSession(audioSession: AVAudioSession.sharedInstance())

        XCTAssertFalse(rtcAudioSession.isAudioEnabled,
                       "CallKit deactivation must disable the WebRTC audio unit in the default SDK-managed mode")
    }
}

// MARK: - CallProtocol
extension AppManagedAudioSessionConfigTests: CallProtocol {
    func callStateUpdated(call: Call) {
        // No call state expectations in this suite.
    }
}

/// Regression tests for IOS-C26 / VSDK-337.
///
/// `TxClient.disconnect()` used to call
/// `NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, ...)`
/// without re-registering the observer on subsequent `connect()` calls. After a single
/// disconnect/reconnect cycle, audio route tracking (speaker state, Bluetooth headset
/// toggles, etc.) silently stopped working because the observer was gone.
///
/// The fix removes the `removeObserver` call from `disconnect()`; observer cleanup is
/// exclusively handled in `deinit`. These tests pin the new behavior so the regression
/// cannot reappear unnoticed.
final class TxClientRouteObserverTests: XCTestCase {

    private var txClient: TxClient!

    override func setUp() {
        super.setUp()
        txClient = TxClient()
    }

    override func tearDown() {
        txClient.delegate = nil
        // A pending main-queue block can retain a client beyond the test method. Remove
        // this fixture's observer explicitly so another test client cannot satisfy a
        // later notification expectation.
        NotificationCenter.default.removeObserver(
            txClient as Any,
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        txClient = nil
        super.tearDown()
    }

    /// Calling `disconnect()` repeatedly must be safe — the previous behavior
    /// double-removed observers from NotificationCenter, which is harmless but wasted
    /// work; the new behavior should also tolerate repeat calls without crashing or
    /// leaking observers.
    func testDisconnectIsIdempotent() {
        txClient.disconnect()
        XCTAssertNoThrow(txClient.disconnect(),
                         "Calling disconnect() twice must not throw (VSDK-337 regression)")
    }

    /// After `disconnect()`, a route change must still be observed and forwarded as an
    /// `audioRouteChanged` notification. This tests the registration itself rather than
    /// the private selector implementation.
    func testPostingRouteChangeNotificationAfterDisconnectIsObserved() throws {
        guard AVAudioSession.sharedInstance().currentRoute.outputs.first != nil else {
            throw XCTSkip("The current test audio route has no output port")
        }

        let expectation = expectation(description: "route change remains observed after disconnect")
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.audioRouteChanged),
            object: nil,
            queue: .main
        ) { _ in
            expectation.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        txClient.disconnect()

        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.override.rawValue
            ]
        )

        wait(for: [expectation], timeout: 1.0)
    }
}
