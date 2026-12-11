import XCTest
@testable import TelnyxRTC

final class SignalingHealthMonitorTests: XCTestCase {
    func testPeerAndIceFailuresStartOnlyOneIceRestart() {
        let call = makeActiveCall()
        var restartCount = 0
        var reattachCount = 0
        let restartExpectation = expectation(description: "starts one ICE restart")
        let monitor = SignalingHealthMonitor(
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in
                restartCount += 1
                restartExpectation.fulfill()
            },
            requestReattach: { _ in reattachCount += 1 }
        )

        monitor.iceConnectionStateDidChange(call, state: .failed)
        monitor.peerConnectionStateDidChange(call, state: .failed)

        wait(for: [restartExpectation], timeout: 1)
        XCTAssertEqual(restartCount, 1)
        XCTAssertEqual(reattachCount, 0)
    }

    func testSustainedPeerDisconnectionStartsIceRestartWhenSignalingIsHealthy() {
        let call = makeActiveCall()
        let restartExpectation = expectation(description: "starts ICE restart after sustained peer disconnection")
        let monitor = SignalingHealthMonitor(
            peerDisconnectedRecoveryDelay: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restartExpectation.fulfill() },
            requestReattach: { _ in XCTFail("Should not reattach while signaling is healthy") }
        )

        monitor.peerConnectionStateDidChange(call, state: .disconnected)

        wait(for: [restartExpectation], timeout: 1)
    }

    func testPeerReconnectCancelsDisconnectedRecoveryDelay() {
        let call = makeActiveCall()
        let noRestartExpectation = expectation(description: "does not restart after transient peer disconnection")
        noRestartExpectation.isInverted = true
        let monitor = SignalingHealthMonitor(
            peerDisconnectedRecoveryDelay: 0.02,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in noRestartExpectation.fulfill() },
            requestReattach: { _ in XCTFail("Should not reattach after peer reconnects") }
        )

        monitor.peerConnectionStateDidChange(call, state: .disconnected)
        monitor.peerConnectionStateDidChange(call, state: .connected)

        wait(for: [noRestartExpectation], timeout: 0.1)
    }

    func testPeerFailureWithUnavailableSignalingUsesReattach() {
        let call = makeActiveCall()
        var restartCount = 0
        var reattachCount = 0
        let reattachExpectation = expectation(description: "requests reattach")
        let monitor = SignalingHealthMonitor(
            isSignalingAvailable: { false },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restartCount += 1 },
            requestReattach: { _ in
                reattachCount += 1
                reattachExpectation.fulfill()
            }
        )

        monitor.peerConnectionStateDidChange(call, state: .failed)

        wait(for: [reattachExpectation], timeout: 1)
        XCTAssertEqual(restartCount, 0)
        XCTAssertEqual(reattachCount, 1)
    }

    func testPeerFailureForProvenVPNDirectPathForcesRelayOnReattach() {
        let call = makeActiveCall()
        var reattachForceRelay: Bool?
        let reattachExpectation = expectation(description: "reattaches with forced relay")
        let monitor = SignalingHealthMonitor(
            isSignalingAvailable: { false },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in XCTFail("Should not restart ICE") },
            shouldForceRelayForRecovery: { _, completion in completion(true) },
            requestReattach: { forceRelay in
                reattachForceRelay = forceRelay
                reattachExpectation.fulfill()
            }
        )

        monitor.peerConnectionStateDidChange(call, state: .failed)

        wait(for: [reattachExpectation], timeout: 1)
        XCTAssertEqual(reattachForceRelay, true)
    }

    func testIceRestartTimeoutFallsBackToReattach() {
        let call = makeActiveCall()
        let reattachExpectation = expectation(description: "ICE restart timeout requests reattach")
        let monitor = SignalingHealthMonitor(
            iceRestartTimeout: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in },
            requestReattach: { _ in reattachExpectation.fulfill() }
        )

        monitor.peerConnectionStateDidChange(call, state: .failed)

        wait(for: [reattachExpectation], timeout: 1)
    }

    func testStaleSignalingDefersIceRestartUntilMatchingProbeResponse() {
        let call = makeActiveCall()
        var restartCount = 0
        var probeCount = 0
        let probeExpectation = expectation(description: "sends a recovery probe")
        let restartExpectation = expectation(description: "starts ICE restart after matching response")
        let monitor = SignalingHealthMonitor(
            signalingProbeTimeout: 1,
            recentInboundActivityThreshold: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: {
                probeCount += 1
                probeExpectation.fulfill()
                return "expected-probe-id"
            },
            startIceRestart: { _ in
                restartCount += 1
                restartExpectation.fulfill()
            },
            requestReattach: { _ in XCTFail("Should not reattach") }
        )

        // Let the initial freshness window expire before the failure.
        let staleExpectation = expectation(description: "signaling becomes stale")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { staleExpectation.fulfill() }
        wait(for: [staleExpectation], timeout: 1)
        monitor.peerConnectionStateDidChange(call, state: .failed)

        wait(for: [probeExpectation], timeout: 1)
        XCTAssertEqual(probeCount, 1)

        monitor.signalingMessageReceived(makeResponse(id: "unrelated-id"))
        monitor.signalingMessageReceived(makeResponse(id: "expected-probe-id"))

        wait(for: [restartExpectation], timeout: 1)
        XCTAssertEqual(restartCount, 1)
    }

    func testSignalingProbeTimeoutFallsBackToReattach() {
        let call = makeActiveCall()
        let reattachExpectation = expectation(description: "probe timeout requests reattach")
        let monitor = SignalingHealthMonitor(
            signalingProbeTimeout: 0.01,
            recentInboundActivityThreshold: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in XCTFail("Should not restart ICE") },
            requestReattach: { _ in reattachExpectation.fulfill() }
        )

        let staleExpectation = expectation(description: "signaling becomes stale")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { staleExpectation.fulfill() }
        wait(for: [staleExpectation], timeout: 1)
        monitor.iceConnectionStateDidChange(call, state: .failed)

        wait(for: [reattachExpectation], timeout: 1)
    }

    func testActiveCallProbesAfterSustainedSignalingSilence() {
        let call = makeActiveCall()
        let probeExpectation = expectation(description: "active call sends signaling probe")
        probeExpectation.assertForOverFulfill = false
        let monitor = SignalingHealthMonitor(
            signalingProbeTimeout: 1,
            staleInboundActivityThreshold: 0.01,
            signalingHealthCheckInterval: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: {
                probeExpectation.fulfill()
                return "probe-id"
            },
            startIceRestart: { _ in XCTFail("Should not restart ICE") },
            requestReattach: { _ in XCTFail("Should not reattach before probe timeout") }
        )

        monitor.callStateDidChange(call)

        wait(for: [probeExpectation], timeout: 1)
    }

    func testSuccessfulActiveCallHealthProbeDoesNotRestartICE() {
        let call = makeActiveCall()
        let probeExpectation = expectation(description: "active call sends signaling probe")
        probeExpectation.assertForOverFulfill = false
        var restartCount = 0
        var reattachCount = 0
        let monitor = SignalingHealthMonitor(
            signalingProbeTimeout: 1,
            staleInboundActivityThreshold: 0.01,
            signalingHealthCheckInterval: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: {
                probeExpectation.fulfill()
                return "health-probe-id"
            },
            startIceRestart: { _ in restartCount += 1 },
            requestReattach: { _ in reattachCount += 1 }
        )

        monitor.callStateDidChange(call)
        wait(for: [probeExpectation], timeout: 1)
        monitor.signalingMessageReceived(makeResponse(id: "health-probe-id"))

        let settledExpectation = expectation(description: "processes matching health probe response")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { settledExpectation.fulfill() }
        wait(for: [settledExpectation], timeout: 1)
        XCTAssertEqual(restartCount, 0)
        XCTAssertEqual(reattachCount, 0)
    }

    func testActiveCallReattachesWhenSignalingProbeTimesOut() {
        let call = makeActiveCall()
        let reattachExpectation = expectation(description: "active call reattaches after probe timeout")
        let monitor = SignalingHealthMonitor(
            signalingProbeTimeout: 0.01,
            staleInboundActivityThreshold: 0.01,
            signalingHealthCheckInterval: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in XCTFail("Should not restart ICE") },
            requestReattach: { _ in reattachExpectation.fulfill() }
        )

        monitor.callStateDidChange(call)

        wait(for: [reattachExpectation], timeout: 1)
    }

    func testInboundRtpStallDoesNotRestartDuringHealthySteadyStateSampling() {
        let call = makeActiveCall()
        var restartCount = 0
        let monitor = SignalingHealthMonitor(
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restartCount += 1 },
            requestReattach: { _ in XCTFail("Should not reattach") }
        )

        monitor.callStateDidChange(call)
        monitor.inboundRtpSampleReceived(100, for: call)
        let settledExpectation = expectation(description: "processes unchanged steady-state sample")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            monitor.inboundRtpSampleReceived(100, for: call)
            settledExpectation.fulfill()
        }

        wait(for: [settledExpectation], timeout: 1)
        XCTAssertEqual(restartCount, 0)
    }

    func testRestartAnswerWithoutInboundRtpFallsBackToReattach() {
        let call = makeActiveCall()
        let restartExpectation = expectation(description: "starts ICE restart")
        let reattachExpectation = expectation(description: "reattaches after media verification timeout")
        let monitor = SignalingHealthMonitor(
            postIceRestartMediaTimeout: 0.02,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restartExpectation.fulfill() },
            requestReattach: { _ in reattachExpectation.fulfill() }
        )

        monitor.callStateDidChange(call)
        monitor.peerConnectionStateDidChange(call, state: .failed)
        wait(for: [restartExpectation], timeout: 1)
        monitor.iceRestartDidComplete(for: call)

        wait(for: [reattachExpectation], timeout: 1)
    }

    func testInboundRtpGrowthAfterRestartAnswerCompletesRecovery() {
        let call = makeActiveCall()
        let restartExpectation = expectation(description: "starts ICE restart")
        var reattachCount = 0
        let monitor = SignalingHealthMonitor(
            postIceRestartMediaTimeout: 0.1,
            isSignalingAvailable: { true },
            sendSignalingProbe: { "probe-id" },
            startIceRestart: { _ in restartExpectation.fulfill() },
            requestReattach: { _ in reattachCount += 1 }
        )

        monitor.callStateDidChange(call)
        monitor.inboundRtpSampleReceived(100, for: call)
        monitor.peerConnectionStateDidChange(call, state: .failed)
        wait(for: [restartExpectation], timeout: 1)
        monitor.iceRestartDidComplete(for: call)
        monitor.inboundRtpSampleReceived(101, for: call)
        monitor.inboundRtpSampleReceived(102, for: call)
        let settledExpectation = expectation(description: "media verification window expires")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { settledExpectation.fulfill() }
        wait(for: [settledExpectation], timeout: 1)
        XCTAssertEqual(reattachCount, 0)
    }

    // MARK: - Cellular radio-technology changes

    private final class RecoveryCounts {
        var probes = 0
        var restarts = 0
        var reattaches = 0
    }

    private func makeRadioMonitor(
        counts: RecoveryCounts,
        signalingProbeTimeout: TimeInterval = 5,
        peerDisconnectedDelay: TimeInterval = 3,
        watchWindow: TimeInterval = 5,
        stallThreshold: TimeInterval = 0.1,
        probeId: String? = "radio-probe-id",
        onProbe: (() -> Void)? = nil
    ) -> SignalingHealthMonitor {
        SignalingHealthMonitor(
            iceRestartTimeout: 30,
            signalingProbeTimeout: signalingProbeTimeout,
            peerDisconnectedRecoveryDelay: peerDisconnectedDelay,
            radioChangeMediaWatchWindow: watchWindow,
            radioChangeMediaStallThreshold: stallThreshold,
            isSignalingAvailable: { true },
            sendSignalingProbe: {
                counts.probes += 1
                onProbe?()
                return probeId
            },
            startIceRestart: { _ in counts.restarts += 1 },
            requestReattach: { _ in counts.reattaches += 1 }
        )
    }

    /// Lets queued monitor work and timers run.
    private func settle(_ seconds: TimeInterval) {
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { settled.fulfill() }
        wait(for: [settled], timeout: seconds + 1)
    }

    /// Runs the main run loop until `condition` holds. Positive assertions use this
    /// instead of a fixed delay so slow CI runners do not cause flaky failures;
    /// fixed delays are kept only for asserting that nothing happens.
    private func eventually(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    /// Feeds inbound packet counters one by one, `interval` apart.
    private func feedInboundRtp(_ counts: [Int], to monitor: SignalingHealthMonitor, for call: Call, interval: TimeInterval) {
        for count in counts {
            monitor.inboundRtpSampleReceived(count, for: call)
            settle(interval)
        }
    }

    func testRadioChangeWithFlowingMediaNeedsNoRecovery() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, watchWindow: 0.3)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 }, "signaling is probed first")
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))
        feedInboundRtp([100, 110, 120, 130, 140], to: monitor, for: call, interval: 0.06)
        settle(0.2)

        XCTAssertEqual(counts.restarts, 0)
        XCTAssertEqual(counts.reattaches, 0)

        // The watch ended, so the monitor is idle and handles real failures again.
        monitor.peerConnectionStateDidChange(call, state: .failed)
        XCTAssertTrue(eventually { counts.restarts == 1 })
    }

    func testRadioChangeWithStalledMediaRestartsIceOnce() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, watchWindow: 2, stallThreshold: 0.1)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))
        feedInboundRtp([100, 100, 100, 100, 100], to: monitor, for: call, interval: 0.06)

        XCTAssertTrue(eventually { counts.restarts == 1 })
        settle(0.1)
        XCTAssertEqual(counts.restarts, 1, "only one ICE restart")
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testRadioChangeProbeTimeoutReattaches() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, signalingProbeTimeout: 0.05)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)

        XCTAssertTrue(eventually { counts.reattaches == 1 })
        XCTAssertEqual(counts.probes, 1)
        XCTAssertEqual(counts.restarts, 0)
    }

    func testRadioChangeWithoutSignalingReattaches() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, probeId: nil)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)

        XCTAssertTrue(eventually { counts.reattaches == 1 })
        XCTAssertEqual(counts.restarts, 0)
    }

    func testRadioChangeWithoutRtpSamplesDoesNothing() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, watchWindow: 0.1)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))
        settle(0.3)

        XCTAssertEqual(counts.restarts, 0)
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testPeerFailureDuringRadioMediaWatchEscalatesImmediately() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, watchWindow: 5)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))
        monitor.peerConnectionStateDidChange(call, state: .failed)

        XCTAssertTrue(eventually { counts.restarts == 1 })
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testRadioChangeForHeldCallOnlyProbesSignaling() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, watchWindow: 0.1)
        call.callState = .HELD
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))
        XCTAssertTrue(eventually { counts.probes == 1 })
        settle(0.3)

        XCTAssertEqual(counts.restarts, 0)
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testRadioChangeDuringRecoveryIsIgnored() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts)
        monitor.callStateDidChange(call)

        monitor.peerConnectionStateDidChange(call, state: .failed)
        monitor.cellularRadioTechnologyDidChange(for: call)
        monitor.cellularRadioTechnologyDidChange(for: call)

        XCTAssertTrue(eventually { counts.restarts == 1 })
        settle(0.05)
        XCTAssertEqual(counts.probes, 0, "radio hints do not interrupt recovery in progress")
    }

    // MARK: - Failures while a signaling probe is pending

    // No RTP samples are supplied in these tests, so only the failure itself
    // can trigger recovery: the media watch alone would report "no recovery needed".

    func testPeerFailureWhileRadioProbePendingRestartsIceAfterResponse() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, watchWindow: 0.1)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.peerConnectionStateDidChange(call, state: .failed)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))

        XCTAssertTrue(eventually { counts.restarts == 1 }, "a failure during the probe is not dropped")
        settle(0.3)
        XCTAssertEqual(counts.restarts, 1)
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testIceFailureWhileRadioProbePendingRestartsIceAfterResponse() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, watchWindow: 0.1)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.iceConnectionStateDidChange(call, state: .failed)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))

        XCTAssertTrue(eventually { counts.restarts == 1 })
        settle(0.3)
        XCTAssertEqual(counts.restarts, 1)
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testSustainedDisconnectionWhileRadioProbePendingRestartsIceAfterResponse() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, peerDisconnectedDelay: 0.05, watchWindow: 0.1)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.peerConnectionStateDidChange(call, state: .disconnected)
        settle(0.15) // the disconnection fallback fires while the probe is still pending
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))

        XCTAssertTrue(eventually { counts.restarts == 1 })
        settle(0.3)
        XCTAssertEqual(counts.restarts, 1)
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testDisconnectionTimerArmedDuringRadioProbeSurvivesIntoMediaWatch() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, peerDisconnectedDelay: 0.1, watchWindow: 5)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.peerConnectionStateDidChange(call, state: .disconnected)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))

        XCTAssertTrue(eventually { counts.restarts == 1 }, "the fallback still fires after the probe succeeds")
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testTransientDisconnectionWhileRadioProbePendingIsCancelledByReconnect() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, peerDisconnectedDelay: 0.05, watchWindow: 0.1)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.peerConnectionStateDidChange(call, state: .disconnected)
        monitor.peerConnectionStateDidChange(call, state: .connected)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))
        settle(0.4)

        XCTAssertEqual(counts.restarts, 0)
        XCTAssertEqual(counts.reattaches, 0)
    }

    /// The disconnection fallback fires while the probe is pending (the failure is
    /// deferred), then the peer reconnects before the response: the healed media
    /// path must not be restarted.
    func testDisconnectionDeferredDuringRadioProbeIsCancelledByReconnect() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, peerDisconnectedDelay: 0.05, watchWindow: 0.3)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.peerConnectionStateDidChange(call, state: .disconnected)
        settle(0.15)
        monitor.peerConnectionStateDidChange(call, state: .connected)
        feedInboundRtp([100, 110], to: monitor, for: call, interval: 0.03)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))
        feedInboundRtp([120, 130, 140], to: monitor, for: call, interval: 0.06)
        settle(0.4)

        XCTAssertEqual(counts.probes, 1)
        XCTAssertEqual(counts.restarts, 0)
        XCTAssertEqual(counts.reattaches, 0)
    }

    /// Reconnecting only undoes a disconnection: a genuine failure held during
    /// the probe still restarts ICE, even if a later disconnection timer fires.
    func testPeerFailureDeferredDuringRadioProbeSurvivesLaterReconnect() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, peerDisconnectedDelay: 0.05)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.peerConnectionStateDidChange(call, state: .failed)
        monitor.peerConnectionStateDidChange(call, state: .disconnected)
        settle(0.15)
        monitor.peerConnectionStateDidChange(call, state: .connected)
        monitor.signalingMessageReceived(makeResponse(id: "radio-probe-id"))

        XCTAssertTrue(eventually { counts.restarts == 1 })
        settle(0.2)
        XCTAssertEqual(counts.restarts, 1)
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testPeerFailureWhileRadioProbeTimesOutReattachesOnce() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts, signalingProbeTimeout: 0.05)
        monitor.callStateDidChange(call)

        monitor.cellularRadioTechnologyDidChange(for: call)
        XCTAssertTrue(eventually { counts.probes == 1 })
        monitor.peerConnectionStateDidChange(call, state: .failed)

        XCTAssertTrue(eventually { counts.reattaches == 1 })
        settle(0.2)
        XCTAssertEqual(counts.reattaches, 1)
        XCTAssertEqual(counts.restarts, 0)
    }

    /// Same gap for the periodic health-check probe, which predates the radio change.
    func testPeerFailureWhileHealthProbePendingRestartsIceAfterResponse() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = SignalingHealthMonitor(
            iceRestartTimeout: 30,
            signalingProbeTimeout: 5,
            staleInboundActivityThreshold: 0.01,
            signalingHealthCheckInterval: 0.01,
            isSignalingAvailable: { true },
            sendSignalingProbe: {
                counts.probes += 1
                return "health-probe-id"
            },
            startIceRestart: { _ in counts.restarts += 1 },
            requestReattach: { _ in counts.reattaches += 1 }
        )
        monitor.callStateDidChange(call)

        XCTAssertTrue(eventually { counts.probes >= 1 })
        monitor.peerConnectionStateDidChange(call, state: .failed)
        monitor.signalingMessageReceived(makeResponse(id: "health-probe-id"))

        XCTAssertTrue(eventually { counts.restarts == 1 })
        XCTAssertEqual(counts.reattaches, 0)
    }

    func testRadioChangeIgnoresRingingCall() {
        let call = makeActiveCall()
        let counts = RecoveryCounts()
        let monitor = makeRadioMonitor(counts: counts)
        call.callState = .RINGING

        monitor.cellularRadioTechnologyDidChange(for: call)
        settle(0.05)

        XCTAssertEqual(counts.probes, 0)
    }

    private func makeResponse(id: String) -> Message {
        Message().decode(message: "{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{}}")!
    }

    private func makeActiveCall() -> Call {
        let delegate = NoopCallDelegate()
        let call = Call(
            callId: UUID(),
            remoteSdp: "",
            sessionId: "test-session",
            socket: Socket(),
            delegate: delegate,
            iceServers: []
        )
        call.callState = .ACTIVE
        return call
    }
}

private final class NoopCallDelegate: CallProtocol {
    func callStateUpdated(call: Call) {}
}
