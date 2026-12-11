//
//  AppManagedAudioSessionTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import AVFoundation
import XCTest
import TelnyxWebRTC
@testable import TelnyxRTC

/// Tests for `TxConfig.audioSessionManagement` (VSDK-1262).
///
/// `AVAudioSession`, `RTCAudioSession` and WebRTC's global audio configuration are
/// process-wide, so every test seeds the state it needs and `tearDown` restores it.
final class AppManagedAudioSessionTests: XCTestCase {

    private let rtcAudioSession = RTCAudioSession.sharedInstance()
    private let audioSession = AVAudioSession.sharedInstance()
    private var observers: [NSObjectProtocol] = []
    private var originalUseManualAudio = false
    private var originalIsAudioEnabled = false
    private var originalCategory: AVAudioSession.Category = .soloAmbient
    private var originalMode: AVAudioSession.Mode = .default
    private var originalCategoryOptions: AVAudioSession.CategoryOptions = []

    override func setUp() {
        super.setUp()
        originalUseManualAudio = rtcAudioSession.useManualAudio
        originalIsAudioEnabled = rtcAudioSession.isAudioEnabled
        originalCategory = audioSession.category
        originalMode = audioSession.mode
        originalCategoryOptions = audioSession.categoryOptions
        // Let audio-session work queued by earlier tests finish first.
        settle(0.5)
    }

