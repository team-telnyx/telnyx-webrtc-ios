import XCTest
import Foundation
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
}

/// Guards the rule that production sources do not use postfix force unwraps.
/// It scans every Swift file under `TelnyxRTC` so an unwrap reintroduced outside
/// a hand-picked file cannot pass, and fails when the sources cannot be read.
final class ProductionSourceForceUnwrapTests: XCTestCase {
    func testProductionSwiftSourcesContainNoPostfixForceUnwraps() throws {
        let root = try repositoryRoot()
        let sourcesRoot = root.appendingPathComponent("TelnyxRTC", isDirectory: true)
        let files = try swiftFiles(in: sourcesRoot)
        XCTAssertFalse(files.isEmpty, "No production Swift files found under \(sourcesRoot.path)")

        var violations: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let code = Self.strippingCommentsAndStrings(source)
            for match in try Self.forceUnwrapMatches(in: code) {
                guard let range = Range(match.range, in: code) else { continue }
                if Self.isKeyword("try", before: range.lowerBound, in: code)
                    || Self.isKeyword("as", before: range.lowerBound, in: code) {
                    continue
                }
                let line = code[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                let relativePath = file.path.replacingOccurrences(of: root.path + "/", with: "")
                violations.append("\(relativePath):\(line)")
            }
        }

        XCTAssertTrue(
            violations.isEmpty,
            "Postfix force unwraps must not be reintroduced in TelnyxRTC sources: \(violations.joined(separator: ", "))"
        )
    }

    private func repositoryRoot() throws -> URL {
        var candidates = [URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()]
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        if let workspace = ProcessInfo.processInfo.environment["GITHUB_WORKSPACE"] {
            candidates.append(URL(fileURLWithPath: workspace))
        }

        for candidate in candidates {
            var isDirectory: ObjCBool = false
            let sourcesRoot = candidate.appendingPathComponent("TelnyxRTC", isDirectory: true)
            if FileManager.default.fileExists(atPath: sourcesRoot.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return candidate
            }
        }

        throw NSError(
            domain: "ProductionSourceForceUnwrapTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate the repository root containing TelnyxRTC"]
        )
    }

    private func swiftFiles(in directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw NSError(
                domain: "ProductionSourceForceUnwrapTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not enumerate \(directory.path)"]
            )
        }

        var files: [URL] = []
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            files.append(file)
        }
        return files
    }

    private static func forceUnwrapMatches(in code: String) throws -> [NSTextCheckingResult] {
        let regex = try NSRegularExpression(pattern: #"(?<=[A-Za-z0-9_)\]}>])!(?!=)"#)
        return regex.matches(in: code, range: NSRange(code.startIndex..<code.endIndex, in: code))
    }

    private static func isKeyword(_ keyword: String, before index: String.Index, in text: String) -> Bool {
        guard text[..<index].hasSuffix(keyword) else { return false }
        let start = text.index(index, offsetBy: -keyword.count)
        guard start > text.startIndex else { return true }
        let previous = text[text.index(before: start)]
        return !(previous.isLetter || previous.isNumber || previous == "_")
    }

    private static func strippingCommentsAndStrings(_ source: String) -> String {
        var characters = Array(source)
        var index = 0
        while index < characters.count {
            let start = index
            if matches("//", at: index, in: characters) {
                index = lineCommentEnd(in: characters, from: index)
            } else if matches("/*", at: index, in: characters) {
                index = blockCommentEnd(in: characters, from: index)
            } else if characters[index] == "#" {
                guard let end = rawStringEnd(in: characters, from: index) else {
                    index += 1
                    continue
                }
                index = end
            } else if characters[index] == "\"" {
                index = stringEnd(in: characters, from: index)
            } else {
                index += 1
                continue
            }
            blank(&characters, from: start, to: index)
        }
        return String(characters)
    }

    private static func matches(_ prefix: String, at index: Int, in characters: [Character]) -> Bool {
        let prefixCharacters = Array(prefix)
        guard index + prefixCharacters.count <= characters.count else { return false }
        return Array(characters[index..<(index + prefixCharacters.count)]) == prefixCharacters
    }

    private static func lineCommentEnd(in characters: [Character], from start: Int) -> Int {
        var index = start
        while index < characters.count, characters[index] != "\n" {
            index += 1
        }
        return index
    }

    private static func blockCommentEnd(in characters: [Character], from start: Int) -> Int {
        var index = start + 2
        var depth = 1
        while index < characters.count, depth > 0 {
            if index + 1 < characters.count,
               characters[index] == "/", characters[index + 1] == "*" {
                depth += 1
                index += 2
            } else if index + 1 < characters.count,
                      characters[index] == "*", characters[index + 1] == "/" {
                depth -= 1
                index += 2
            } else {
                index += 1
            }
        }
        return index
    }

    private static func rawStringEnd(in characters: [Character], from start: Int) -> Int? {
        var hashes = 0
        while start + hashes < characters.count, characters[start + hashes] == "#" {
            hashes += 1
        }
        let quote = start + hashes
        guard quote < characters.count, characters[quote] == "\"" else { return nil }

        let isMultiline = quote + 2 < characters.count
            && characters[quote + 1] == "\""
            && characters[quote + 2] == "\""
        var index = quote + (isMultiline ? 3 : 1)
        while index < characters.count {
            if isMultiline,
               characters[index] == "\"",
               index + 2 < characters.count,
               characters[index + 1] == "\"",
               characters[index + 2] == "\"",
               hasClosingHashes(after: index + 3, count: hashes, in: characters) {
                return index + 3 + hashes
            }
            if !isMultiline,
               characters[index] == "\"",
               hasClosingHashes(after: index + 1, count: hashes, in: characters) {
                return index + 1 + hashes
            }
            index += 1
        }
        return characters.count
    }

    private static func stringEnd(in characters: [Character], from start: Int) -> Int {
        let isMultiline = start + 2 < characters.count
            && characters[start + 1] == "\""
            && characters[start + 2] == "\""
        var index = start + (isMultiline ? 3 : 1)
        while index < characters.count {
            if characters[index] == "\\" {
                index = min(index + 2, characters.count)
            } else if isMultiline,
                      characters[index] == "\"",
                      index + 2 < characters.count,
                      characters[index + 1] == "\"",
                      characters[index + 2] == "\"" {
                return index + 3
            } else if !isMultiline, characters[index] == "\"" {
                return index + 1
            } else {
                index += 1
            }
        }
        return characters.count
    }

    private static func blank(_ characters: inout [Character], from start: Int, to end: Int) {
        var index = start
        while index < end {
            if characters[index] != "\n" {
                characters[index] = " "
            }
            index += 1
        }
    }

    private static func hasClosingHashes(after index: Int, count: Int, in characters: [Character]) -> Bool {
        guard count > 0 else { return true }
        guard index + count <= characters.count else { return false }
        for offset in 0..<count where characters[index + offset] != "#" {
            return false
        }
        return true
    }
}
