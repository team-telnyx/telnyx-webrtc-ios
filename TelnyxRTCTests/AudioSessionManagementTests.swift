//
//  AudioSessionManagementTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import AVFoundation
import WebRTC
@testable import TelnyxRTC

/// Coverage for the app-managed audio session opt-out (VSDK-1262).
///
/// `TxConfig.audioSessionManagement` selects who owns the iOS audio session:
/// `.sdkManaged` (the default) preserves the SDK-managed call behavior, while
/// `.appManaged` leaves the `AVAudioSession` to the app: peer setup and audio
/// recovery never write the session, and the CallKit helpers only forward the
/// activation/deactivation into WebRTC.
final class TxConfigAudioSessionManagementTests: XCTestCase {

    func testCredentialConfigDefaultsToSdkManaged() {
        let config = TxConfig(sipUser: "test-user", password: "test-password")

        XCTAssertEqual(config.audioSessionManagement, .sdkManaged)
    }

    func testTokenConfigDefaultsToSdkManaged() {
        let config = TxConfig(token: "test-token")

        XCTAssertEqual(config.audioSessionManagement, .sdkManaged)
    }

    func testCredentialConfigCanOptOutIntoAppManaged() {
        let config = TxConfig(sipUser: "test-user",
                              password: "test-password",
                              audioSessionManagement: .appManaged)

        XCTAssertEqual(config.audioSessionManagement, .appManaged)
    }

    func testTokenConfigCanOptOutIntoAppManaged() {
        let config = TxConfig(token: "test-token",
                              audioSessionManagement: .appManaged)

        XCTAssertEqual(config.audioSessionManagement, .appManaged)
    }
}

/// A call configured with `.appManaged` must keep the `AVAudioSession` in the app's
/// hands at initial call setup, on the attach/reconnect path and during audio recovery.
final class AudioSessionManagementPeerTests: XCTestCase {

    private var peer: Peer?
    private var socket: AudioTestSocket?
    private let callDelegate = NoOpCallDelegate()

    override func tearDown() {
        peer?.dispose()
        peer = nil
        socket = nil
        super.tearDown()
    }

    // MARK: - Initial call setup

    /// An app-managed peer must not touch the session the app owns: no category,
    /// mode or option changes, no preferred I/O buffer change and no
    /// `RTCAudioSession` manual-audio/audio-enable writes at peer setup.
    func testAppManagedPeerLeavesTheAudioSessionToTheApp() throws {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        rtcSession.useManualAudio = false
        rtcSession.isAudioEnabled = true
        let initialUseManualAudio = rtcSession.useManualAudio
        let initialIsAudioEnabled = rtcSession.isAudioEnabled
        let initialBuffer = session.preferredIOBufferDuration

        peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers,
                    audioSessionManagement: .appManaged)
        // The SDK-managed path configures the session asynchronously from the peer's
        // audio queue; let that queue run before asserting nothing changed.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))

