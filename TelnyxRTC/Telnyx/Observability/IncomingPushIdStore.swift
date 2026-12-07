//
//  IncomingPushIdStore.swift
//  TelnyxRTC
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import Foundation

/// Persisted, bounded mapping of a Telnyx `call_id` to the push_id of its
/// `incoming_call` VoIP push delivery. The cleanup delivery (`missed_call` /
/// `answered_elsewhere` push) often arrives in a fresh process, so the correlation
/// must survive a restart; the missed-push observations carry it as
/// `extra.incoming_push_id` so the backend can link both deliveries of the same call.
///
/// Only the call_id and the push_id are stored - never payload contents, tokens, or
/// caller identity - and every stored entry expires after 24 hours. At most 32 calls
/// are remembered; the oldest entry is evicted first.
final class IncomingPushIdStore {

    static let suiteName = "com.telnyx.callreportv2.pushids"
    private static let storageKey = "call_id_to_incoming_push_id"
    private static let maxEntries = 32
    private static let timeToLive: TimeInterval = 24 * 60 * 60

    /// The process-wide store backed by the shared push suite.
    static let shared = IncomingPushIdStore()

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? UserDefaults(suiteName: Self.suiteName) ?? .standard
    }

    /// Remembers the push_id minted or adopted for an `incoming_call` delivery of
    /// `callId`. Re-remembering the same call replaces the stored push_id (the latest
    /// accepted delivery wins) and refreshes its timestamp.
    func rememberIncomingPushId(callId: String, pushId: String) {
        let callId = callId.lowercased()
        guard !callId.isEmpty, !pushId.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var entries = storedEntries()
        let now = Date().timeIntervalSince1970
        pruneExpired(&entries, now: now)
        if let index = entries.firstIndex(where: { $0.callId == callId }) {
            entries[index].pushId = pushId
            entries[index].savedAt = now
        } else {
            entries.append(Entry(callId: callId, pushId: pushId, savedAt: now))
        }
        while entries.count > Self.maxEntries {
            guard let oldestIndex = entries.indices.min(by: { entries[$0].savedAt < entries[$1].savedAt }) else { break }
            entries.remove(at: oldestIndex)
        }
        persist(entries)
    }

    /// Returns the stored incoming push_id for `callId` when it has not expired.
    func incomingPushId(forCallId callId: String) -> String? {
        let callId = callId.lowercased()
        guard !callId.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        var entries = storedEntries()
        pruneExpired(&entries, now: Date().timeIntervalSince1970)
        return entries.first { $0.callId == callId }?.pushId
    }

    private func pruneExpired(_ entries: inout [Entry], now: TimeInterval) {
        let cutoff = now - Self.timeToLive
        let before = entries.count
        entries.removeAll { $0.savedAt < cutoff }
        if entries.count != before { persist(entries) }
    }

    private func storedEntries() -> [Entry] {
        guard let raw = defaults.object(forKey: Self.storageKey) as? [[String: Any]] else { return [] }
        return raw.compactMap(Entry.init(dictionary:))
    }

    private func persist(_ entries: [Entry]) {
        let raw = entries.map(\.dictionary)
        defaults.set(raw, forKey: Self.storageKey)
    }

    private struct Entry {
        let callId: String
        var pushId: String
        var savedAt: TimeInterval

        init(callId: String, pushId: String, savedAt: TimeInterval) {
            self.callId = callId
            self.pushId = pushId
            self.savedAt = savedAt
        }

        init?(dictionary: [String: Any]) {
            guard let callId = dictionary["call_id"] as? String,
                  let pushId = dictionary["push_id"] as? String,
                  let savedAt = dictionary["saved_at"] as? Double else { return nil }
            self.callId = callId
            self.pushId = pushId
            self.savedAt = savedAt
        }

        var dictionary: [String: Any] {
            ["call_id": callId, "push_id": pushId, "saved_at": savedAt]
        }
    }
}
