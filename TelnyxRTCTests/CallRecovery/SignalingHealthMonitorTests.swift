import XCTest
import WebRTC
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

/// Regression coverage for the Peer ICE-candidate path used by call recovery.
/// A candidate can arrive after the stored connection has been cleared during
/// teardown, so `didGenerate` must use the non-optional connection supplied by
/// WebRTC instead of force unwrapping `Peer.connection`.
final class PeerCandidateForceUnwrapTests: XCTestCase {
    func testIceCandidateCallbackHandlesClearedConnectionWithoutCrashing() {
        let peer = Peer(iceServers: [], useTrickleIce: true)
        guard let connection = peer.connection else {
            return XCTFail("Expected a peer connection")
        }
        defer {
            connection.close()
            peer.dispose()
        }

        var receivedCandidate: RTCIceCandidate?
        peer.onIceCandidate = { receivedCandidate = $0 }
        peer.connection = nil

        peer.peerConnection(connection, didGenerate: makeCandidate())

        XCTAssertNotNil(receivedCandidate)
    }

    func testIceCandidateCallbackStillWorksWithActiveConnection() {
        let peer = Peer(iceServers: [], useTrickleIce: true)
        guard let connection = peer.connection else {
            return XCTFail("Expected a peer connection")
        }
        defer { peer.dispose() }

        var receivedCandidate: RTCIceCandidate?
        peer.onIceCandidate = { receivedCandidate = $0 }

        peer.peerConnection(connection, didGenerate: makeCandidate())

        XCTAssertNotNil(receivedCandidate)
    }

    private func makeCandidate() -> RTCIceCandidate {
        RTCIceCandidate(
            sdp: "candidate:1 1 UDP 2122252543 192.168.1.2 50000 typ host",
            sdpMLineIndex: 0,
            sdpMid: "audio"
        )
    }

    /// Force unwraps turn an unexpected nil into a process crash. Scan every
    /// production source file so a future `value!` is caught here instead of in
    /// the field, not only the Peer call site covered above. Comments and
    /// string literals are blanked first so their contents cannot match.
    func testProductionSourcesContainNoForceUnwraps() throws {
        let sources = try productionSources()
        XCTAssertFalse(sources.isEmpty, "Expected to scan production Swift sources")

        let regex = try forceUnwrapExpression()
        var offenders: [String] = []

        for source in sources {
            let code = strippingCommentsAndStrings(from: source.contents)
            let fullRange = NSRange(code.startIndex..<code.endIndex, in: code)
            regex.enumerateMatches(in: code, range: fullRange) { result, _, _ in
                guard let result = result,
                      let matchRange = Range(result.range, in: code) else {
                    return
                }
                let line = code[..<matchRange.lowerBound].filter { $0 == "\n" }.count + 1
                let lines = source.contents.split(
                    separator: "\n",
                    omittingEmptySubsequences: false
                )
                let text = line <= lines.count
                    ? String(lines[line - 1]).trimmingCharacters(in: .whitespaces)
                    : ""
                offenders.append("\(source.path):\(line): \(text)")
            }
        }

        XCTAssertTrue(
            offenders.isEmpty,
            "Force unwraps must not be used in production sources:\n"
                + offenders.joined(separator: "\n")
        )
    }

    /// Guards the scanner itself so an over-eager stripping step cannot make
    /// `testProductionSourcesContainNoForceUnwraps` pass without scanning.
    func testForceUnwrapScannerDetectsOnlyPostfixUnwrap() throws {
        let sample = """
        let unwrapped = optionalValue!
        let compared = value != nil
        let negated = !value
        let text = "not a force unwrap!"
        // a comment with value!
        """
        let code = strippingCommentsAndStrings(from: sample)
        let regex = try forceUnwrapExpression()
        let matches = regex.numberOfMatches(
            in: code,
            range: NSRange(code.startIndex..<code.endIndex, in: code)
        )
        XCTAssertEqual(matches, 1)
    }

    private func forceUnwrapExpression() throws -> NSRegularExpression {
        return try NSRegularExpression(pattern: "(?<=[A-Za-z0-9_)\\]}\"])!(?!=)")
    }

    private struct SourceFile {
        let path: String
        let contents: String
    }

    private enum SourceScanError: Error {
        case unreadableDirectory(String)
    }

    private func productionSources() throws -> [SourceFile] {
        let fileManager = FileManager.default
        let repositoryRoot = try XCTUnwrap(
            findRepositoryRoot(fileManager: fileManager),
            "Unable to locate the repository root"
        )
        let sourceRoot = repositoryRoot.appendingPathComponent("TelnyxRTC")
        guard let enumerator = fileManager.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw SourceScanError.unreadableDirectory(sourceRoot.path)
        }

        var sources: [SourceFile] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            let relativePath = fileURL.path.replacingOccurrences(
                of: repositoryRoot.path + "/",
                with: ""
            )
            sources.append(SourceFile(path: relativePath, contents: contents))
        }
        return sources
    }

    private func findRepositoryRoot(fileManager: FileManager) -> URL? {
        let testFileRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        var candidates = [
            testFileRoot,
            URL(fileURLWithPath: fileManager.currentDirectoryPath),
        ]
        if let workspace = ProcessInfo.processInfo.environment["GITHUB_WORKSPACE"] {
            candidates.append(URL(fileURLWithPath: workspace))
        }

        for candidate in candidates {
            var isDirectory: ObjCBool = false
            let sourceRoot = candidate.appendingPathComponent("TelnyxRTC")
            let exists = fileManager.fileExists(
                atPath: sourceRoot.path,
                isDirectory: &isDirectory
            )
            if exists && isDirectory.boolValue {
                return candidate
            }
        }
        return nil
    }

    /// Blanks comments and string literals while keeping newlines, so regex
    /// matches still report the original line numbers.
    private func strippingCommentsAndStrings(from source: String) -> String {
        let pattern = "\"\"\"[\\s\\S]*?\"\"\""
            + "|\"(?:\\\\.|[^\"\\\\\\n])*\""
            + "|/\\*[\\s\\S]*?\\*/"
            + "|//[^\\n]*"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return source
        }

        var characters = Array(source)
        let fullRange = NSRange(source.startIndex..<source.endIndex, in: source)
        regex.enumerateMatches(in: source, range: fullRange) { result, _, _ in
            guard let result = result,
                  let matchRange = Range(result.range, in: source) else {
                return
            }
            let start = source.distance(from: source.startIndex, to: matchRange.lowerBound)
            let end = source.distance(from: source.startIndex, to: matchRange.upperBound)
            for position in start..<end where characters[position] != "\n" {
                characters[position] = " "
            }
        }
        return String(characters)
    }
}