        XCTAssertEqual(peer?.usesAppOwnedAudioSession, true)
        XCTAssertEqual(session.category, .playback)
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
        XCTAssertEqual(rtcSession.useManualAudio, initialUseManualAudio)
        XCTAssertEqual(rtcSession.isAudioEnabled, initialIsAudioEnabled)
        XCTAssertEqual(session.preferredIOBufferDuration, initialBuffer)
    }

    // MARK: - Attach / reconnect

    func testAttachCallForwardsThePolicyToItsPeer() throws {
        let callSocket = AudioTestSocket()
        socket = callSocket
        let call = Call(callId: UUID(),
                        signalingCallId: nil,
                        remoteSdp: "v=0\r\n",
                        sessionId: "test-session",
                        socket: callSocket,
                        delegate: callDelegate,
                        iceServers: [],
                        audioSessionManagement: .appManaged)

        call.acceptReAttach(peer: nil, customHeaders: [:], debug: false, completion: nil)

        XCTAssertEqual(call.peer?.usesAppOwnedAudioSession, true)
    }

    // MARK: - Audio recovery

    /// In app-managed mode the recovery reset must not run at all: no
    /// `acmResetStarted`/`acmResetCompleted` handshake and no session writes.
    func testAppManagedPeerSkipsAudioRecoverySessionWrites() throws {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        let initialIsAudioEnabled = rtcSession.isAudioEnabled
        let initialBuffer = session.preferredIOBufferDuration

        var startedCount = 0
        var completedCount = 0
        let startedObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetStarted),
            object: nil,
            queue: nil
        ) { _ in
            startedCount += 1
        }
        defer { NotificationCenter.default.removeObserver(startedObserver) }
        let completedObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: nil
        ) { _ in
            completedCount += 1
        }
        defer { NotificationCenter.default.removeObserver(completedObserver) }

        peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers,
                    audioSessionManagement: .appManaged)
        peer?.resetAudioDeviceModule(preserveSpeakerState: true, forceSpeakerState: true)

        // Long enough for the whole queued sequence to run (or be skipped).
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))

        XCTAssertEqual(startedCount, 0,
                       "app-managed recovery must not start the SDK-driven reset handshake")
        XCTAssertEqual(completedCount, 0)
        XCTAssertEqual(session.category, .playback)
        XCTAssertEqual(rtcSession.isAudioEnabled, initialIsAudioEnabled)
        XCTAssertEqual(session.preferredIOBufferDuration, initialBuffer)
    }

    /// Recovery queued before the audio session becomes app-owned must skip the
    /// remaining SDK-driven session writes and still complete the handshake with
    /// `TxClient`, carrying the speaker state captured when the reset started.
    func testQueuedRecoverySkipsSessionWritesAndCompletesHandshakeWhenPolicyBecomesAppManaged() throws {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()

        var completedCount = 0
        var restoreSpeakerphone: Bool?
        let handshake = expectation(description: "acmResetCompleted posted once")
        let observer = NotificationCenter.default.addObserver(
            forName: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil,
            queue: nil
        ) { notification in
            completedCount += 1
            restoreSpeakerphone = notification.userInfo?["restoreSpeakerphone"] as? Bool
            handshake.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // The SDK-managed peer configuration settles asynchronously on the audio queue:
        // it leaves WebRTC audio disabled, so wait for that state before capturing the
        // session values the recovery must not overwrite.
        rtcSession.isAudioEnabled = true
        peer = Peer(iceServers: InternalConfig.default.prodWebRTCIceServers,
                    audioSessionManagement: .sdkManaged)
        let settleDeadline = Date().addingTimeInterval(5.0)
        while Date() < settleDeadline, rtcSession.isAudioEnabled {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertFalse(rtcSession.isAudioEnabled,
                       "the SDK-managed peer configuration must have settled before the recovery starts")

        peer?.resetAudioDeviceModule(preserveSpeakerState: true, forceSpeakerState: true)

        // Hand the audio session back to the app while the sequence is still queued.
        peer?.usesAppOwnedAudioSession = true

        wait(for: [handshake], timeout: 5.0)
        // Let any remaining (wrongly queued) attempt run before asserting that the
        // app-owned session was not rewritten.
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))

        XCTAssertEqual(completedCount, 1,
                       "an abandoned recovery must complete the handshake exactly once")
        XCTAssertEqual(restoreSpeakerphone, true,
                       "the completion must carry the speaker state captured when the reset started")
        // A completed recovery would leave WebRTC audio enabled; the abandoned one must
        // not touch the session at all.
        XCTAssertFalse(rtcSession.isAudioEnabled)
    }
}

/// The CallKit helpers keep their documented contract in both modes: in app-managed
/// mode they only forward the CallKit activation/deactivation into WebRTC and toggle
/// WebRTC's audio enablement, without rewriting the session the app owns.
final class TxClientAppManagedAudioSessionTests: XCTestCase {

    private var client: TxClient?
    private var call: Call?

    func testAppManagedEnableAudioSessionOnlyTogglesWebRTCAudio() throws {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: Peer.callAudioCategoryOptions)
        rtcSession.useManualAudio = true
        rtcSession.isAudioEnabled = false
        let optionsBefore = session.categoryOptions

        client = TxClient()
        client?.txConfig = TxConfig(token: "test-token",
                                    audioSessionManagement: .appManaged)

        client?.enableAudioSession(audioSession: session)

        XCTAssertTrue(rtcSession.isAudioEnabled)
        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertEqual(session.categoryOptions, optionsBefore)

        client?.disableAudioSession(audioSession: session)

