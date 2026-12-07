//
//  IncomingPushIdStoreTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import CallKit
@testable import TelnyxRTC

/// The `call_id -> incoming_call push_id` correlation store survives process restarts,
/// is bounded and expires, and the missed/answered-elsewhere cleanup delivery carries
/// the remembered correlation as `extra.incoming_push_id` on its own observations.
final class IncomingPushIdStoreTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "test.telnyx.incomingPushIds.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Store behaviour

    func testRememberedIncomingPushIdIsReturnedLowercased() {
        let store = IncomingPushIdStore(defaults: defaults)
        store.rememberIncomingPushId(callId: "ABC-DEF-111", pushId: "push-incoming")
        XCTAssertEqual(store.incomingPushId(forCallId: "abc-def-111"), "push-incoming")
    }

    func testUnknownCallIdReturnsNil() {
        let store = IncomingPushIdStore(defaults: defaults)
        XCTAssertNil(store.incomingPushId(forCallId: UUID().uuidString))
    }

    func testReRememberingSameCallReplacesPushId() {
        let store = IncomingPushIdStore(defaults: defaults)
        store.rememberIncomingPushId(callId: "111", pushId: "first")
        store.rememberIncomingPushId(callId: "111", pushId: "second")
        XCTAssertEqual(store.incomingPushId(forCallId: "111"), "second")
    }

    func testPersistsAcrossInstancesOnTheSameDefaults() {
        IncomingPushIdStore(defaults: defaults).rememberIncomingPushId(callId: "persist", pushId: "push-persist")
        XCTAssertEqual(IncomingPushIdStore(defaults: defaults).incomingPushId(forCallId: "persist"), "push-persist")
    }

    func testEntriesExpireAfter24Hours() {
        let now = Date().timeIntervalSince1970
        defaults.set([legacyEntry(callId: "stale", pushId: "push-stale", savedAt: now - 25 * 60 * 60),
                      legacyEntry(callId: "fresh", pushId: "push-fresh", savedAt: now)],
                     forKey: "call_id_to_incoming_push_id")

        let store = IncomingPushIdStore(defaults: defaults)
        XCTAssertNil(store.incomingPushId(forCallId: "stale"), "expired entries are dropped")
        XCTAssertEqual(store.incomingPushId(forCallId: "fresh"), "push-fresh")
    }

    func testBoundOf32EntriesEvictsOldest() {
        let now = Date().timeIntervalSince1970
        var entries: [[String: Any]] = []
        for index in 0..<32 {
            entries.append(legacyEntry(callId: "call-\(index)",
                                       pushId: "push-\(index)",
                                       savedAt: now - Double(32 - index) * 10))
        }
        defaults.set(entries, forKey: "call_id_to_incoming_push_id")

        let store = IncomingPushIdStore(defaults: defaults)
        store.rememberIncomingPushId(callId: "call-new", pushId: "push-new")

        XCTAssertNil(store.incomingPushId(forCallId: "call-0"), "the oldest entry is evicted first")
        XCTAssertEqual(store.incomingPushId(forCallId: "call-1"), "push-1")
        XCTAssertEqual(store.incomingPushId(forCallId: "call-new"), "push-new")

        var count = 0
        for index in 0..<40 {
            if store.incomingPushId(forCallId: "call-\(index)") != nil { count += 1 }
        }
        XCTAssertEqual(count + 1, 32, "at most 32 entries are retained")
    }

    private func legacyEntry(callId: String, pushId: String, savedAt: TimeInterval) -> [String: Any] {
        ["call_id": callId, "push_id": pushId, "saved_at": savedAt]
    }

    // MARK: - The cleanup delivery carries the correlation

    #if canImport(TelnyxSharedModule)
    private func decode(_ frames: [String]) -> [[String: Any]] {
        frames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return rpc["params"] as? [String: Any]
        }
    }

    private func pushPayloads(_ events: [[String: Any]], named name: String) -> [[String: Any]] {
        events.filter { $0["name"] as? String == name }
            .compactMap { $0["payload"] as? [String: Any] }
    }

    private func factPayloads(_ events: [[String: Any]]) -> [[String: Any]] {
        events.compactMap { $0["payload"] as? [String: Any] }
            .compactMap { $0["details"] as? [String: Any] }
            .filter { $0["fact"] as? String == "notification_action" }
    }

    @available(iOS 13.0, *)
    private func makeClient(store: IncomingPushIdStore) -> TxClient {
        let client = TxClient()
        client.incomingPushIdStore = store
        var config = TxConfig(sipUser: "probe", password: "not-a-real-password")
        config.captureCallReportsV2Only = true
        client.callReportV2ForTesting.configure(config, environment: "development")
        return client
    }

    @available(iOS 13.0, *)
    func testMissedPushReceiptCarriesIncomingPushId() throws {
        let callId = UUID()
        let client = makeClient(store: IncomingPushIdStore(defaults: defaults))
        client.reportVoIPPushReceived(callId: callId, pushId: "incoming-111", receivedAt: Date())
        client.reportVoIPPushReceived(callId: callId, pushId: "cleanup-222", messageKind: "missed_call", receivedAt: Date())

        let expectation = expectation(description: "captured missed-push receipt")
        client.callReportV2ForTesting.capturedFrames { frames in
            let events = self.decode(frames)
            let receipts = self.pushPayloads(events, named: "push_notification")
            let missed = receipts.reversed().first { ($0["push"] as? [String: Any])?["push_id"] as? String == "cleanup-222" }
            guard let missed = missed else {
                XCTFail("the cleanup receipt must reach the capture")
                expectation.fulfill()
                return
            }
            let push = missed["push"] as? [String: Any]
            XCTAssertEqual(push?["push_id"] as? String, "cleanup-222")
            XCTAssertEqual(push?["message_kind"] as? String, "missed_call")
            let extra = missed["extra"] as? [String: Any]
            XCTAssertEqual(extra?["incoming_push_id"] as? String, "incoming-111")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
    }

    @available(iOS 13.0, *)
    func testMissedPushReceiptOmitsUnknownCorrelation() throws {
        let callId = UUID()
        let client = makeClient(store: IncomingPushIdStore(defaults: defaults))
        client.reportVoIPPushReceived(callId: callId, pushId: "cleanup-333", messageKind: "answered_elsewhere", receivedAt: Date())

        let expectation = expectation(description: "captured cleanup receipt without correlation")
        client.callReportV2ForTesting.capturedFrames { frames in
            let events = self.decode(frames)
            let receipts = self.pushPayloads(events, named: "push_notification")
            let cleanup = receipts.reversed().first { ($0["push"] as? [String: Any])?["push_id"] as? String == "cleanup-333" }
            guard let cleanup = cleanup else {
                XCTFail("the cleanup receipt must reach the capture")
                expectation.fulfill()
                return
            }
            XCTAssertNil(cleanup["extra"], "no correlation is synthesized")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
    }

    @available(iOS 13.0, *)
    func testMissedPushCallEndedFactCarriesIncomingPushId() throws {
        let callId = UUID()
        let client = makeClient(store: IncomingPushIdStore(defaults: defaults))
        client.reportVoIPPushReceived(callId: callId, pushId: "incoming-444", receivedAt: Date())
        client.reportPushCallEnded(callId: callId, reason: .unanswered)

        let expectation = expectation(description: "captured notification_action fact")
        client.callReportV2ForTesting.capturedFrames { frames in
            let facts = self.factPayloads(self.decode(frames))
            let missed = facts.reversed().first { $0["source_callback"] as? String == "push_missed_call" }
            guard let missed = missed else {
                XCTFail("the notification_action fact must reach the capture")
                expectation.fulfill()
                return
            }
            XCTAssertEqual(missed["call_id"] as? String, callId.uuidString.lowercased())
            let extra = missed["extra"] as? [String: Any]
            XCTAssertEqual(extra?["incoming_push_id"] as? String, "incoming-444")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
    }
    #endif
}
