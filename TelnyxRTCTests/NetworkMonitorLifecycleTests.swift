//
//  NetworkMonitorLifecycleTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//
//  Regression tests for VSDK-736 / GitHub issue #374.
//
//  `TxClient` instances used to share one `NetworkMonitor`. A new client replaced
//  the previous client's callback, and destroying any client cancelled the shared
//  `NWPathMonitor`, which cannot be restarted. Each client now owns its monitor.
//

import XCTest
@testable import TelnyxRTC

final class NetworkMonitorLifecycleTests: XCTestCase {

    func testEachTxClientOwnsItsNetworkMonitor() {
        let firstClient = TxClient()
        let secondClient = TxClient()

        XCTAssertFalse(firstClient.networkMonitor === secondClient.networkMonitor,
                       "Clients must not share a monitor, since cancelling it is permanent (VSDK-736)")
    }

    /// Creating a second client must not replace the first client's callback. A
    /// client with no active calls reports network loss through its delegate.
    func testOverlappingTxClientsEachKeepTheirNetworkCallback() {
        let firstDelegate = DisconnectDelegate(description: "First client notified")
        let secondDelegate = DisconnectDelegate(description: "Second client notified")
        let firstClient = TxClient()
        firstClient.delegate = firstDelegate
        let secondClient = TxClient()
        secondClient.delegate = secondDelegate

        firstClient.networkMonitor.onNetworkStateChange?(.noConnection)
        secondClient.networkMonitor.onNetworkStateChange?(.noConnection)

        wait(for: [firstDelegate.disconnected, secondDelegate.disconnected], timeout: 2.0)
    }

    /// Destroying a client must not keep it alive or affect a client that outlives it.
    func testDestroyingTxClientDoesNotAffectAnotherClient() {
        let delegate = DisconnectDelegate(description: "Surviving client notified")
        let survivor = TxClient()
        survivor.delegate = delegate

        var destroyedClient: TxClient? = TxClient()
        weak var weakDestroyedClient = destroyedClient
        destroyedClient = nil
        XCTAssertNil(weakDestroyedClient, "The monitor must not keep a destroyed client alive")

        survivor.networkMonitor.onNetworkStateChange?(.noConnection)

        wait(for: [delegate.disconnected], timeout: 2.0)
    }
}

/// Regression coverage for VSUP-383: cellular-to-cellular handovers (including
/// 5G SA -> 5G NSA) must be visible in the debug-report transport as a
/// normalized media-path capture. These assertions only use API that already
/// exists on the base revision, so they fail by assertion (not compilation)
/// until the capture schema is added.
final class MediaPathCaptureDebugReportTests: XCTestCase {

    private func reportData(of message: Message) -> [String: Any]? {
        return message.jsonMessage["debug_report_data"] as? [String: Any]
    }

    func testDebugReportStartMessageAdvertisesMediaPathCapture() {
        let message = DebugReportStartMessage(reportID: "report-id")
        let capture = reportData(of: message)?["mediaPathCapture"] as? [String: Any]

        XCTAssertNotNil(capture, "Debug report start must advertise the media-path capture schema")
        XCTAssertEqual(capture?["schemaVersion"] as? Int, 1)
        XCTAssertEqual(capture?["enabled"] as? Bool, true)
    }

    func testDebugReportDataMessageNormalizesMediaPathCapture() {
        let rtpSamples: [[String: Any]] = [["id": "IT01"], ["id": "OT01"]]
        let capture: [String: Any] = [
            "previousLocalUfrag": "old-local",
            "localUfrag": "new-local",
            "previousRemoteUfrag": "old-remote",
            "remoteUfrag": "new-remote",
            "rtpSamples": rtpSamples
        ]
        let message = DebugReportDataMessage(
            reportID: "report-id",
            reportData: ["mediaPathCapture": capture]
        )
        let normalized = reportData(of: message)?["mediaPathCapture"] as? [String: Any]

        XCTAssertEqual(normalized?["schemaVersion"] as? Int, 1)
        XCTAssertEqual(normalized?["trigger"] as? String, "iceUfragChange")
        XCTAssertEqual(normalized?["rtpSampleCount"] as? Int, 2)
        XCTAssertEqual(normalized?["localUfragChanged"] as? Bool, true)
        XCTAssertEqual(normalized?["remoteUfragChanged"] as? Bool, true)
    }

    func testDebugReportStopMessageMarksMediaPathCaptureComplete() {
        let message = DebugReportStopMessage(reportID: "report-id")
        let capture = reportData(of: message)?["mediaPathCapture"] as? [String: Any]

        XCTAssertEqual(capture?["complete"] as? Bool, true)
        XCTAssertEqual(capture?["schemaVersion"] as? Int, 1)
    }
}

private final class DisconnectDelegate: MockTxClientDelegate {
    let disconnected: XCTestExpectation

    init(description: String) {
        disconnected = XCTestExpectation(description: description)
        // A real network drop during the test may also notify this delegate.
        disconnected.assertForOverFulfill = false
    }

    override func onSocketDisconnected() {
        disconnected.fulfill()
    }
}