        XCTAssertFalse(rtcSession.isAudioEnabled)
        XCTAssertEqual(session.category, .playAndRecord)
        XCTAssertEqual(session.categoryOptions, optionsBefore)
    }

    /// The SDK-managed (default) helpers keep resetting the session configuration,
    /// preserving the behavior of every release before this option existed.
    func testSdkManagedAudioSessionHelpersStillReconfigureTheSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: Peer.callAudioCategoryOptions)

        client = TxClient()
        client?.txConfig = TxConfig(token: "test-token")

        client?.enableAudioSession(audioSession: session)

        XCTAssertTrue(RTCAudioSession.sharedInstance().isAudioEnabled)

        client?.disableAudioSession(audioSession: session)

        // The SDK-managed helper still resets the session category to `.playback`.
        XCTAssertEqual(session.category, .playback)
        XCTAssertFalse(RTCAudioSession.sharedInstance().isAudioEnabled)
    }

    /// `TxConfig.audioSessionManagement` must reach the peer through
    /// `TxClient` and `Call`, so app-managed calls never configure the session.
    func testAppManagedOutboundCallLeavesTheAudioSessionToTheApp() throws {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        let initialUseManualAudio = rtcSession.useManualAudio
        let initialIsAudioEnabled = rtcSession.isAudioEnabled

        let newCall = try startOutboundCall(
            TxConfig(sipUser: "test-user",
                     password: "test-password",
                     audioSessionManagement: .appManaged))

        XCTAssertEqual(newCall.audioSessionManagement, .appManaged)
        XCTAssertEqual(newCall.peer?.usesAppOwnedAudioSession, true)
        XCTAssertEqual(session.category, .playback)
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
        XCTAssertEqual(rtcSession.useManualAudio, initialUseManualAudio)
        XCTAssertEqual(rtcSession.isAudioEnabled, initialIsAudioEnabled)
    }

    /// Same wiring for the token authentication path.
    func testAppManagedOutboundCallLeavesTheAudioSessionToTheAppForTokenAuth() throws {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        let initialUseManualAudio = rtcSession.useManualAudio
        let initialIsAudioEnabled = rtcSession.isAudioEnabled

        let newCall = try startOutboundCall(
            TxConfig(token: "test-token",
                     audioSessionManagement: .appManaged))

        XCTAssertEqual(newCall.audioSessionManagement, .appManaged)
        XCTAssertEqual(newCall.peer?.usesAppOwnedAudioSession, true)
        XCTAssertEqual(session.category, .playback)
        XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
        XCTAssertEqual(rtcSession.useManualAudio, initialUseManualAudio)
        XCTAssertEqual(rtcSession.isAudioEnabled, initialIsAudioEnabled)
    }

    /// The default (`.sdkManaged`) wiring keeps the existing behavior: the peer
    /// configures the shared session for the call.
    func testSdkManagedOutboundCallStillConfiguresTheAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        rtcSession.useManualAudio = false

        let newCall = try startOutboundCall(TxConfig(sipUser: "test-user",
                                                     password: "test-password"))

        XCTAssertEqual(newCall.audioSessionManagement, .sdkManaged)
        XCTAssertEqual(newCall.peer?.usesAppOwnedAudioSession, false)

        // The SDK-managed configuration runs asynchronously on the peer's audio queue:
        // it keeps WebRTC in manual-audio mode and applies the call category.
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline, !(rtcSession.useManualAudio && session.category == .playAndRecord) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(rtcSession.useManualAudio)
        XCTAssertEqual(session.category, .playAndRecord)
    }

    private func startOutboundCall(_ txConfig: TxConfig) throws -> Call {
        let newClient = TxClient()
        client = newClient
        newClient.txConfig = txConfig
        newClient.injectSignalingForTesting(socket: AudioTestSocket(),
                                            sessionId: "test-session")
        let newCall = try newClient.newCall(callerName: "Test Caller",
                                            callerNumber: "+15550000000",
                                            destinationNumber: "+15550000001",
                                            callId: UUID())
        call = newCall
        return newCall
    }

    override func tearDown() {
        call?.peer?.dispose()
        call = nil
        client?.delegate = nil
        client = nil
        super.tearDown()
    }
}

/// Minimal socket double: reports a connected socket and records the messages the
/// SDK sends, so call flows can be driven without a signaling server.
private final class AudioTestSocket: Socket {
    private(set) var sentMessages: [String] = []

    init() {
        super.init()
        isConnected = true
    }

    override func sendMessage(message: String?) {
        if let message = message {
            sentMessages.append(message)
        }
    }
}

/// Minimal `CallProtocol` stand-in for calls created directly in tests.
private final class NoOpCallDelegate: CallProtocol {
    func callStateUpdated(call: Call) {}
}
