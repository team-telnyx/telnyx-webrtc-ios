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

/// Regression tests for VSDK-1262: the SDK must expose a supported opt-out of its
/// automatic audio-session management so an app that owns the audio session (for
/// example an app driving its own `CXProvider`) is not overruled at call setup or
/// during audio recovery.
///
/// The opt-out is exercised through the Objective-C runtime (`responds(to:)`,
/// `setValue(_:forKey:)` on `Peer`, which is an `NSObject` subclass) and through
/// `Mirror` on `TxConfig`, so this suite still compiles — and fails with an
/// assertion — against SDK builds that predate the option.
final class AudioSessionManagementTests: XCTestCase {

    /// Objective-C setter selector that flips a peer to app-managed audio.
    private static let appManagedAudioSessionSetter = NSSelectorFromString("setAppManagedAudioSession:")
    private static let appManagedAudioSessionKey = "appManagedAudioSession"

    /// Reads `TxConfig`'s audio-session ownership knob without compile-time coupling.
    private static func audioSessionManagementChild(of config: TxConfig) -> Mirror.Child? {
        Mirror(reflecting: config).children.first { $0.label == "audioSessionManagement" }
    }

    /// `true` when the SDK supports app-managed audio (VSDK-1262). Flips the peer.
    @discardableResult
    private static func enableAppManagedAudioSession(on peer: Peer) -> Bool {
        guard peer.responds(to: appManagedAudioSessionSetter) else { return false }
        peer.setValue(true, forKey: appManagedAudioSessionKey)
        return (peer.value(forKey: appManagedAudioSessionKey) as? NSNumber)?.boolValue ?? false
    }

