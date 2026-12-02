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
    func testOverflowDropsOldestCountsAndKeepsGoing() throws {
        let report = makeCaptureOnlyReport()
        XCTAssertTrue(report.isEnabled)

        // Block the drain chain. The snapshot taken when the barrier starts is the
        // exact queue state at that moment: the configure phase may still have
        // queued device observations behind it, and the expected drop count is
        // computed from that truth rather than assumed.
        let barrier = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var atBarrier: (queued: Int, drops: Int64)?
        report.enqueueTestBarrier {
            lock.lock(); atBarrier = report.ingressStateForTesting(); lock.unlock()
            barrier.wait()
        }
        let barrierRunning = expectation(description: "drain blocked at the barrier")
        DispatchQueue.global().async {
            while true {
                lock.lock(); let started = atBarrier != nil; lock.unlock()
                if started { break }
                usleep(5_000)
            }
            barrierRunning.fulfill()
        }
        wait(for: [barrierRunning], timeout: 10)
        lock.lock(); let base = atBarrier!; lock.unlock()

        let overflow = 10
        let total = NativeV2Ingress.maxPendingOperations + overflow
        for index in 0..<total {
            report.recordLog(level: .info, message: "probe-\(index)", category: .connection)
        }

        let state = report.ingressStateForTesting()
        XCTAssertEqual(state?.queued, NativeV2Ingress.maxPendingOperations,
                       "the queue stays at the cap; the oldest operation is dropped")
        let expectedOverflowDrops = base.queued + overflow
        XCTAssertEqual(state?.drops, base.drops + Int64(expectedOverflowDrops),
                       "every operation above the cap is counted as dropped")

        // Release the drain and wait for it to empty.
        barrier.signal()
        let drained = expectation(description: "ingress queue drained")
        DispatchQueue.global().async {
            while (report.ingressStateForTesting()?.queued ?? 1) > 0 { usleep(10_000) }
            drained.fulfill()
        }
        wait(for: [drained], timeout: 20)

        // Reporting kept going through the overflow: the owner is still live.
        XCTAssertTrue(report.isEnabled, "an overflow must never permanently stop reporting")

        // The drops surface once per incident as a warn log with the drop count.
        let framesExpectation = expectation(description: "captured drop report")
        report.capturedFrames { frames in
            let events = self.decode(frames)
            let dropReport = events.first { event in
                (event["name"] as? String) == "logs" &&
                    (event["payload"] as? [String: Any])?["message"] as? String == "Telemetry events dropped"
            }?["payload"] as? [String: Any]
            let details = dropReport?["details"] as? [String: Any]
            XCTAssertEqual(details?["dropped_pending"] as? Int,
                           expectedOverflowDrops + Int(base.drops))
            XCTAssertEqual(dropReport?["level"] as? String, "warn")
            framesExpectation.fulfill()
        }
        wait(for: [framesExpectation], timeout: 10)
    }
    #endif
}
