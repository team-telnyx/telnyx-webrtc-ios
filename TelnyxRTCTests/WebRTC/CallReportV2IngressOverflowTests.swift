//
//  CallReportV2IngressOverflowTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
@testable import TelnyxRTC

/// The bounded ingress queue (JS sender parity): 1000 queued operations, the
/// oldest dropped above the cap with a counted drop, and reporting keeps going -
/// an overflow never permanently stops the capture, and the drops surface once
/// per incident as a warn log when the queue drains.
final class CallReportV2IngressOverflowTests: XCTestCase {

    private func decode(_ frames: [String]) -> [[String: Any]] {
        frames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return rpc["params"] as? [String: Any]
        }
    }

    private func makeCaptureOnlyReport() -> CallReportV2 {
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.enableCallReportsV2 = true
        config.captureCallReportsV2Only = true
        let report = CallReportV2()
        report.configure(config, environment: "development")
        return report
    }

    #if canImport(TelnyxSharedModule)
    @available(iOS 13.0, *)
    /// The bounded queue is exercised through its real ingress path: the cap, the
    /// oldest-first drop accounting, the surviving newest records, and the warn
    /// drop report that surfaces exactly once when the queue drains. The bulk is
    /// filled with trivial queue operations so the drain stays a pure Swift loop
    /// (one runtime round trip per operation would make the wait proportional to
    /// the queue size and unbounded on a slow runner); the ten newest records are
    /// real log operations, so the surviving tail is the production ingress path.
    func testOverflowDropsOldestCountsAndKeepsGoing() throws {
        let report = makeCaptureOnlyReport()
        XCTAssertTrue(report.isEnabled)

        // Block the drain chain. The snapshot taken when the barrier starts is the
        // exact queue state at that moment: the configure phase may still have
        // queued device observations behind it, and the expected drop count is
        // computed from that truth rather than assumed. The expectation is
        // fulfilled by the barrier operation itself, so no polling loop is needed.
        let barrier = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var atBarrier: (queued: Int, drops: Int64)?
        let barrierRunning = expectation(description: "drain blocked at the barrier")
        report.enqueueTestBarrier {
            lock.lock(); atBarrier = report.ingressStateForTesting(); lock.unlock()
            barrierRunning.fulfill()
            _ = barrier.wait(timeout: .now() + 60)
        }
        wait(for: [barrierRunning], timeout: 10)
        lock.lock(); let base = try XCTUnwrap(atBarrier); lock.unlock()

        let overflow = 10
        let total = NativeV2Ingress.maxPendingOperations + overflow
        for _ in 0..<(total - overflow) { report.enqueueNoOpForTesting() }
        for index in 0..<overflow {
            report.recordLog(level: .info, message: "probe-\(index)", category: .connection)
        }

        let state = report.ingressStateForTesting()
        XCTAssertEqual(state?.queued, NativeV2Ingress.maxPendingOperations,
                       "the queue stays at the cap; the oldest operation is dropped")
        let expectedOverflowDrops = base.queued + overflow
        XCTAssertEqual(state?.drops, base.drops + Int64(expectedOverflowDrops),
                       "every operation above the cap is counted as dropped")

        // Release the drain and wait on the real drain-completion signal: the queue
        // is empty and idle, and the drop report has been observed. Nothing here is
        // proportional to the queue size beyond Swift-side dispatches.
        barrier.signal()
        let drained = expectation(description: "ingress queue drained")
        report.whenDrainedForTesting { drained.fulfill() }
        wait(for: [drained], timeout: 30)

        // Reporting kept going through the overflow: the owner is still live.
        XCTAssertTrue(report.isEnabled, "an overflow must never permanently stop reporting")

        // The drops surface once per incident as a warn log with the drop count.
        // The assertions run on the test thread after the wait, so a late callback
        // from a timed-out wait can never attribute failures to a later test.
        var frames: [[String: Any]] = []
        let framesLock = NSLock()
        let framesExpectation = expectation(description: "captured drop report")
        report.capturedFrames { captured in
            framesLock.lock()
            frames = self.decode(captured)
            framesLock.unlock()
            framesExpectation.fulfill()
        }
        wait(for: [framesExpectation], timeout: 10)
        framesLock.lock()
        let events = frames
        framesLock.unlock()
        let dropReport = events.first { event in
            (event["name"] as? String) == "logs" &&
                (event["payload"] as? [String: Any])?["message"] as? String == "Telemetry events dropped"
        }?["payload"] as? [String: Any]
        let details = dropReport?["details"] as? [String: Any]
        XCTAssertEqual(details?["dropped_pending"] as? Int,
                       expectedOverflowDrops + Int(base.drops))
        XCTAssertEqual(dropReport?["level"] as? String, "warn")
    }
    #endif
}