    /// Runs the current run loop until `condition` holds or the deadline passes.
    @discardableResult
    private static func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        return true
    }

    /// Runs the current run loop for `interval` seconds.
    private static func wait(_ interval: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(interval))
    }

    /// Best-effort deactivation so later category writes cannot fail while a previous
    /// test left the shared session active.
    private static func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: - The opt-out exists (fails on SDK builds before VSDK-1262)

    /// Both credential and token configurations must expose a backward-compatible
    /// SDK-managed/app-managed choice, defaulting to the SDK-managed behaviour.
    func testTxConfigExposesAudioSessionManagementChoiceOnBothAuthPaths() {
        let configurations: [(label: String, config: TxConfig)] = [
            (label: "credential", config: TxConfig(sipUser: TestConstants.sipUser, password: TestConstants.sipPassword)),
            (label: "token", config: TxConfig(token: TestConstants.token)),
        ]

        for entry in configurations {
            let knob = Self.audioSessionManagementChild(of: entry.config)
            XCTAssertNotNil(knob,
                            "VSDK-1262: TxConfig (\(entry.label)) must expose the audio-session management choice")
            guard let knob = knob else { continue }

            XCTAssertEqual(String(describing: type(of: knob.value)),
                           "AudioSessionManagement",
                           "VSDK-1262: the choice must be expressed with `AudioSessionManagement`")
            XCTAssertEqual(String(describing: knob.value),
                           "sdkManaged",
                           "VSDK-1262: the choice must default to the SDK-managed behaviour on the \(entry.label) configuration")
        }
    }

    // MARK: - Default (SDK-managed) behaviour is retained

    /// A non-attach peer still configures the shared audio session for calls, as in
    /// previous releases: manual audio on, WebRTC audio disabled until CallKit or the
    /// app enables it, and the SDK call category/mode/options/buffer.
    func testSdkManagedPeerConfiguresTheAudioSessionAtCallSetup() {
        Self.deactivateAudioSession()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let avAudioSession = AVAudioSession.sharedInstance()

        // Wait for the whole SDK call-setup configuration, not just the manual-audio flag,
        // so the session cannot be rewritten after the assertions below.
        XCTAssertTrue(Self.waitUntil(5) {
            rtcAudioSession.useManualAudio
                && !rtcAudioSession.isAudioEnabled
                && avAudioSession.category == .playAndRecord
                && avAudioSession.mode == .voiceChat
                && abs(avAudioSession.preferredIOBufferDuration - 0.01) < 0.005
        }, "SDK-managed peer setup must configure manual audio")
        XCTAssertEqual(avAudioSession.category, .playAndRecord)
        XCTAssertEqual(avAudioSession.mode, .voiceChat)
        XCTAssertTrue(avAudioSession.categoryOptions.contains(.allowBluetoothA2DP))
        XCTAssertEqual(avAudioSession.preferredIOBufferDuration, 0.01, accuracy: 0.005)
    }

    /// Attach calls (reconnect) never reconfigure the audio session — the app's
    /// settings must survive a reattach.
    func testAttachPeerDoesNotReconfigureTheAudioSession() throws {
        let avAudioSession = AVAudioSession.sharedInstance()
        Self.deactivateAudioSession()

        // The app owns the session state before the reattach.
        try avAudioSession.setCategory(.playback, mode: .default, options: [])
        RTCAudioSession.sharedInstance().useManualAudio = false
        try avAudioSession.setPreferredIOBufferDuration(0.05)
        let appBufferDuration = avAudioSession.preferredIOBufferDuration

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true)
        defer { peer.dispose() }

        Self.wait(0.5)

        XCTAssertEqual(avAudioSession.category, .playback)
        XCTAssertEqual(avAudioSession.mode, .default)
        XCTAssertFalse(RTCAudioSession.sharedInstance().useManualAudio)
        XCTAssertEqual(avAudioSession.preferredIOBufferDuration, appBufferDuration, accuracy: 0.0001)
    }

    // MARK: - App-managed audio at call setup and recovery

    /// With app-managed audio, peer setup must not write category, mode, options,
    /// buffer or the WebRTC manual-audio state.
    func testAppManagedPeerLeavesTheAudioSessionAloneAtCallSetup() throws {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true)
        defer { peer.dispose() }

        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let avAudioSession = AVAudioSession.sharedInstance()
        Self.deactivateAudioSession()

        // The app owns the session: it applies its own call configuration.
        try avAudioSession.setCategory(.playback, mode: .default, options: [])
        rtcAudioSession.useManualAudio = false
        rtcAudioSession.isAudioEnabled = false
        try avAudioSession.setPreferredIOBufferDuration(0.05)
        let appBufferDuration = avAudioSession.preferredIOBufferDuration

        guard Self.enableAppManagedAudioSession(on: peer) else {
            XCTFail("VSDK-1262: the SDK must support app-managed audio session ownership")
            return
        }

        // Reaching the call-setup configuration in app-managed mode must be a no-op.
        peer.configureAudioSession()

        XCTAssertEqual(avAudioSession.category, .playback)
        XCTAssertEqual(avAudioSession.mode, .default)
        XCTAssertEqual(avAudioSession.preferredIOBufferDuration, appBufferDuration, accuracy: 0.0001)
        XCTAssertFalse(rtcAudioSession.useManualAudio, "the SDK must not force manual audio when the app owns the session")
        XCTAssertFalse(rtcAudioSession.isAudioEnabled)
    }

    /// With app-managed audio, audio-device recovery must not reconfigure the session
    /// or run SDK-driven activation cycles.
    func testAppManagedAudioRecoveryLeavesTheAudioSessionAlone() throws {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true)
        defer { peer.dispose() }

        guard Self.enableAppManagedAudioSession(on: peer) else {
            XCTFail("VSDK-1262: the SDK must support app-managed audio session ownership")
            return
        }

        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let avAudioSession = AVAudioSession.sharedInstance()
        Self.deactivateAudioSession()

        // The app owns the session; CallKit deactivated audio before the recovery.
        rtcAudioSession.isAudioEnabled = false
        try avAudioSession.setPreferredIOBufferDuration(0.05)
        try avAudioSession.setPreferredSampleRate(44_100)
        let appBufferDuration = avAudioSession.preferredIOBufferDuration
        let appSampleRate = avAudioSession.preferredSampleRate

        peer.resetAudioDeviceModule()

        // The SDK-driven RTCAudioSession reset would fire within ~1.5s when SDK-managed.
        Self.wait(2.0)

        XCTAssertEqual(rtcAudioSession.isAudioEnabled, false,
                       "app-managed recovery must not re-enable WebRTC audio")
        XCTAssertEqual(avAudioSession.preferredIOBufferDuration, appBufferDuration, accuracy: 0.0001,
                       "app-managed recovery must not rewrite the buffer")
        XCTAssertEqual(avAudioSession.preferredSampleRate, appSampleRate, accuracy: 1,
                       "app-managed recovery must not rewrite the sample rate")
    }

    // MARK: - Recovery queued before a policy change / teardown

    /// A recovery queued before the call is torn down must not run its activation
    /// cycles afterwards.
    func testRecoveryQueuedBeforeTeardownDoesNotReconfigureTheAudioSession() throws {
        Self.deactivateAudioSession()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let avAudioSession = AVAudioSession.sharedInstance()

        // Let the SDK-managed call setup finish completely before the app takes over, so
        // the SDK cannot overwrite the app-owned values written below.
        XCTAssertTrue(Self.waitUntil(5) {
            rtcAudioSession.useManualAudio
                && !rtcAudioSession.isAudioEnabled
                && avAudioSession.category == .playAndRecord
                && abs(avAudioSession.preferredIOBufferDuration - 0.01) < 0.005
        })

        // The app owns the session state from here on (e.g. CallKit deactivated).
        rtcAudioSession.isAudioEnabled = false
        try avAudioSession.setPreferredSampleRate(44_100)
        try avAudioSession.setPreferredIOBufferDuration(0.05)
        let appBufferDuration = avAudioSession.preferredIOBufferDuration
        let appSampleRate = avAudioSession.preferredSampleRate

        // Queue the audio recovery, then tear the peer down before it fires.
        peer.resetAudioDeviceModule()
        peer.dispose()

        // The queued RTCAudioSession reset attempts would all fire within ~1.5s.
        Self.wait(2.0)

        XCTAssertEqual(rtcAudioSession.isAudioEnabled, false,
                       "VSDK-1262: recovery queued before teardown must not re-activate the audio session")
        XCTAssertEqual(avAudioSession.preferredSampleRate, appSampleRate, accuracy: 1,
                       "VSDK-1262: recovery queued before teardown must not rewrite the sample rate")
        XCTAssertEqual(avAudioSession.preferredIOBufferDuration, appBufferDuration, accuracy: 0.0001,
                       "VSDK-1262: recovery queued before teardown must not rewrite the buffer")
    }

    /// A recovery queued before the audio policy changed must honour app-managed audio
    /// when the queued cycles fire.
    func testRecoveryQueuedBeforePolicyChangeHonorsTheAppManagedPolicy() throws {
        Self.deactivateAudioSession()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let avAudioSession = AVAudioSession.sharedInstance()

        // Let the SDK-managed call setup finish completely before queuing the recovery,
        // so no SDK configuration write races with the policy change below.
        XCTAssertTrue(Self.waitUntil(5) {
            rtcAudioSession.useManualAudio
                && !rtcAudioSession.isAudioEnabled
                && avAudioSession.category == .playAndRecord
                && abs(avAudioSession.preferredIOBufferDuration - 0.01) < 0.005
        })

        // Queue the recovery while the SDK still manages the session...
        peer.resetAudioDeviceModule()

        // ...then hand the session to the app before the queued cycles fire.
        guard Self.enableAppManagedAudioSession(on: peer) else {
            XCTFail("VSDK-1262: the SDK must support app-managed audio session ownership")
            return
        }
        rtcAudioSession.isAudioEnabled = false

        // The queued RTCAudioSession reset attempts would all fire within ~1.5s.
        Self.wait(2.0)

        XCTAssertEqual(rtcAudioSession.isAudioEnabled, false,
                       "VSDK-1262: recovery queued before the policy change must honour app-managed audio")
    }

    // MARK: - SDK-managed recovery contract is retained

    /// When the SDK manages the session, audio recovery still resets the RTCAudioSession
    /// buffers and re-activates the session, exactly as in previous releases.
    func testSdkManagedRecoveryStillRunsItsActivationCycles() throws {
        Self.deactivateAudioSession()

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let avAudioSession = AVAudioSession.sharedInstance()

        XCTAssertTrue(Self.waitUntil(5) { rtcAudioSession.useManualAudio })

        // Simulate an app-side session state that the SDK-managed recovery must correct.
        try avAudioSession.setPreferredSampleRate(44_100)
        let sampleRateBeforeReset = avAudioSession.preferredSampleRate

        peer.resetAudioDeviceModule()

        XCTAssertTrue(Self.waitUntil(8) { abs(avAudioSession.preferredSampleRate - sampleRateBeforeReset) > 1 },
                      "SDK-managed recovery must reset the audio session buffers")
        XCTAssertTrue(Self.waitUntil(2) { rtcAudioSession.isAudioEnabled },
                      "SDK-managed recovery must re-activate the audio session")
    }

    // MARK: - App-invoked helper contracts

    /// `enableAudioSession(audioSession:)` / `disableAudioSession(audioSession:)` stay
    /// app-invoked CallKit forwarders: the app may configure the session and the SDK
    /// applies its CallKit options on activation and resets the session on deactivation.
    func testCallKitAudioHelpersKeepTheirDocumentedContract() throws {
        let client = TxClient()
        defer { client.resetAudioConfiguration() }

        let avAudioSession = AVAudioSession.sharedInstance()
        Self.deactivateAudioSession()
        try avAudioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [])

        // CallKit `didActivate` forwarding path.
        client.enableAudioSession(audioSession: avAudioSession)
        XCTAssertTrue(avAudioSession.categoryOptions.contains(.allowBluetoothA2DP),
                      "activation must keep the CallKit speaker options (GH #377)")

        // CallKit `didDeactivate` forwarding path.
        Self.deactivateAudioSession()
        client.disableAudioSession(audioSession: avAudioSession)
        XCTAssertEqual(avAudioSession.category, .playback,
                       "deactivation must reset the SDK call category")
    }

    /// `setSpeaker()` / `setEarpiece()` remain app-invoked route overrides.
    func testSpeakerHelpersRemainAppInvoked() throws {
        let client = TxClient()
        let avAudioSession = AVAudioSession.sharedInstance()
        Self.deactivateAudioSession()
        try avAudioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothA2DP])

        client.setSpeaker()
        XCTAssertTrue(client.isSpeakerEnabled)

        client.setEarpiece()
        XCTAssertFalse(client.isSpeakerEnabled)
    }
}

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
