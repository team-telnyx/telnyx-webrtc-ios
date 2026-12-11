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
import CoreTelephony
@testable import TelnyxRTC

final class CellularRadioMonitorTests: XCTestCase {
    private let center = NotificationCenter()
    private var sample = CellularRadioMonitor.Sample(service: "data-sim", technology: CTRadioAccessTechnologyLTE)
    private var events: [[String: Any]] = []

    private func makeMonitor() -> CellularRadioMonitor {
        let monitor = CellularRadioMonitor(notificationCenter: center, sampleProvider: { self.sample })
        monitor.onObservation = { self.events.append($0) }
        monitor.start()
        return monitor
    }

    private func notify() {
        center.post(name: .CTServiceRadioAccessTechnologyDidChange, object: "subscription-not-logged")
    }

    func testRadioChangeWithoutAnotherPathCallback() throws {
        guard #available(iOS 14.1, *) else { throw XCTSkip("NR requires iOS 14.1") }
        sample = .init(service: "data-sim", technology: CTRadioAccessTechnologyNR)
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        sample = .init(service: "data-sim", technology: CTRadioAccessTechnologyNRNSA)
        notify()
        notify()

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[1]["kind"] as? String, "radioTechnologyChanged")
        XCTAssertEqual(events[1]["previousRadioTechnology"] as? String, "NR")
        XCTAssertEqual(events[1]["radioTechnology"] as? String, "NRNSA")
    }

    func testStableRadioAndOtherSubscriptionNotificationsAreDeduplicated() {
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        notify()
        monitor.updatePath(isCellular: true)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0]["kind"] as? String, "baseline")
    }

    func testDataSimChangeIsNotReportedAsRadioHandover() throws {
        guard #available(iOS 13.0, *) else { throw XCTSkip("Data-service delegate requires iOS 13") }
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        sample = .init(service: "other-sim", technology: CTRadioAccessTechnologyWCDMA)
        monitor.dataServiceIdentifierDidChange("other-sim")
        XCTAssertEqual(events.last?["kind"] as? String, "dataServiceChanged")
    }

    func testMissingSampleResetsBaselineRatherThanInventingHandover() {
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        sample = .init(service: nil, technology: nil)
        notify()
        sample = .init(service: "data-sim", technology: CTRadioAccessTechnologyWCDMA)
        notify()
        XCTAssertEqual(events.compactMap { $0["kind"] as? String }, ["baseline", "unavailable", "baseline"])
    }

    func testWiFiAndConnectivityLossResetCellularBaseline() {
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        monitor.updatePath(isCellular: false)
        sample = .init(service: "data-sim", technology: CTRadioAccessTechnologyWCDMA)
        notify()
        XCTAssertEqual(events.count, 1)
        monitor.updatePath(isCellular: true)
        XCTAssertEqual(events.last?["kind"] as? String, "baseline")
    }

    func testStopRemovesObserverAndRestartStartsWithFreshBaseline() {
        let monitor = makeMonitor()
        monitor.start()
        monitor.updatePath(isCellular: true)
        monitor.stop()
        sample = .init(service: "data-sim", technology: CTRadioAccessTechnologyWCDMA)
        notify()
        monitor.updatePath(isCellular: true)
        XCTAssertEqual(events.count, 1)
        monitor.start()
        monitor.updatePath(isCellular: true)
        notify()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last?["kind"] as? String, "baseline")
        monitor.stop()
    }

    func testDestroyingOneMonitorDoesNotStopAnother() {
        var first: CellularRadioMonitor? = makeMonitor()
        weak var weakFirst = first
        let survivor = makeMonitor()
        defer { survivor.stop() }
        survivor.updatePath(isCellular: true)
        first = nil
        XCTAssertNil(weakFirst)
        sample = .init(service: "data-sim", technology: CTRadioAccessTechnologyWCDMA)
        notify()
        XCTAssertEqual(events.count, 2)
    }

    func testUnavailableInitialRadioIsReportedOnce() {
        sample = .init(service: nil, technology: nil)
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        notify()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0]["kind"] as? String, "unavailable")
    }

    func testConcurrentNotificationsDoNotDuplicateStableObservation() {
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        DispatchQueue.concurrentPerform(iterations: 100) { _ in self.notify() }
        XCTAssertEqual(events.count, 1)
    }

    func testUnknownTechnologyIsNotCopiedIntoDiagnostics() {
        sample = .init(service: "private-service", technology: "private-unrecognized-value")
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        XCTAssertEqual(events[0]["radioTechnology"] as? String, "other")
        XCTAssertFalse(String(describing: events[0]).contains("private"))
    }

    func testRadioObservationsDoNotEmitNetworkStateChanges() {
        let radioMonitor = CellularRadioMonitor(notificationCenter: center, sampleProvider: { self.sample })
        let networkMonitor = NetworkMonitor(cellularRadioMonitor: radioMonitor)
        var stateChanges = 0
        networkMonitor.onNetworkStateChange = { _ in stateChanges += 1 }
        let radio = networkMonitor.cellularRadioMonitor
        var observations = 0
        radio.onObservation = { _ in observations += 1 }
        radio.start()
        defer { radio.stop() }
        radio.updatePath(isCellular: true)
        XCTAssertEqual(observations, 1)
        XCTAssertEqual(stateChanges, 0)
        XCTAssertEqual(networkMonitor.currentState, .noConnection)
    }

    func testContextIsSerializableAndContainsNoSubscriptionIdentifiers() {
        let monitor = makeMonitor()
        defer { monitor.stop() }
        monitor.updatePath(isCellular: true)
        XCTAssertEqual(Set(events[0].keys), Set(["observedAt", "kind", "previousRadioTechnology", "radioTechnology"]))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(events[0]))
        XCTAssertFalse(String(describing: events[0]).contains("data-sim"))
    }
}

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