    override func tearDown() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        AudioSessionOwnership.restoreSDKAudioConfigurationIfNeeded()
        setRTCAudioState(useManualAudio: originalUseManualAudio, isAudioEnabled: originalIsAudioEnabled)
        try? audioSession.setCategory(originalCategory, mode: originalMode, options: originalCategoryOptions)
        super.tearDown()
    }

    // MARK: - Helpers

    private func settle(_ seconds: TimeInterval) {
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { settled.fulfill() }
        wait(for: [settled], timeout: seconds + 2.0)
    }

    private func setRTCAudioState(useManualAudio: Bool, isAudioEnabled: Bool) {
        rtcAudioSession.lockForConfiguration()
        rtcAudioSession.useManualAudio = useManualAudio
        rtcAudioSession.isAudioEnabled = isAudioEnabled
        rtcAudioSession.unlockForConfiguration()
    }

    /// Sets a category the SDK never uses, so any SDK write to the session is visible.
    private func seedAppCategory() throws {
        try audioSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    }

    private func appManagedClient() -> TxClient {
        let client = TxClient()
        client.txConfig = TxConfig(sipUser: "user", password: "password", audioSessionManagement: .appManaged)
        return client
    }

    private func waitForAudioReset(on peer: Peer) -> [AnyHashable: Any]? {
        var userInfo: [AnyHashable: Any]?
        let completed = expectation(description: "audio device reset completed")
        observers.append(NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: .main
        ) { notification in
            userInfo = notification.userInfo
            completed.fulfill()
        })
        peer.resetAudioDeviceModule()
        wait(for: [completed], timeout: 10.0)
        return userInfo
    }

    // MARK: - Configuration

    func testDefaultModeIsSDKManaged() {
        XCTAssertEqual(TxConfig(sipUser: "user", password: "password").audioSessionManagement, .sdkManaged)
        XCTAssertEqual(TxConfig(token: "token").audioSessionManagement, .sdkManaged)
        XCTAssertEqual(TxConfig(token: "token", audioSessionManagement: .appManaged).audioSessionManagement, .appManaged)
    }

    func testCallCarriesAudioSessionManagementMode() {
        let defaultCall = Call(callId: UUID(), sessionId: "session-id", socket: Socket(), delegate: self,
                               iceServers: InternalConfig.default.prodWebRTCIceServers, enableCallReports: false)
        let appManagedCall = Call(callId: UUID(), sessionId: "session-id", socket: Socket(), delegate: self,
                                  iceServers: InternalConfig.default.prodWebRTCIceServers, enableCallReports: false,
                                  audioSessionManagement: .appManaged)

        XCTAssertEqual(defaultCall.audioSessionManagement, .sdkManaged)
        XCTAssertEqual(appManagedCall.audioSessionManagement, .appManaged)
    }

    // MARK: - SDK-managed (default) behaviour

    func testSDKManagedPeerSetupStillConfiguresAudioSession() throws {
        try seedAppCategory()
        setRTCAudioState(useManualAudio: false, isAudioEnabled: true)

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }
        settle(0.5)

        XCTAssertTrue(rtcAudioSession.useManualAudio)
        XCTAssertFalse(rtcAudioSession.isAudioEnabled, "SDK-managed setup disables WebRTC audio until activation")
        XCTAssertEqual(audioSession.category, .playAndRecord)
    }

    func testSDKManagedRecoveryStillRunsActivationCycle() {
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }
        settle(0.5)
        setRTCAudioState(useManualAudio: true, isAudioEnabled: false)

        let publicReset = expectation(forNotification: .telnyxAudioDeviceReset, object: nil)
        _ = waitForAudioReset(on: peer)
        wait(for: [publicReset], timeout: 5.0)

        XCTAssertTrue(rtcAudioSession.isAudioEnabled, "SDK-managed recovery finishes with WebRTC audio enabled")
    }

    func testSDKManagedCallKitHelpersKeepContract() {
        let client = TxClient()
        defer { client.resetAudioConfiguration() }
        setRTCAudioState(useManualAudio: true, isAudioEnabled: false)

        client.enableAudioSession(audioSession: audioSession)
        XCTAssertTrue(rtcAudioSession.isAudioEnabled)

        client.disableAudioSession(audioSession: audioSession)
        XCTAssertFalse(rtcAudioSession.isAudioEnabled)
        XCTAssertEqual(audioSession.category, .playback, "SDK-managed deactivation resets the category")
    }

    // MARK: - App-managed call setup

    func testAppManagedPeerSetupRequiresForwardedActivationWithoutTouchingSession() throws {
        try seedAppCategory()
        // The app already forwarded its activation, as in a CallKit answer that lands
        // before the call is created.
        setRTCAudioState(useManualAudio: false, isAudioEnabled: true)

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, audioSessionManagement: .appManaged)
        defer { peer.dispose() }

        XCTAssertTrue(rtcAudioSession.useManualAudio,
                      "Manual audio must be on before the audio track exists, so WebRTC cannot start audio by itself")
        settle(0.5)
        XCTAssertTrue(rtcAudioSession.isAudioEnabled, "Setup must not disable an activation the app already forwarded")
        XCTAssertEqual(audioSession.category, .playback, "Setup must not change the app's category")
    }

    func testAppManagedPeerSetupDoesNotEnableAudio() {
        setRTCAudioState(useManualAudio: false, isAudioEnabled: false)

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, audioSessionManagement: .appManaged)
        defer { peer.dispose() }
        settle(0.5)

        XCTAssertTrue(rtcAudioSession.useManualAudio)
        XCTAssertFalse(rtcAudioSession.isAudioEnabled, "Only the app's forwarded activation may enable WebRTC audio")
    }

    func testAppManagedAttachPeerAlsoRequiresForwardedActivation() {
        setRTCAudioState(useManualAudio: false, isAudioEnabled: false)

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, isAttach: true,
                        audioSessionManagement: .appManaged)
        defer { peer.dispose() }

        XCTAssertTrue(rtcAudioSession.useManualAudio)
    }

    // MARK: - App-managed recovery

    func testAppManagedRecoveryLeavesSessionAlone() throws {
        var publicResetPosted = false
        observers.append(NotificationCenter.default.addObserver(forName: .telnyxAudioDeviceReset,
                                                                object: nil,
                                                                queue: .main) { _ in publicResetPosted = true })
        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers, audioSessionManagement: .appManaged)
        defer { peer.dispose() }
        try seedAppCategory()
        setRTCAudioState(useManualAudio: true, isAudioEnabled: true)

        let userInfo = waitForAudioReset(on: peer)
        settle(1.0)

        XCTAssertEqual(userInfo?["restoreSpeakerphone"] as? Bool, false, "Recovery must not re-route an app-owned session")
        XCTAssertTrue(publicResetPosted, "Apps must be told the reset finished so they can reset their own buffers")
        XCTAssertTrue(rtcAudioSession.isAudioEnabled, "Recovery must not disable WebRTC audio")
        XCTAssertEqual(audioSession.category, .playback, "Recovery must not reconfigure the session")
    }

    // MARK: - App-managed activation forwarding

    func testAppManagedActivationCopiesAppConfigurationIntoWebRTC() throws {
        let client = appManagedClient()
        try audioSession.setCategory(.playAndRecord, mode: .videoChat, options: [.allowBluetooth])
        setRTCAudioState(useManualAudio: true, isAudioEnabled: false)

        client.enableAudioSession(audioSession: audioSession)

        let webRTCConfiguration = RTCAudioSessionConfiguration.webRTC()
        XCTAssertTrue(rtcAudioSession.isAudioEnabled)
        XCTAssertEqual(webRTCConfiguration.category, AVAudioSession.Category.playAndRecord.rawValue)
        XCTAssertEqual(webRTCConfiguration.mode, AVAudioSession.Mode.videoChat.rawValue)
        XCTAssertEqual(webRTCConfiguration.categoryOptions, audioSession.categoryOptions)

        client.disableAudioSession(audioSession: audioSession)

        XCTAssertFalse(rtcAudioSession.isAudioEnabled)
        XCTAssertEqual(audioSession.category, .playAndRecord, "App-managed deactivation must not reset the category")
        XCTAssertEqual(audioSession.mode, .videoChat)
    }

    func testAppManagedIsAudioDeviceEnabledForwardsLikeTheHelpers() throws {
        let client = appManagedClient()
        try audioSession.setCategory(.playAndRecord, mode: .videoChat, options: [.allowBluetooth])
        setRTCAudioState(useManualAudio: true, isAudioEnabled: false)

        client.isAudioDeviceEnabled = true

        XCTAssertTrue(rtcAudioSession.isAudioEnabled)
        XCTAssertEqual(RTCAudioSessionConfiguration.webRTC().mode, AVAudioSession.Mode.videoChat.rawValue)

        client.isAudioDeviceEnabled = false

        XCTAssertFalse(rtcAudioSession.isAudioEnabled)
        XCTAssertEqual(audioSession.mode, .videoChat)
    }

    func testSDKManagedCallRestoresSDKConfigurationAfterAppManagedActivation() throws {
        let original = RTCAudioSessionConfiguration.webRTC()
        let originalMode = original.mode
        let originalCategoryOptions = original.categoryOptions
        let client = appManagedClient()
        try audioSession.setCategory(.playAndRecord, mode: .videoChat, options: [.allowBluetooth])
        client.enableAudioSession(audioSession: audioSession)
        client.disableAudioSession(audioSession: audioSession)
        XCTAssertEqual(RTCAudioSessionConfiguration.webRTC().mode, AVAudioSession.Mode.videoChat.rawValue)

        let peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers)
        defer { peer.dispose() }

        XCTAssertEqual(RTCAudioSessionConfiguration.webRTC().mode, originalMode)
        XCTAssertEqual(RTCAudioSessionConfiguration.webRTC().categoryOptions, originalCategoryOptions)
    }

    // MARK: - Shared session ownership

    func testOverlappingModesAreReported() {
        let sdkManagedPeer = NSObject()
        let appManagedPeer = NSObject()
        defer {
            AudioSessionOwnership.unregister(sdkManagedPeer)
            AudioSessionOwnership.unregister(appManagedPeer)
        }

        AudioSessionOwnership.register(sdkManagedPeer, mode: .sdkManaged)

        XCTAssertTrue(AudioSessionOwnership.register(appManagedPeer, mode: .appManaged))
    }
}

// MARK: - CallProtocol
extension AppManagedAudioSessionTests: CallProtocol {
    func callStateUpdated(call: Call) {}
}
