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

/// VSDK-1262: the CallKit audio session helpers must keep their documented
/// contract, and the audio-session ownership policy must travel from
/// `TxConfig` down to the peer that would configure the session.
///
/// The wiring test is written against the pre-existing API surface: the policy
/// is read through runtime reflection and key-value coding so the same sources
/// compile on the base commit, where the new configuration symbol does not
/// exist yet, and fail with clear assertions while the opt-out is missing.
final class CallKitAudioSessionManagementTests: XCTestCase {

    private var txClient: TxClient!
    private var sockets: [Socket] = []
    private var originalCategory: AVAudioSession.Category!
    private var originalMode: AVAudioSession.Mode!
    private var originalCategoryOptions: AVAudioSession.CategoryOptions!

    override func setUp() {
        super.setUp()
        txClient = TxClient()
        originalCategory = AVAudioSession.sharedInstance().category
        originalMode = AVAudioSession.sharedInstance().mode
        originalCategoryOptions = AVAudioSession.sharedInstance().categoryOptions
    }

    override func tearDown() {
        txClient.delegate = nil
        NotificationCenter.default.removeObserver(
            txClient as Any,
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        txClient = nil
        // The helpers rewrite the process-global audio session: restore
        // whatever the fixture saw so neighboring tests are not affected.
        try? AVAudioSession.sharedInstance().setCategory(originalCategory, mode: originalMode, options: originalCategoryOptions)
        sockets.removeAll()
        super.tearDown()
    }

    /// The CallKit helpers in the default SDK-managed mode keep applying the
    /// SDK configuration on activation and resetting it on deactivation.
    func testCallKitHelpersKeepSdkManagedContract() {
        txClient.enableAudioSession(audioSession: AVAudioSession.sharedInstance())
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)
        XCTAssertTrue(AVAudioSession.sharedInstance().categoryOptions.contains(.allowBluetoothA2DP))
        XCTAssertTrue(RTCAudioSession.sharedInstance().isAudioEnabled)

        txClient.disableAudioSession(audioSession: AVAudioSession.sharedInstance())
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        XCTAssertFalse(RTCAudioSession.sharedInstance().isAudioEnabled)
    }

    /// `TxConfig` -> `TxClient` -> `Call` -> `Peer` wiring, for both
    /// authentication paths. The peer must know the policy it was created with
    /// so it can leave the app-owned session alone in app-managed mode.
    func testNewCallPropagatesAudioSessionManagementToCallAndPeer() throws {
        let configs = [
            TxConfig(sipUser: "sipUser", password: "password"),
            TxConfig(token: "token")
        ]
        for config in configs {
            txClient.txConfig = config
            let socket = ConnectedStubSocket()
            sockets.append(socket)
            txClient.injectSignalingForTesting(socket: socket, sessionId: "test-session")

            let call = try txClient.newCall(callerName: "callerName",
                                            callerNumber: "callerNumber",
                                            destinationNumber: "sip:+15551234567@sip.telnyx.com",
                                            callId: UUID())

            XCTAssertEqual(storedAudioSessionManagement(of: call), "sdkManaged",
                           "Call must expose audioSessionManagement and default to sdkManaged (VSDK-1262)")
            let peer = try XCTUnwrap(call.peer, "newCall must create the peer")
            XCTAssertEqual(peerAudioSessionPolicy(peer), false,
                           "Peer must default to the SDK-managed audio session (VSDK-1262)")
        }
    }

    /// Reattach (reconnect) recreates the peer and must keep carrying the
    /// audio-session ownership policy of the call.
    func testReattachRecreatesPeerWithAudioSessionPolicy() throws {
        txClient.txConfig = TxConfig(token: "token")
        let socket = ConnectedStubSocket()
        sockets.append(socket)
        txClient.injectSignalingForTesting(socket: socket, sessionId: "test-session")

        let call = try txClient.newCall(callerName: "callerName",
                                        callerNumber: "callerNumber",
                                        destinationNumber: "sip:+15551234567@sip.telnyx.com",
                                        callId: UUID())
        call.remoteSdp = "v=0\r\nm=audio 0 UDP/TLS/RTP/SAVPF 0\r\n"

        let initialPeer = try XCTUnwrap(call.peer, "newCall must create the peer")
        call.acceptReAttach(peer: initialPeer)
        let reattachedPeer = try XCTUnwrap(call.peer, "reattach must create a new peer")
        XCTAssertTrue(reattachedPeer !== initialPeer, "reattach must replace the peer")
        XCTAssertEqual(peerAudioSessionPolicy(reattachedPeer), false,
                       "Reattached peer must default to the SDK-managed audio session (VSDK-1262)")
    }

    /// Reads the peer's audio-session ownership flag at runtime, or fails with
    /// a clear assertion on the base commit where the flag does not exist yet.
    private func peerAudioSessionPolicy(_ peer: Peer) -> Bool? {
        guard peer.responds(to: NSSelectorFromString("setUsesAppOwnedAudioSession:")) else {
            XCTFail("Peer must expose the app-managed audio session policy (VSDK-1262)")
            return nil
        }
        return (peer.value(forKey: "usesAppOwnedAudioSession") as? NSNumber)?.boolValue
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
}

/// Connected socket stub for call wiring tests; no traffic leaves the process.
private final class ConnectedStubSocket: Socket {
    init() {
        super.init()
        isConnected = true
    }

    override func sendMessage(message: String?) {
        // no-op
    }

    override func disconnect(reconnect: Bool) {
        // no-op
    }
}
