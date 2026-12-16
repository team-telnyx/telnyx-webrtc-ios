import Foundation
import UIKit
import Network
import TelnyxWebRTC
import AVFoundation
#if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
import TelnyxSharedModule
#endif

/// Thin native ownership adapter. The shared runtime owns schema, capture, metrics and transport.
/// Absent the explicitly linked local shared artifact (or on iOS 12), V1 remains the only reporter.
/// The categories mirror the JS `categorizeLog` (logs.ts) vocabulary.
internal enum NativeV2LogCategory: CaseIterable {
    case connection, call, media
    case ice, iceCandidateError, telemetry, warning, error, general

    /// JS `categorizeLog`: a rough keyword guess per SDK log line; the backend
    /// re-derives categories anyway. The ICE-candidate-error prefix wins first, then
    /// the level, then the family regexes in the JS order.
    static func categorize(level: LogLevel, message: String) -> NativeV2LogCategory {
        if message.hasPrefix("ICE candidate error") { return .iceCandidateError }
        if level == .error { return .error }
        if level == .warning { return .warning }
        if matches(iceRegex, message) { return .ice }
        if matches(callRegex, message), !matches(socketRegex, message) {
            return matches(mediaRegex, message) ? .media : .call
        }
        if matches(mediaRegex, message) { return .media }
        if matches(connectionRegex, message) { return .connection }
        return .general
    }

    private static let iceRegex = try? NSRegularExpression(
        pattern: "\\bICE\\b|candidate|ice(Connection|Gathering)State|gathering|\\bSTUN\\b|\\bTURN\\b",
        options: [.caseInsensitive])
    private static let mediaRegex = try? NSRegularExpression(
        pattern: "getUserMedia|\\btrack\\b|tracks|\\bmute|unmute|device|microphone|speaker|\\bcamera|RTCPeer|PeerConnection|\\bSDP\\b|localDescription|remoteDescription|\\bstream\\b|\\bmedia\\b|audio",
        options: [.caseInsensitive])
    private static let connectionRegex = try? NSRegularExpression(
        pattern: "socket|connect|login|logged|gateway|REGED|session|token|telnyx_rtc|voice_sdk_id|region|\\bping\\b|keepalive|network",
        options: [.caseInsensitive])
    private static let callRegex = try? NSRegularExpression(
        pattern: "\\bcall\\b|calls\\b|callId|hangup|hang up|invite|answer|\\bbye\\b|attach|ringing|ringback|ringtone|\\bhold\\b|unhold|dtmf|recover",
        options: [.caseInsensitive])
    private static let socketRegex = try? NSRegularExpression(
        pattern: "socket|websocket", options: [.caseInsensitive])

    private static func matches(_ regex: NSRegularExpression?, _ text: String) -> Bool {
        guard let regex = regex else { return false }
        return regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) != nil
    }
}
private struct NativeV2BufferedLog {
    let level: LogLevel
    let message: String
    let category: NativeV2LogCategory
    let timestamp: String
}

/// Shared helpers for the six native-push families
/// (`validation/native-push/inputs/native_push.proto`, contract head
/// 1e88869ac1a5a6555d8e1156d54b674b7b9ea3c2). The SDK maps only what it can genuinely
/// observe; the demo and hosts report their own PushKit/CallKit boundaries through the
/// explicit `TxClient` reporting hooks. Nothing here owns a platform delegate, and no
/// observation blocks, reorders, or delays call processing.
internal enum NativeV2PushObservation {
    /// ISO8601 with fractional seconds, matching `NativeV2Owner.timestamp()`.
    static func isoDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// One identity per actual boundary observation. It survives forwarding, replay and
    /// the per-call fanout copies, and is never a provider delivery proof.
    static func newObservationId() -> String {
        UUID().uuidString.lowercased()
    }

    /// `NativePushContext` fields with unknown values omitted; `nil` when nothing was
    /// observed, so no payload carries fabricated correlation.
    static func context(pushId: String?, provider: String? = nil,
                        providerMessageId: String? = nil, channel: String? = nil,
                        messageKind: String? = nil) -> [String: Any]? {
        var context: [String: Any] = [:]
        if let pushId = pushId { context["push_id"] = pushId }
        if let providerMessageId = providerMessageId { context["provider_message_id"] = providerMessageId }
        if let provider = provider { context["provider"] = provider }
        if let channel = channel { context["channel"] = channel }
        if let messageKind = messageKind { context["message_kind"] = messageKind }
        return context.isEmpty ? nil : context
    }

    /// Parses an optional host-provided `extra` JSON object with object-only
    /// acceptance: the raw text must decode to a top-level JSON object, and nested
    /// bools/numbers/nulls and arrays are preserved verbatim through the freeze.
    /// Malformed, non-object, oversized, or unset input omits `extra` entirely; the
    /// observation itself is unaffected. `extra` is never an alternate source for a
    /// typed field, and it must never carry tokens, credentials, the raw push
    /// payload, or caller PII.
    fileprivate static func parsedExtra(_ json: String?) -> [String: Any]? {
        guard let json = json, !json.isEmpty else { return nil }
        guard json.utf8.count <= 16 * 1024,
              let data = json.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              JSONSerialization.isValidJSONObject(object) else { return nil }
        return object
    }

    /// The SDK-owned `extra` (if any) with a host-provided `extra` merged under it: host
    /// keys fill only what the SDK did not set. nil when neither carries anything.
    static func mergedExtra(_ owned: Any?, host json: String?) -> [String: Any]? {
        let sdk = owned as? [String: Any] ?? [:]
        let merged = sdk.merging(parsedExtra(json) ?? [:], uniquingKeysWith: { current, _ in current })
        return merged.isEmpty ? nil : merged
    }

    /// Merges the correlation with the earlier `incoming_call` delivery of the same
    /// call into the `extra` object: host-provided keys are preserved and
    /// `extra.incoming_push_id` is added only when the correlation is genuinely known.
    /// The result is re-serialized for the typed facade, which applies the same
    /// object-only acceptance as any host-provided `extra`.
    static func extraJsonWithIncomingPushId(_ incomingPushId: String?, hostExtraJson: String?) -> String? {
        var extra = parsedExtra(hostExtraJson) ?? [:]
        if let incomingPushId = incomingPushId, !incomingPushId.isEmpty {
            extra["incoming_push_id"] = incomingPushId
        }
        guard !extra.isEmpty,
              JSONSerialization.isValidJSONObject(extra),
              let data = try? JSONSerialization.data(withJSONObject: extra),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    /// Freezes a payload dictionary into an immutable JSON string at the facade
    /// boundary, before any buffering or queueing, so no mutable Foundation dictionary
    /// crosses threads or is retained. Unrepresentable payloads yield nil and the
    /// observation is skipped without substitution.
    fileprivate static func frozenJSON(_ payload: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    fileprivate static func set(_ payload: inout [String: Any], _ fields: [(String, Any?)]) {
        for (key, value) in fields {
            if let value = value { payload[key] = value }
        }
    }

}

/// Typed payload dictionaries for the six native-push families, shaped exactly as the
/// shared Kotlin models (`NativePushPayloads.kt`) decode them through
/// `AppleV2Values.shared.nativePush(name:json:)`. Optional fields are omitted when the
/// SDK never observed them - an unset value is never zero-guessed, and a measured zero
/// stays present. SDK-owned producers never set `extra`: it is not an alternate source
/// for a typed field, and no payload may carry tokens, credentials, the raw push
/// payload, or caller PII.
internal enum NativeV2PushPayloads {
    /// `PushNotificationPayload` - what happened to the push payload itself.
    static func pushNotification(stage: String, observationSource: String,
                                 push: [String: Any]? = nil, outcome: String? = nil,
                                 reason: String? = nil, durationMs: Double? = nil,
                                 appState: String? = nil,
                                 observationId: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["stage": stage, "observation_source": observationSource]
        NativeV2PushObservation.set(&payload, [("push", push), ("outcome", outcome),
                                               ("reason", reason), ("duration_ms", durationMs),
                                               ("app_state", appState), ("observation_id", observationId)])
        return payload
    }

    /// `CallNotificationPayload` - how the call was presented, and what came of it.
    static func callNotification(stage: String, observationSource: String,
                                 push: [String: Any]? = nil, surface: String? = nil,
                                 uiOwner: String? = nil, customUi: Bool? = nil,
                                 action: String? = nil, actionId: String? = nil,
                                 outcome: String? = nil, reason: String? = nil,
                                 durationMs: Double? = nil,
                                 instrumentation: [String: Any]? = nil,
                                 observationId: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["stage": stage, "observation_source": observationSource]
        NativeV2PushObservation.set(&payload, [("push", push), ("surface", surface),
                                               ("ui_owner", uiOwner), ("custom_ui", customUi),
                                               ("action", action), ("action_id", actionId),
                                               ("outcome", outcome), ("reason", reason),
                                               ("duration_ms", durationMs),
                                               ("instrumentation", instrumentation),
                                               ("observation_id", observationId)])
        return payload
    }

    /// `NativeNotificationInstrumentation` - declared coverage, never runtime success.
    static func instrumentation(receipt: String? = nil, presentation: String? = nil,
                                actions: String? = nil, dismissal: String? = nil) -> [String: Any] {
        var value: [String: Any] = [:]
        NativeV2PushObservation.set(&value, [("receipt", receipt), ("presentation", presentation),
                                             ("actions", actions), ("dismissal", dismissal)])
        return value
    }

    /// `PushAttachmentPayload` - what the SDK did with the expected call invite.
    static func attachment(stage: String, observationSource: String,
                           push: [String: Any]? = nil, outcome: String? = nil,
                           reason: String? = nil, durationMs: Double? = nil,
                           errorCode: String? = nil, attemptId: String? = nil,
                           observationId: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["stage": stage, "observation_source": observationSource]
        NativeV2PushObservation.set(&payload, [("push", push), ("outcome", outcome), ("reason", reason),
                                               ("duration_ms", durationMs), ("error_code", errorCode),
                                               ("attempt_id", attemptId), ("observation_id", observationId)])
        return payload
    }

    /// `CallActionPayload` - the requested answer/decline/end at the SDK boundary.
    /// The result of the action is the normal call_state and call_ended events; there
    /// is no second state machine and no outcome field here.
    static func callAction(action: String, observationSource: String,
                           push: [String: Any]? = nil, interactionSource: String? = nil,
                           observationId: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["action": action, "observation_source": observationSource]
        NativeV2PushObservation.set(&payload, [("push", push), ("interaction_source", interactionSource),
                                               ("observation_id", observationId)])
        return payload
    }

    /// `PushRegistrationPayload` - credential and registration state as observed.
    /// Tokens, token hashes or fingerprints are never recorded in any field.
    static func registration(state: String, observationSource: String,
                             provider: String? = nil, outcome: String? = nil,
                             reason: String? = nil, errorCode: String? = nil,
                             observationId: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["state": state, "observation_source": observationSource]
        NativeV2PushObservation.set(&payload, [("provider", provider), ("outcome", outcome),
                                               ("reason", reason), ("error_code", errorCode),
                                               ("observation_id", observationId)])
        return payload
    }

    /// `PushDiagnosticPayload` - platform-specific, deliberately scoped diagnostics.
    /// `fcm_messages_deleted` is Android-only and is never emitted by the iOS SDK.
    static func diagnostic(kind: String, observationSource: String,
                           outcome: String? = nil, reason: String? = nil,
                           durationMs: Double? = nil, errorCode: String? = nil,
                           action: String? = nil, push: [String: Any]? = nil,
                           observationId: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["kind": kind, "observation_source": observationSource]
        let typedAction = diagnosticAction(action)
        NativeV2PushObservation.set(&payload, [("outcome", outcome), ("reason", reason),
                                               ("duration_ms", durationMs), ("error_code", errorCode),
                                               ("action", typedAction), ("push", push),
                                               ("observation_id", observationId)])
        // Any other CallKit action (CXStartCallAction is `start`) has no NativeCallAction
        // value: sent as `action`, the record fails its typed encode and the proxy drops
        // it after it took a sequence number. It rides as a bounded extra fact instead.
        if typedAction == nil, let other = action?.lowercased(),
           other.range(of: "^[a-z][a-z_]{0,31}$", options: .regularExpression) != nil {
            payload["extra"] = ["callkit_action": other]
        }
        return payload
    }

    /// `PushDiagnosticPayload.action`: ANSWER, DECLINE or END only (native_push.proto).
    static func diagnosticAction(_ action: String?) -> String? {
        guard let action = action?.lowercased(), ["answer", "decline", "end"].contains(action) else { return nil }
        return action
    }
}

internal final class CallReportV2 {
    let sdkInstanceId = UUID().uuidString.lowercased()
    /// The SDK client's creation time. `session_timings.time_to_ready_ms` measures
    /// the whole first connection from here, the app's wait included (JS parity:
    /// the telemetry timer starts at client construction, not at socket start).
    private let creationStartedAt = ProcessInfo.processInfo.systemUptime
    private let ownerLock = NSRecursiveLock()
    private var nativeOwner: AnyObject?
    private var pendingLogs: [NativeV2BufferedLog] = []
    private var pendingFacts: [(fact: String, fields: [String: Any], timestamp: String, shared: Bool)] = []
    private var pendingNativePush: [(String, String, String, CallReportV2Call?)] = []
    private var pendingPushReceipts: [(String, String)] = []
    /// The current connect cycle's `reattached_sessions` from the server's
    /// CLIENT_READY. Consumed by the next clientReady and then cleared; never
    /// replayed into a replacement owner, so a stale cycle cannot fabricate one.
    private var pendingReattachedCallIds: [String] = []
    private var owner: AnyObject? {
        get { ownerLock.lock(); defer { ownerLock.unlock() }; return nativeOwner }
        set {
            ownerLock.lock(); defer { ownerLock.unlock() }
            nativeOwner = newValue
            #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
            if #available(iOS 13.0, *), let owner = newValue as? NativeV2Owner {
                let facts = pendingLogs; pendingLogs.removeAll()
                for fact in facts { owner.recordLog(fact) }
                let nativeFacts = pendingFacts; pendingFacts.removeAll()
                for pending in nativeFacts {
                    owner.nativeFact(pending.fact, fields: pending.fields, timestamp: pending.timestamp, shared: pending.shared)
                }
                let nativePushEvents = pendingNativePush; pendingNativePush.removeAll()
                for (name, json, timestamp, target) in nativePushEvents {
                    if let target = target {
                        // Explicit known-call intent: drop rather than fall back to the
                        // SDK-wide fanout when the capture is gone.
                        guard let nativeTarget = target.native as? NativeV2Call else { continue }
                        owner.nativePushEvent(name: name, json: json, timestamp: timestamp,
                                              target: nativeTarget)
                    } else {
                        owner.nativePushEvent(name: name, json: json, timestamp: timestamp,
                                              target: nil)
                    }
                }
            }
            #endif
        }
    }
    func recordLog(level: LogLevel, message: String) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            guard message.utf8.count <= 64 * 1024 else { return }
            let fact = NativeV2BufferedLog(level: level, message: message,
                category: NativeV2LogCategory.categorize(level: level, message: message),
                timestamp: NativeV2Owner.timestamp())
            ownerLock.lock(); defer { ownerLock.unlock() }
            guard telemetryAllowed else { return }
            if let owner = nativeOwner as? NativeV2Owner { owner.recordLog(fact) }
            else if pendingLogs.count < 256 { pendingLogs.append(fact) }
        }
        #endif
    }
    private let sequence = NativeV2Sequence()
    private var telemetryAllowed = true
    private var serverDisabled = false
    private var ownerGeneration = UUID()
    private var creationDurationMs: Double?
    private var emittedCreation = false
    private var emittedCreationStarted = false
    #if DEBUG
    /// Test seam: when set before an owner is created, the owner's own NWPathMonitor
    /// never starts, so tests drive the network facts only through the facade without
    /// monitor interleaving.
    internal static var disablePathMonitorForTesting = false
    #endif
    func created(durationMs: Double) { creationDurationMs = max(0, durationMs) }
    private func emitCreatedIfNeeded() {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), !emittedCreation, let duration = creationDurationMs,
           let owner = owner as? NativeV2Owner {
            emittedCreation = true
            owner.created(durationMs: duration, sdkId: sdkInstanceId)
        }
        #endif
    }
    var isEnabled: Bool { owner != nil }
    var canUpload: Bool {
        ownerLock.lock(); defer { ownerLock.unlock() }
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let owner = nativeOwner as? NativeV2Owner {
            return telemetryAllowed && !serverDisabled && !owner.captureOnly
        }
        #endif
        return false
    }
    private func disableFromServer(generation: UUID) {
        ownerLock.lock(); defer { ownerLock.unlock() }
        guard ownerGeneration == generation else { return }
        serverDisabled = true; telemetryAllowed = false
        pendingLogs.removeAll(); pendingFacts.removeAll(); pendingNativePush.removeAll(); pendingPushReceipts.removeAll(); pendingReattachedCallIds.removeAll()
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (nativeOwner as? NativeV2Owner)?.stop() }
        #endif
        nativeOwner = nil
    }
    func pushReceived(callId: String, timestamp: String) {
        ownerLock.lock(); defer { ownerLock.unlock() }
        guard telemetryAllowed else { return }
        if pendingPushReceipts.count == 64 { pendingPushReceipts.removeFirst() }
        pendingPushReceipts.append((callId, timestamp))
    }
    func emitPushReceipts(callId: String, originId: String) {
        ownerLock.lock(); defer { ownerLock.unlock() }
        let receipts = pendingPushReceipts.filter { $0.0 == callId }
        pendingPushReceipts.removeAll { $0.0 == callId }
        for (_, timestamp) in receipts {
            nativeFact("push_received", fields: ["call_id": callId, "origin_id": originId, "provider": "apns"], timestamp: timestamp)
        }
    }
    /// A coded `error` event raised from a real `TxError` (name/code/message), not
    /// a log mirror. The log path (`recordLog`) keeps its own mirroring; this is
    /// the typed path for the errors the SDK hands to the app. `recordInReport: false`
    /// keeps the app-facing error while skipping the V2 record (used when every call
    /// already recorded its own terminal network_lost and the client-level error would
    /// land call-less right after `call_ended`).
    func error(_ error: TxError, isFatal: Bool = false, recordInReport: Bool = true, rpcId: String? = nil,
               call: CallReportV2Call? = nil) {
        guard recordInReport else { return }
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            (owner as? NativeV2Owner)?.error(error, isFatal: isFatal, call: call?.native as? NativeV2Call, rpcId: rpcId)
        }
        #endif
    }
    /// A coded socket-stage `error` (45002/45003/48001) recorded on the report only,
    /// fanned out to every live call (call-less when none is live).
    func socketError(_ code: NativeV2SocketErrorCode) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            (owner as? NativeV2Owner)?.socketError(code)
        }
        #endif
    }
    /// `shared` stamps the fact with every live call, like the other shared session facts.
    func nativeFact(_ fact: String, fields: [String: Any] = [:], timestamp: String? = nil, shared: Bool = false) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            ownerLock.lock(); defer { ownerLock.unlock() }
            guard telemetryAllowed else { return }
            let observedAt = timestamp ?? NativeV2Owner.timestamp()
            if let owner = nativeOwner as? NativeV2Owner { owner.nativeFact(fact, fields: fields, timestamp: observedAt, shared: shared) }
            else if pendingFacts.count < 256 { pendingFacts.append((fact, fields, observedAt, shared)) }
        }
        #endif
    }

    /// Typed native-push ingress for the six families. The payload dictionary is
    /// frozen into an immutable JSON string here, before the facade buffers anything,
    /// so no mutable Foundation dictionary crosses threads or is retained; the shared
    /// Kotlin factory `AppleV2Values.shared.nativePush(name:json:)` validates and
    /// decodes the text inside the serialized owner queue. The observation time is the
    /// caller-supplied callback time, captured before any async work. When the caller
    /// supplies an explicit call target, the observation is attributed to that call's
    /// own lease; a target without a live lease is dropped inside the queue rather
    /// than falling back to the SDK-wide fanout. An optional `extraJson` is merged
    /// into the payload here, before the immutable freeze: object-only JSON whose
    /// nested bools/numbers/nulls and arrays survive verbatim; malformed or
    /// non-object input omits `extra` without affecting the observation. No
    /// Foundation dictionary ever crosses into Kotlin - the frozen JSON text is the
    /// only thing the shared factory decodes.
    func nativePushEvent(_ name: String, payload: [String: Any], timestamp: String? = nil,
                         target: CallReportV2Call? = nil, extraJson: String? = nil) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            ownerLock.lock(); defer { ownerLock.unlock() }
            guard telemetryAllowed else { return }
            let observedAt = timestamp ?? NativeV2Owner.timestamp()
            var payload = payload
            // A host-provided `extra` merges under any SDK-owned keys (SDK-owned stays).
            payload["extra"] = NativeV2PushObservation.mergedExtra(payload["extra"], host: extraJson)
            guard let json = NativeV2PushObservation.frozenJSON(payload) else { return }
            let nativeTarget = target?.native as? NativeV2Call
            // Explicit known-call intent is preserved: when the caller supplied a call
            // target but its capture is missing, the observation is dropped here and
            // when flushing pending records - it is never degraded into the SDK-wide
            // fanout. Only a genuinely unknown target (nil) may fan out SDK-wide.
            if target != nil && nativeTarget == nil { return }
            if let owner = nativeOwner as? NativeV2Owner {
                owner.nativePushEvent(name: name, json: json, timestamp: observedAt,
                                      target: nativeTarget)
            } else if pendingNativePush.count < 64 {
                pendingNativePush.append((name, json, observedAt, target))
            }
        }
        #endif
    }

    func configure(_ config: TxConfig, environment: String, iceServers: [RTCIceServer] = [], region: String = Region.auto.rawValue) {
        ownerLock.lock(); defer { ownerLock.unlock() }
        telemetryAllowed = config.enableCallReportsV2 && !serverDisabled
        if !telemetryAllowed {
            pendingLogs.removeAll(); pendingFacts.removeAll(); pendingNativePush.removeAll(); pendingPushReceipts.removeAll(); pendingReattachedCallIds.removeAll()
        }
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            if !telemetryAllowed {
                if let owner = owner as? NativeV2Owner { owner.stop() }
                owner = nil; return
            }
            if let existing = owner as? NativeV2Owner,
               existing.environment != environment || existing.captureOnly != config.captureCallReportsV2Only || existing.endpointUrl != config.callReportsV2Endpoint || !existing.matchesCredentials(config) {
                existing.stop(); owner = nil
            }
            if owner == nil {
                ownerGeneration = UUID()
                let generation = ownerGeneration
                owner = NativeV2Owner(id: sdkInstanceId, config: config, environment: environment, sequence: sequence,
                    creationStartedAt: creationStartedAt,
                    onDisabled: { [weak self] in self?.disableFromServer(generation: generation) })
            }
            if !emittedCreationStarted, let owner = owner as? NativeV2Owner {
                emittedCreationStarted = true; owner.creationStarted(config, iceServers: NativeV2RtpFacts.iceServerRows(iceServers), region: region)
            }
            emitCreatedIfNeeded()
            (owner as? NativeV2Owner)?.configure(config, iceServers: NativeV2RtpFacts.iceServerRows(iceServers), region: region)
        }
        #endif
    }
    func capturedFrames(_ completion: @escaping ([String]) -> Void) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let owner = owner as? NativeV2Owner {
            owner.enqueue { done in owner.runtime.capturedFrames { frames, _ in completion(frames ?? []); done() } }
            return
        }
        #endif
        completion([])
    }
    func signaling(_ text: String, outbound: Bool) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let owner = owner as? NativeV2Owner {
            if outbound, let request = Self.dialogRequest(text) { noteRequestCall(rpcId: request.rpcId, callId: request.callId) }
            owner.signaling(text, outbound: outbound)
        }
        #endif
    }
    /// Outbound dialog requests by rpc id -> their `dialogParams.callID` (bounded), so an
    /// error reply can be attributed to the call whose request it answers, also after that
    /// call is gone (e.g. trickle candidates answered "Session not found" after BYE).
    private var requestCallIds: [String: String] = [:]
    private var requestCallIdOrder: [String] = []
    private static let requestCallIdLimit = 256
    private func noteRequestCall(rpcId: String, callId: String) {
        ownerLock.lock(); defer { ownerLock.unlock() }
        if requestCallIds[rpcId] == nil {
            requestCallIdOrder.append(rpcId)
            if requestCallIdOrder.count > Self.requestCallIdLimit { requestCallIds.removeValue(forKey: requestCallIdOrder.removeFirst()) }
        }
        requestCallIds[rpcId] = callId
    }
    /// The `dialogParams.callID` of the outbound request with this rpc id, if one was sent.
    func requestCallId(rpcId: String?) -> String? {
        guard let rpcId = rpcId, !rpcId.isEmpty else { return nil }
        ownerLock.lock(); defer { ownerLock.unlock() }
        return requestCallIds[rpcId]
    }
    /// The rpc id and `params.dialogParams.callID` of an outbound JSON-RPC request; nil for
    /// replies, call-less requests and non-JSON text.
    static func dialogRequest(_ text: String) -> (rpcId: String, callId: String)? {
        guard text.contains("\"dialogParams\""), let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["method"] is String, let rpcId = object["id"] as? String, !rpcId.isEmpty,
              let params = object["params"] as? [String: Any],
              let dialog = params["dialogParams"] as? [String: Any],
              let callId = dialog["callID"] as? String, !callId.isEmpty else { return nil }
        return (rpcId, callId)
    }
    func context(voiceSdkId: String?, sessionId: String?) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.context(voiceSdkId: voiceSdkId, sessionId: sessionId) }
        #endif
    }
    func gateway(_ state: GatewayStates) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.gateway(state) }
        #endif
    }
    func gatewayCheckStarted(id: String) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.gatewayCheckStarted(id: id) }
        #endif
    }
    func gatewayCheckResult(_ state: GatewayStates, id: String, params: [String: Any]? = nil) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.gatewayCheckResult(state, id: id, params: params) }
        #endif
    }
    func inputDevice(id: String, label: String) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.inputDevice(id: id, label: label) }
        #endif
    }
    func network(_ state: NetworkMonitor.NetworkState) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.network(state) }
        #endif
    }
    func outputDevice(id: String, label: String) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.outputDevice(id: id, label: label) }
        #endif
    }
    func ready() {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.clientReady() }
        #endif
    }
    /// The server's `reattached_sessions` list from the CLIENT_READY message.
    /// Only string entries survive, matching the JS `reattachedSessions`.
    func reattachedSessions(_ sessions: [Any]?) {
        let ids: [String] = (sessions ?? []).compactMap { $0 as? String }
        ownerLock.lock(); defer { ownerLock.unlock() }
        guard telemetryAllowed else { return }
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            if let owner = nativeOwner as? NativeV2Owner { owner.reattachedSessions(ids) }
            else { pendingReattachedCallIds = ids }
        }
        #endif
    }
    func begin(id: String, outbound: Bool, reattach: Bool, trickleIce: Bool, forceRelay: Bool, iceServerCount: Int, legId: String? = nil, sessionId: String? = nil, telemetryCallOptions: [String: Any]? = nil) -> CallReportV2Call {
        let call = CallReportV2Call()
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let owner = owner as? NativeV2Owner {
            call.native = owner.begin(id: id, outbound: outbound, reattach: reattach, trickleIce: trickleIce, forceRelay: forceRelay, iceServerCount: iceServerCount, legId: legId, sessionId: sessionId, callOptions: telemetryCallOptions)
        }
        #endif
        return call
    }
    func anonymous(environment: String) {
        guard telemetryAllowed else { return }
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            ownerGeneration = UUID()
            (owner as? NativeV2Owner)?.stop()
            owner = NativeV2Owner(id: sdkInstanceId, config: TxConfig(sipUser: "", password: ""),
                                  environment: environment, sequence: sequence, anonymous: true,
                                  creationStartedAt: creationStartedAt)
            emitCreatedIfNeeded()
        }
        #endif
    }
    func socketStarted(url: URL) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.socketStarted(url: url.absoluteString) }
        #endif
    }
    func socketClosed(code: Int?, local: Bool, reconnect: Bool, transportError: Bool = false,
                      close: NativeV2SocketClose? = nil) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            (owner as? NativeV2Owner)?.socketClosed(code: code, local: local, reconnect: reconnect,
                                                    transportError: transportError, close: close)
        }
        #endif
    }
    func opened() {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.opened() }
        #endif
    }
    func suspend() {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.suspend() }
        #endif
    }
    /// Disconnect flush: the teardown hangups just queued the terminal `call_ended`
    /// records. Park the sender only after they had a bounded transmit window, under a
    /// UIKit background task so iOS does not suspend the process before the last frame
    /// actually leaves the device (the decline gap: a parked sender keeps the frame in
    /// the queue until a reconnect that never comes).
    func suspendAfterTerminalFlush() {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.suspendAfterTerminalFlush() }
        #endif
    }
    #if DEBUG
    /// Test-only observation of each disconnect-park decision of the live owner.
    internal func observeDisconnectParkForTesting(_ observer: @escaping (V2DisconnectParkPolicy.Decision) -> Void) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.parkDecisionObserverForTesting = observer }
        #endif
    }
    /// Test-only ingress observation of the live owner: the queued count and the
    /// drop counter of its bounded queue.
    internal func ingressStateForTesting() -> (queued: Int, drops: Int64)? {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { return (nativeOwner as? NativeV2Owner)?.ingressStateForTesting() }
        #endif
        return nil
    }
    /// Test-only drain barrier on the live owner: the queued operation blocks
    /// until `release` runs, so a test can fill the queue deterministically.
    internal func enqueueTestBarrier(_ release: @escaping () -> Void) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.enqueueTestBarrier(release) }
        #endif
    }
    /// Test-only trivial operation on the live owner: occupies the bounded queue
    /// without a runtime round trip, so a test can fill it to the cap cheaply.
    internal func enqueueNoOpForTesting() {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (owner as? NativeV2Owner)?.enqueueNoOpForTesting() }
        #endif
    }
    /// Test-only drain completion on the live owner: the completion runs when the
    /// owner queue has fully drained - every queued operation completed and any
    /// overflow-drop report observed. Without a live owner there is nothing to drain.
    internal func whenDrainedForTesting(_ completion: @escaping () -> Void) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            guard let owner = owner as? NativeV2Owner else { completion(); return }
            owner.whenDrainedForTesting(completion)
            return
        }
        #endif
        completion()
    }
    #endif
}

private final class NativeV2Sequence {
    private let lock = NSLock()
    private var value: Int64 = 0
    func next() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}

/// One bounded UIKit background task. Extension processes cannot hold background tasks,
/// so the begin is skipped there and the returned identifier stays `.invalid`.
private enum V2BackgroundTask {
    static func begin(_ name: String, expiryHandler: @escaping () -> Void) -> UIBackgroundTaskIdentifier {
        guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return .invalid }
        return UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiryHandler)
    }

    static func end(_ id: UIBackgroundTaskIdentifier) {
        guard id != UIBackgroundTaskIdentifier.invalid else { return }
        let work = { UIApplication.shared.endBackgroundTask(id) }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

/// Holds a UIKit background task while the terminal V2 flush is pending so the final
/// frame is captured (and given a bounded transmit window) before iOS suspends the app.
/// The hold starts when the finish chain is entered; when the chain completes, the
/// runtime's sender gets a short grace, then the task ends. UIKit's own expiry bounds
/// the hold regardless.
private final class V2TerminalFlushBackgroundHold {
    /// Short bounded window for the runtime's sender to transmit the captured terminal
    /// frame after the capture chain completes.
    static let transmitGrace: TimeInterval = 1.5

    private let lock = NSLock()
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var graceScheduled = false

    init() {
        identifier = V2BackgroundTask.begin("TelnyxRTC.CallReportV2.terminalFlush") { [weak self] in
            self?.endNow()
        }
    }

    /// Called when the flush chain completes: schedule the bounded transmit grace, then
    /// end the background task.
    func release() {
        lock.lock()
        guard !graceScheduled else {
            lock.unlock()
            return
        }
        graceScheduled = true
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.transmitGrace) { [weak self] in
            self?.endNow()
        }
    }

    private func endNow() {
        lock.lock()
        let id = identifier
        identifier = UIBackgroundTaskIdentifier.invalid
        lock.unlock()
        V2BackgroundTask.end(id)
    }
}

/// When the disconnect flush may park the V2 sender. Records still pending (the
/// terminal `call_ended` of a call that ended while offline) keep it unparked so its own
/// retries deliver them once the network returns, up to a bound; records that just left
/// the queue get one more transmit window before the park closes the transport.
internal enum V2DisconnectParkPolicy {
    enum Decision: Equatable { case park, wait, linger }
    static let pollInterval: TimeInterval = 2
    static let undeliveredMaxWait: TimeInterval = 300

    static func decide(
        pendingCount: Int,
        sendsToServer: Bool,
        sawUndelivered: Bool,
        now: TimeInterval,
        deadline: TimeInterval
    ) -> Decision {
        guard sendsToServer, now < deadline else { return .park }
        if pendingCount > 0 { return .wait }
        return sawUndelivered ? .linger : .park
    }
}

internal final class CallReportV2Call {
    fileprivate var native: AnyObject?
    var isEnabled: Bool { native != nil }
    func recordLog(level: LogLevel, message: String) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call {
            guard message.utf8.count <= 64 * 1024 else { return }
            call.owner.recordLog(NativeV2BufferedLog(level: level, message: message,
                category: NativeV2LogCategory.categorize(level: level, message: message),
                timestamp: NativeV2Owner.timestamp()), call: call)
        }
        #endif
    }
    func nativeFact(_ fact: String, fields: [String: Any]) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call { call.owner.nativeFact(fact, fields: fields, call: call) }
        #endif
    }
    /// Typed native-push ingress attributed to this call's own lease. The payload is
    /// frozen into immutable JSON before anything else; when this call has no live
    /// capture the observation is dropped (known-call intent is never degraded into the
    /// SDK-wide fanout), and when the owner is live the lease check inside the owner
    /// queue drops stale targets. Mirrors the facade path exactly.
    func nativePushEvent(_ name: String, payload: [String: Any], timestamp: String? = nil,
                         extraJson: String? = nil) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) {
            var payload = payload
            payload["extra"] = NativeV2PushObservation.mergedExtra(payload["extra"], host: extraJson)
            guard let json = NativeV2PushObservation.frozenJSON(payload),
                  let target = native as? NativeV2Call else { return }
            target.owner.nativePushEvent(name: name, json: json,
                                         timestamp: timestamp ?? NativeV2Owner.timestamp(),
                                         target: target)
        }
        #endif
    }
    func bind(legId: String?, sessionId: String?) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call {
            call.owner.enqueue { done in
                if let legId = legId { call.legId = legId }
                if let sessionId = sessionId { call.sessionId = sessionId }
                done()
            }
        }
        #endif
    }
    func milestone(_ milestone: CallTimingMilestone, elapsed: Double) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (native as? NativeV2Call)?.milestone(milestone, elapsed: elapsed) }
        #endif
    }
    func candidate(_ candidate: RTCIceCandidate, remote: Bool = false) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (native as? NativeV2Call)?.candidate(candidate, remote: remote) }
        #endif
    }
    func warning(code: Double, name: String) {
        warning(code: code, name: name, extra: nil)
    }
    /// A `call_warning` with the JS `warningPayload` extra (the SDK name and message,
    /// plus the event's own fields such as the recovery `reason`/`source`).
    func warning(code: Double, name: String, extra: [String: Any]?) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call {
            let timestamp = NativeV2Owner.timestamp()
            call.owner.enqueue { done in
                call.owner.observe(EventPayload.CallWarning(value: CallWarningPayload(code: code, name: name, metric: nil, value: nil, threshold: nil,
                    extra: NativeV2RawCallOptions.kotlinOptions(extra ?? [:]))),
                    call: call, timestamp: timestamp, done: done)
            }
        }
        #endif
    }
    func iceState(_ state: RTCIceConnectionState, peerConnectionState: RTCPeerConnectionState) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (native as? NativeV2Call)?.iceState(state, peerConnectionState: peerConnectionState) }
        #endif
    }
    /// JS `_checkPeerState`: the aggregated peer-connection state rides on
    /// `call_peer_state_changed` next to the ICE state, with the previous values for the
    /// states that changed since the last event.
    func peerConnectionState(_ state: RTCPeerConnectionState, iceState: RTCIceConnectionState) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (native as? NativeV2Call)?.peerConnectionState(state, iceState: iceState) }
        #endif
    }
    /// JS `media_permission`: the microphone permission answer for one call attempt,
    /// stamped with this call's call_id. A denial carries the 42001 error info.
    func mediaPermission(granted: Bool, afterRecovery: Bool) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call {
            call.owner.mediaPermission(granted: granted, afterRecovery: afterRecovery, call: call)
        }
        #endif
    }
    /// A coded call-scoped `error` event recorded on this call's report only (E5).
    func error(_ info: ErrorInfo, isFatal: Bool) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call {
            call.owner.error(info, isFatal: isFatal, call: call)
        }
        #endif
    }
    func state(_ state: CallState, peer: RTCPeerConnection? = nil) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call {
            call.state(state, peer: NativeV2PeerStates.read(peer))
        }
        #endif
    }
    /// JS parity: the invite reply moves Requesting → Trying exactly once.
    func inviteReply(peer: RTCPeerConnection? = nil) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let call = native as? NativeV2Call {
            call.inviteReply(peer: NativeV2PeerStates.read(peer))
        }
        #endif
    }
    func start(peer: RTCPeerConnection?) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (native as? NativeV2Call)?.start(peer) }
        #endif
    }
    /// The SDK is about to close this call's peer for a recovery reattach (JS
    /// `noteHangup` before the connection closes): the peer states and the final
    /// statistics are read now, while the peer is still open, and sampling stops.
    func peerClosing(_ peer: RTCPeerConnection?) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (native as? NativeV2Call)?.peerClosing(peer) }
        #endif
    }
    /// JS `icegatheringstatechange`: the owning peer began gathering, starting the
    /// `ice_candidate.since_gathering_started_ms` anchor.
    func gathering(_ state: RTCIceGatheringState) {
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *) { (native as? NativeV2Call)?.gathering(state) }
        #endif
    }
    /// Final statistics are requested before disposal. A 500ms bound keeps teardown nonblocking.
    /// The finish is terminal: the completion runs once, so the call state machine driven by
    /// the caller receives a single terminal event. While a final V2 flush is pending and a
    /// live native capture exists, the chain runs under a bounded UIKit background task so the
    /// terminal frame is captured (and uploaded) before iOS suspends the app.
    func finish(peer: RTCPeerConnection?, reason: CallTerminationReason?, local: Bool = false,
                sdkInitiated: Bool = false, remoteBye: Bool = false, initiator: String? = nil,
                completion: @escaping () -> Void) {
        #if DEBUG
        finishRequestCount += 1
        #endif
        #if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
        if #available(iOS 13.0, *), let native = native as? NativeV2Call {
            guard !didFinish else { return }
            didFinish = true
            let hold = V2TerminalFlushBackgroundHold()
            // JS `noteHangup`: the peer states are frozen when the end starts, before
            // the final stats read and the peer disposal.
            native.finish(peer: peer, reason: reason, local: local, sdkInitiated: sdkInitiated, remoteBye: remoteBye,
                          initiator: initiator, hangupPeer: NativeV2PeerStates.read(peer)) {
                hold.release()
                completion()
            }
            return
        }
        #endif
        guard !didFinish else { return }
        didFinish = true
        completion()
    }
    private var didFinish = false
    /// Test-only observation of the terminal flush boundary: a push-pending call that is
    /// cancelled before answer must reach this exactly once.
    #if DEBUG
    internal private(set) var finishRequestCount = 0
    #endif
}

/// Startup provenance facts for the sdk_creation_started / sdk_created `extra`
/// (contract `extra` is stored whole and is never parsed by the report). Only facts
/// this client can actually read: the Apple manufacturer, a genuine hardware product
/// identifier when one exists, the OS version, the host app's own bundle identity and
/// versions, and the SDK's own provenance. Anything unavailable, blank, or a simulator
/// pseudo-identifier is omitted, never guessed. No device name, serial, UDID,
/// identifierForVendor, advertising ID, MAC address, or bundle secrets.
internal struct NativeV2StartupFacts: Equatable {
    let manufacturer: String?
    let model: String?
    let simulator: Bool
    let osVersion: String?
    let appPackage: String?
    let appVersionName: String?
    let appVersionBuild: String?
    let sdkVersion: String?
    let sdkBuildDebug: Bool?

    func toJson() -> [String: Any] {
        var startup: [String: Any] = [:]
        var device: [String: Any] = [:]
        if let manufacturer = manufacturer { device["manufacturer"] = manufacturer }
        if let model = model { device["model"] = model }
        if simulator { device["simulator"] = true }
        if !device.isEmpty { startup["device"] = device }
        if let osVersion = osVersion { startup["os"] = ["version": osVersion] }
        var app: [String: Any] = [:]
        if let appPackage = appPackage { app["package"] = appPackage }
        if let appVersionName = appVersionName { app["version_name"] = appVersionName }
        // iOS CFBundleVersion is a string (Android's integer code does not exist here).
        if let appVersionBuild = appVersionBuild { app["version_build"] = appVersionBuild }
        if !app.isEmpty { startup["app"] = app }
        var sdk: [String: Any] = [:]
        if let sdkVersion = sdkVersion { sdk["version"] = sdkVersion }
        if let sdkBuildDebug = sdkBuildDebug { sdk["build_debug"] = sdkBuildDebug }
        if !sdk.isEmpty { startup["sdk"] = sdk }
        return ["startup": startup]
    }

    /// Reads the live facts from the host environment; every failure means omission.
    static func read(bundle: Bundle = .main,
                     sdkVersion: String = Message.SDK_VERSION,
                     debugBuild: Bool,
                     simulator: Bool,
                     machine: String) -> NativeV2StartupFacts {
        let model = simulator ? nil : Self.genuineAppleModel(machine)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let info = bundle.infoDictionary
        return NativeV2StartupFacts(
            manufacturer: "Apple",
            model: model,
            simulator: simulator,
            osVersion: osVersion,
            appPackage: trimmed(bundle.bundleIdentifier),
            appVersionName: trimmed(info?["CFBundleShortVersionString"] as? String),
            appVersionBuild: trimmed(info?["CFBundleVersion"] as? String),
            sdkVersion: trimmed(sdkVersion),
            sdkBuildDebug: debugBuild)
    }

    /// A simulator's `hw.machine` (arm64/x86_64) is not a device identifier and never
    /// becomes one; only genuine Apple hardware product identifiers are reported.
    private static func genuineAppleModel(_ machine: String) -> String? {
        let prefixes = ["iPhone", "iPad", "iPod", "Mac", "AppleTV", "Watch", "AudioAccessory", "iBridge"]
        return prefixes.first(where: { machine.hasPrefix($0) }).map { _ in machine }
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

/// JS `sdk_created.extra` media facts, measured once at SDK creation from the existing
/// SDK/system context: the microphone and camera permission answer (JS vocabulary
/// `granted`/`denied`/`prompt`, read - never requested), the audio devices in use
/// (inputs from the available inventory, outputs from the current route) and the
/// WebRTC RTP capabilities from the shared factory. Every failure means omission;
/// nothing is requested, activated, or synthesized. Pure shaping helpers stay
/// parameterized so the tests can pin the producer shape.
internal enum NativeV2StartupMedia {
    static let maxDevices = 32
    static let maxCodecs = 48
    static let maxHeaderExtensions = 32
    static let maxText = 256

    private static func clipped(_ value: String?) -> String? {
        guard let value = value, !value.isEmpty else { return nil }
        return String(value.prefix(maxText))
    }

    /// `AVAudioSession.RecordPermission` as the JS permission state.
    static func microphonePermission(_ permission: AVAudioSession.RecordPermission) -> String? {
        switch permission {
        case .granted: return "granted"
        case .denied: return "denied"
        case .undetermined: return "prompt"
        @unknown default: return nil
        }
    }

    /// `AVCaptureDevice.authorizationStatus(for: .video)` as the JS permission state.
    static func cameraPermission(_ status: AVAuthorizationStatus) -> String? {
        switch status {
        case .authorized: return "granted"
        case .denied, .restricted: return "denied"
        case .notDetermined: return "prompt"
        @unknown default: return nil
        }
    }

    /// JS `MediaDeviceInfo` shape: `device_id`, `kind` (`audioinput`/`audiooutput`)
    /// and `label`, deduplicated by device id and bounded like Android.
    static func deviceRows(inputs: [(id: String, label: String)],
                           outputs: [(id: String, label: String)]) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var seen = Set<String>()
        for (kind, entries) in [("audioinput", inputs), ("audiooutput", outputs)] {
            for entry in entries where !entry.id.isEmpty {
                guard !seen.contains(entry.id) else { continue }
                guard rows.count < maxDevices else { return rows }
                seen.insert(entry.id)
                guard let deviceId = clipped(entry.id), let label = clipped(entry.label) else { continue }
                rows.append(["device_id": deviceId, "kind": kind, "label": label])
            }
        }
        return rows
    }

    /// JS `RTCRtpCapabilities.codec`: `mime_type`, `clock_rate`, `channels`, `sdp_fmtp_line`.
    /// The row is omitted when the MIME type is missing or blank; finite numbers only.
    static func codecRow(mime: String?, clock: Double?, channels: Double?,
                         parameters: [String: String]) -> [String: Any]? {
        guard let mime = clipped(mime) else { return nil }
        var row: [String: Any] = ["mime_type": mime]
        if let clock = clock, clock.isFinite { row["clock_rate"] = clock }
        if let channels = channels, channels.isFinite { row["channels"] = channels }
        let fmtp = parameters
            .map { "\($0)=\($1)" }
            .sorted()
            .joined(separator: ";")
        if let fmtp = clipped(fmtp) { row["sdp_fmtp_line"] = fmtp }
        return row
    }

    /// One direction's capabilities: `codecs` and `header_extensions` (arrays even when
    /// empty, mirroring the Android producer); absent only when the read failed.
    static func capabilityRows(codecs: [[String: Any]], headerExtensions: [String]) -> [String: Any] {
        ["codecs": codecs, "header_extensions": headerExtensions]
    }

    /// All four directions; the whole `rtp_capabilities` is omitted when none read.
    static func rtpCapabilities(audioSend: [String: Any]?, audioReceive: [String: Any]?,
                                videoSend: [String: Any]?, videoReceive: [String: Any]?) -> [String: Any]? {
        var result: [String: Any] = [:]
        result["audio_send"] = audioSend
        result["audio_receive"] = audioReceive
        result["video_send"] = videoSend
        result["video_receive"] = videoReceive
        return result.compactMapValues { $0 }.isEmpty ? nil : result
    }

    /// WebRTC adapter: one direction's capabilities as the JS rows.
    static func capabilityRows(_ capabilities: RTCRtpCapabilities?) -> [String: Any]? {
        guard let capabilities = capabilities else { return nil }
        let codecs = capabilities.codecs.prefix(maxCodecs).compactMap { codec -> [String: Any]? in
            codecRow(mime: codec.mimeType.isEmpty ? codec.name : codec.mimeType,
                     clock: codec.clockRate?.doubleValue,
                     channels: codec.numChannels?.doubleValue,
                     parameters: codec.parameters)
        }
        let extensions = capabilities.headerExtensions.prefix(maxHeaderExtensions).compactMap { clipped($0.uri) }
        return capabilityRows(codecs: codecs, headerExtensions: extensions)
    }

    /// The live media facts read from the SDK and system context. The microphone and
    /// camera permissions are read (never requested); the devices come from the audio
    /// session; the RTP capabilities from the shared WebRTC factory.
    static func facts() -> [String: Any] {
        var facts: [String: Any] = [:]
        if let microphone = microphonePermission(AVAudioSession.sharedInstance().recordPermission) {
            facts["microphone_permission"] = microphone
        }
        if let camera = cameraPermission(AVCaptureDevice.authorizationStatus(for: .video)) {
            facts["camera_permission"] = camera
        }
        let session = AVAudioSession.sharedInstance()
        let inputs: [(id: String, label: String)] = (session.availableInputs ?? [])
            .map { ($0.uid, $0.portName) }
        let outputs: [(id: String, label: String)] = session.currentRoute.outputs
            .map { ($0.uid, $0.portName) }
        let devices = deviceRows(inputs: inputs, outputs: outputs)
        if !devices.isEmpty { facts["devices"] = devices }
        let factory = Peer.factory
        let rtp = rtpCapabilities(audioSend: capabilityRows(factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindAudio)),
                                  audioReceive: capabilityRows(factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindAudio)),
                                  videoSend: capabilityRows(factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo)),
                                  videoReceive: capabilityRows(factory.rtpReceiverCapabilities(forKind: kRTCMediaStreamTrackKindVideo)))
        if let rtp = rtp { facts["rtp_capabilities"] = rtp }
        return facts
    }
}

/// Bounded, change-deduped observation of the native RTCStatisticsReport playout
/// surface. Reports only allowlisted stat-family presence and the presence/type (never
/// values) of media-playout members, especially the kind/mediaType qualification. A
/// consumer can distinguish: no native media-playout row, a row that never qualifies as
/// audio, or a qualified row whose numeric playout members are absent/non-numeric. It is
/// an observation only: it never claims a capability is unsupported, and a later
/// availability change is reported as a new observation, bounded by per-call
/// change-dedup. No raw stat dump, no identifiers, addresses, SDP, or credentials.
internal enum NativeV2PlayoutDiagnostic {
    /// Stat families whose mere presence may be reported (booleans only).
    static let families = ["media-playout", "media-source", "inbound-rtp", "outbound-rtp", "transport"]

    /// media-playout members whose presence/type may be reported. Values are never reported.
    static let playoutFields = [
        "totalSamplesCount",
        "synthesizedSamplesDuration",
        "totalPlayoutDelay",
        "synthesizedSamplesEvents",
    ]

    static let maxRowsObserved = 4

    /// Truthful counts: `rows` is the total number of native media-playout rows and
    /// `audio_qualified_rows` counts all of them. Only the representative's
    /// qualifier/field inspection is bounded to the first `maxRowsObserved` rows, taken
    /// in stable row-dictionary-key order so dictionary iteration cannot change the
    /// representative (flagged by `rows_capped` when the total exceeds the bound).
    /// Row dictionary keys/IDs never appear in the observation and no metric values are
    /// ever reported — presence and type only.
    static func observe(_ rows: [String: [String: Any]]) -> [String: Any] {
        let rowValues = rows.values
        var families: [String: Bool] = [:]
        for family in NativeV2PlayoutDiagnostic.families { families[family] = rowValues.contains { $0["type"] as? String == family } }
        let playoutRows = rows
            .filter { $0.value["type"] as? String == "media-playout" }
            .sorted { $0.key < $1.key }
            .map { $0.value }
        var mediaPlayout: [String: Any] = [
            "rows": playoutRows.count,
            "audio_qualified_rows": playoutRows.filter { isAudioQualified($0) }.count,
        ]
        if playoutRows.count > maxRowsObserved { mediaPlayout["rows_capped"] = true }
        let sampled = Array(playoutRows.prefix(maxRowsObserved))
        if let representative = sampled.first(where: isAudioQualified) ?? sampled.first {
            mediaPlayout["qualifier"] = [
                "kind": qualifier(representative.keys.contains("kind"), representative["kind"]),
                "media_type": qualifier(representative.keys.contains("mediaType"), representative["mediaType"]),
            ]
            var fields: [String: String] = [:]
            for field in playoutFields {
                fields[field] = valueType(representative.keys.contains(field), representative[field])
            }
            mediaPlayout["fields"] = fields
        }
        return ["families": families, "media_playout": mediaPlayout]
    }

    /// Presence/type only — the kind/mediaType value itself is never reported.
    private static func qualifier(_ present: Bool, _ value: Any?) -> [String: Any] {
        var result: [String: Any] = ["present": present]
        if present, let type = typeName(value) { result["type"] = type }
        return result
    }

    private static func valueType(_ present: Bool, _ value: Any?) -> String {
        guard present else { return "absent" }
        return typeName(value) ?? "absent"
    }

    private static func typeName(_ value: Any?) -> String? {
        switch value {
        case .none: return nil
        case is NSNull: return "null"
        case is String: return "string"
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return "boolean" }
            return number.doubleValue.isFinite ? "number" : "non-finite-number"
        default: return "other"
        }
    }

    private static func isAudioQualified(_ row: [String: Any]) -> Bool {
        (row["kind"] as? String ?? row["mediaType"] as? String) == "audio"
    }
}

/// Call-owned playout observation state: change-dedup on the serialized observation plus
/// a hard per-call emission cap whose counters survive peer replacement. A reset only
/// clears the dedup baseline so a reconnected peer starts a fresh observation; it never
/// resets the cap or the already-sent cap notice.
internal final class NativeV2PlayoutTracker {
    enum Emission {
        case observation([String: Any])
        case capNotice
        case none
    }

    static let emissionCap = 6

    private(set) var emitted = 0
    private(set) var capNoticed = false
    private var lastObservationText: String?

    func ingest(_ observation: [String: Any]) -> Emission {
        let text = Self.canonicalJSON(observation)
        if text == lastObservationText { return .none }
        lastObservationText = text
        if emitted >= NativeV2PlayoutTracker.emissionCap {
            if !capNoticed {
                capNoticed = true
                return .capNotice
            }
            return .none
        }
        emitted += 1
        return .observation(observation)
    }

    func resetObservation() { lastObservationText = nil }

    private static func canonicalJSON(_ value: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }
}

/// The startup payload dictionaries exactly as the Kotlin-owned typed factories decode them
/// (`AppleV2Values.shared.sdkCreationStarted(json:)` / `sdkCreated(json:)`): all 21 SdkOptions
/// keys with wire-format enum strings, unknown nullable options as NSNull, an empty
/// `raw_client_options`, and the measured `NativeV2StartupFacts` as `extra` (single
/// `startup` nesting). Pure so the test sources can pin the producer shape; no Kotlin JSON
/// maps, enums, or boxed objects ever cross Foundation.
internal enum NativeV2StartupPayloads {
    static func creationStarted(login: String?, debug: Bool, loginType: String, trickleIce: Bool,
                                forceRelayCandidate: Bool, pushWhenActive: Bool, pushProvider: String,
                                telemetryEnabled: Bool, facts: [String: Any],
                                iceServers: [[String: Any]] = [],
                                region: String = Region.auto.rawValue,
                                rawClientOptions: [String: Any] = [:]) -> [String: Any] {
        let options: [String: Any] = [
            "login": login ?? NSNull(),
            "debug": debug,
            "login_type": loginType,
            "explicit_rtc_provided": false,
            "use_canary": NSNull(),
            "skip_trailing": false,
            "region": region,
            "keep_connection_alive_on_socket_close": NSNull(),
            "hangup_on_before_unload": NSNull(),
            "trickle_ice": trickleIce,
            "prefetch_ice_candidates": NSNull(),
            "force_relay_candidate": forceRelayCandidate,
            "muted_mic_on_start": NSNull(),
            "push_when_active": pushWhenActive,
            "early_sdp_answer": NSNull(),
            "media_permissions_recovery": NSNull(),
            "ice_servers": iceServers,
            "custom_ice_servers": false,
            "push_provider": pushProvider,
            "log_level": "info",
            "telemetry_enabled": telemetryEnabled,
        ]
        return startupPayload(options: options, facts: facts, rawClientOptions: rawClientOptions)
    }

    static func created(durationMs: Double, sdkInstanceId: String, facts: [String: Any],
                        mediaFacts: [String: Any] = [:]) -> [String: Any] {
        let payload: [String: Any] = [
            "creation_duration_ms": durationMs,
            "sdk_instances": [sdkInstanceId],
        ]
        var extra = facts
        for (key, value) in mediaFacts where extra[key] == nil { extra[key] = value }
        return withExtra(payload, facts: extra)
    }

    private static func startupPayload(options: [String: Any], facts: [String: Any],
                                       rawClientOptions: [String: Any] = [:]) -> [String: Any] {
        withExtra(["options": options, "raw_client_options": rawClientOptions], facts: facts)
    }

    private static func withExtra(_ payload: [String: Any], facts: [String: Any]) -> [String: Any] {
        var payload = payload
        if !facts.isEmpty { payload["extra"] = facts }
        return payload
    }
}

/// `raw_call_options` parity with the JS collector (`@telnyx/webrtc-telemetry`
/// `sanitizeDetails`): the options stay whole, only credentials are taken out.
/// A password/token-like key at any depth keeps only `[REDACTED]`, a custom
/// header whose name looks like a credential keeps only `[REDACTED]`, and
/// JWT/Bearer strings are scrubbed in place. There are no SDPs to remove here:
/// the iOS call options never carry one, and any `sdp`-named key is dropped
/// whole (they are whole in `signaling_message`). Values that cannot survive a
/// JSON round-trip are omitted rather than invented.
/// Bounded ingress constants for the native V2 owner queue (JS sender parity:
/// `MAX_PENDING_EVENTS = 1000`).
internal enum NativeV2Ingress {
    static let maxPendingOperations = 1000
}

/// The measured signaling-socket facts at close time, shaped for the JS
/// `socket_closed` extra (`session.ts` `socketEnded`). `frames_sent`/`frames_received`
/// are counted per socket; `was_clean` is the W3C close fact (omitted for a
/// client-requested teardown, like the JS `socketCloseRequested` path);
/// `buffered_amount` is the UTF-8 bytes handed to the socket whose write has not
/// completed yet (the JS `WebSocket.bufferedAmount`, Android's OkHttp queue size).
/// `elapsed_ms` is the whole attempt duration (socket start → close/failure), the
/// JS `socketFailed`/`socketEnded` timing measured from the connect.
internal struct NativeV2SocketClose {
    let reason: String?
    let wasClean: Bool?
    var bufferedAmount: Double?
    let framesSent: Double
    let framesReceived: Double
    let sinceLastSentMs: Double?
    let sinceLastReceivedMs: Double?
    let attemptElapsedMs: Double?
}

/// The coded socket-stage errors JS raises as `telnyx.error` around a network loss
/// (`errors.ts` 450xx/48001; Android `TelnyxErrorRegistry`): recorded as `error`
/// events with stage `socket` and stamped with every live call. iOS records them
/// only; the app-facing error flow is unchanged.
internal enum NativeV2SocketErrorCode: Equatable {
    /// 45002: the established signaling socket errored (JS `Connection.ts` onerror).
    case websocketError
    /// 45003: automatic reconnection gave up (JS `BaseSession` / Android give-up).
    case reconnectionExhausted
    /// 48001: the device went offline (JS `SignalingHealthMonitor` `offline`).
    case networkOffline

    var code: String {
        switch self {
        case .websocketError: return "45002"
        case .reconnectionExhausted: return "45003"
        case .networkOffline: return "48001"
        }
    }
    var name: String {
        switch self {
        case .websocketError: return "WEBSOCKET_ERROR"
        case .reconnectionExhausted: return "RECONNECTION_EXHAUSTED"
        case .networkOffline: return "NETWORK_OFFLINE"
        }
    }
    var message: String {
        switch self {
        case .websocketError: return "Connection to server lost"
        case .reconnectionExhausted: return "Unable to reconnect to server"
        case .networkOffline: return "Device is offline"
        }
    }
    /// JS `errors.ts` `fatal`: only the reconnection give-up is terminal.
    var isFatal: Bool { self == .reconnectionExhausted }
}

internal enum NativeV2RawCallOptions {
    /// The credential-ish keys JS redacts at any depth (`isSecretKey`).
    private static let secretKeys: Set<String> = ["password", "passwd", "token", "login_token", "telemetry_token",
                                                   "access_token", "refresh_token", "jwt", "authorization"]
    /// Header names that look like credentials (`CREDENTIAL_HEADER`).
    private static func isCredentialHeader(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.contains("auth") || lowered.contains("token") || lowered.contains("secret")
            || lowered.contains("passw") || lowered.contains("api_key") || lowered.contains("api-key")
            || lowered.contains("apikey") || lowered.contains("credential") || lowered.contains("cookie")
            || lowered.contains("session_key") || lowered.contains("session-key")
    }
    /// JSON-serializable, credential-free copy of the call options.
    static func sanitized(_ options: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in options {
            // The SDPs are whole in signaling_message, so any SDP key is dropped
            // whole; a password/token-like key keeps only its redacted value.
            if key.lowercased().contains("sdp") { continue }
            if isSecretKey(key) { result[key] = "[REDACTED]"; continue }
            guard let value = clean(value) else { continue }
            result[key] = value
        }
        return result
    }
    private static func isSecretKey(_ key: String) -> Bool {
        secretKeys.contains(key.lowercased().replacingOccurrences(of: "-", with: "_"))
    }
    private static func clean(_ value: Any) -> Any? {
        switch value {
        case let dict as [String: Any]:
            // A `{name, value}` pair is a custom header: redact its value when the
            // name looks like a credential, scrub the text otherwise.
            if let name = dict["name"] as? String, let headerValue = dict["value"] as? String {
                var header = dict
                header["value"] = isCredentialHeader(name) ? "[REDACTED]" : (scrubText(headerValue) ?? headerValue)
                return header
            }
            // A plain custom-header map (`customHeaders`): every value a string,
            // so the per-name credential redaction applies to each value.
            if !dict.isEmpty, dict.values.allSatisfy({ $0 is String }) {
                var headerFields: [String: String] = [:]
                for (name, headerValue) in dict {
                    let text = headerValue as! String
                    headerFields[name] = isCredentialHeader(name) ? "[REDACTED]" : (scrubText(text) ?? text)
                }
                return headerFields
            }
            var fields: [String: Any] = [:]
            for (key, nested) in dict {
                if isSecretKey(key) { fields[key] = "[REDACTED]"; continue }
                guard let cleaned = clean(nested) else { continue }
                fields[key] = cleaned
            }
            return fields.isEmpty ? nil : fields
        case let list as [Any]:
            let elements = list.compactMap { clean($0) }
            return elements.isEmpty ? nil : elements
        case let text as String:
            return scrubText(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number }
            return number.doubleValue.isFinite ? number : nil
        default:
            return nil
        }
    }
    /// JWTs and `Bearer …` never leave the device; every other string stays verbatim.
    static func scrubText(_ text: String) -> String? {
        var scrubbed = text
        if let range = scrubbed.range(of: "Bearer ", options: .caseInsensitive), scrubbed.distance(from: range.upperBound, to: scrubbed.endIndex) > 0 {
            scrubbed.replaceSubrange(range.upperBound..., with: "[REDACTED]")
        }
        if scrubbed.contains("eyJ") {
            scrubbed = scrubbed.replacingOccurrences(of: "eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.?[A-Za-z0-9_-]*",
                                                     with: "[REDACTED]", options: .regularExpression)
        }
        return scrubbed
    }
    /// An option string with truthy JS semantics: missing or blank stays absent.
    static func optionString(_ options: [String: Any], _ key: String) -> String? {
        guard let value = options[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// The app-provided client options as `sdk_creation_started.raw_client_options`:
    /// the whole TxConfig with credentials redacted by the shared sanitizer (password,
    /// token and token-like keys keep only `[REDACTED]`; JWT/Bearer text is scrubbed in
    /// place), so the report never carries a credential.
    static func clientOptions(_ config: TxConfig) -> [String: Any] {
        var options: [String: Any] = [
            "sipUser": config.sipUser ?? "",
            "debug": config.debug,
            "reconnectClient": config.reconnectClient,
            "enableMissedCallNotifications": config.enableMissedCallNotifications,
            "forceRelayCandidate": config.forceRelayCandidate,
            "enableQualityMetrics": config.enableQualityMetrics,
            "sendWebRTCStatsViaSocket": config.sendWebRTCStatsViaSocket,
            "reconnectTimeout": config.reconnectTimeout,
            "useTrickleIce": config.useTrickleIce,
            "enableCallReports": config.enableCallReports,
            "callReportInterval": config.callReportInterval,
            "callReportLogLevel": config.callReportLogLevel,
            "callReportMaxLogEntries": config.callReportMaxLogEntries,
            "pushWhenActive": config.pushWhenActive,
            "enableCallReportsV2": config.enableCallReportsV2,
            "captureCallReportsV2Only": config.captureCallReportsV2Only,
        ]
        if let password = config.password, !password.isEmpty { options["password"] = password }
        if let token = config.token, !token.isEmpty { options["token"] = token }
        if let ringtone = config.ringtone, !ringtone.isEmpty { options["ringtone"] = ringtone }
        if let ringBackTone = config.ringBackTone, !ringBackTone.isEmpty { options["ringBackTone"] = ringBackTone }
        if let pushEnvironment = config.pushEnvironment { options["pushEnvironment"] = pushEnvironment.rawValue }
        if let pushConfig = config.pushNotificationConfig {
            options["pushNotificationConfig"] = ["pushNotificationProvider": pushConfig.pushNotificationProvider]
        }
        return sanitized(options)
    }
    /// The JS `preferred_codecs` shape: `"mime/clock/channels"` with the channel
    /// part present only when it carries more than one channel.
    static func preferredCodecNames(_ options: [String: Any]) -> [String]? {
        guard let codecs = options["preferredCodecs"] as? [[String: Any]], !codecs.isEmpty else { return nil }
        let names: [String] = codecs.compactMap { codec in
            guard let mime = codec["mimeType"] as? String, !mime.isEmpty,
                  let clock = codec["clockRate"] as? NSNumber, clock.doubleValue.isFinite else { return nil }
            var parts = [mime, String(describing: clock.doubleValue)]
            if let channels = codec["channels"] as? NSNumber, channels.intValue > 1 { parts.append(String(channels.intValue)) }
            return parts.joined(separator: "/")
        }
        return names.isEmpty ? nil : names
    }
    /// Header names are reported only, never their values.
    static func customHeaderNames(_ options: [String: Any]) -> [String]? {
        guard let headers = options["customHeaders"] as? [String: String], !headers.isEmpty else { return nil }
        let names = headers.keys.filter { !$0.isEmpty }.sorted()
        return names.isEmpty ? nil : names
    }
}

#if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
extension NativeV2RawCallOptions {
    /// The sanitized options as Kotlin-owned `JsonElement` values. Each option is
    /// serialized on its own and decoded through `Json.parseToJsonElement`, so the
    /// returned elements keep their Kotlin identity: a whole `jsonObject` round-trip
    /// would bridge nested arrays/maps through Foundation and lose the `JsonElement`
    /// type (see `signalingMessage`). A serialization or decode failure omits the
    /// option: nothing is invented, nothing stalls.
    static func kotlinOptions(_ sanitized: [String: Any]) -> [String: Kotlinx_serialization_jsonJsonElement] {
        guard !sanitized.isEmpty else { return [:] }
        let json = Kotlinx_serialization_jsonJson.Default.shared
        var raw: [String: Kotlinx_serialization_jsonJsonElement] = [:]
        for (key, value) in sanitized {
            guard let fragment = fragmentJSON(value),
                  let element = try? json.parseToJsonElement(string: fragment) else { continue }
            raw[key] = element
        }
        return raw
    }
    /// One JSON fragment per option value; unserializable values yield nil and are
    /// omitted whole.
    private static func fragmentJSON(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }
}
#endif

internal enum NativeV2MediaSnapshot {
    /// Parsed RTCIceCandidate SDP facts. Only facts the candidate line carries are
    /// reported; everything else stays absent, never defaulted.
    struct ParsedIceCandidate: Equatable {
        let candidateType: String
        let transportProtocol: String
        let component: String
        let foundation: String
        let priority: Double
        let address: String
        let port: Double
        let tcpType: String?
    }

    /// `tcp_type` exists only for TCP candidates ("active"/"passive"/"so"); a UDP line
    /// never reports one.
    static func candidate(_ sdp: String) -> ParsedIceCandidate? {
        let fields = sdp.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard fields.count >= 8, fields[6] == "typ",
              let priority = Double(fields[3]), priority.isFinite,
              let port = Double(fields[5]), port.isFinite else { return nil }
        let type: String
        switch fields[7] {
        case "host", "srflx", "prflx", "relay": type = fields[7]
        default: return nil
        }
        let proto: String
        switch fields[2].lowercased() {
        case "udp", "tcp": proto = fields[2].lowercased()
        default: return nil
        }
        let component: String
        switch fields[1] { case "1": component = "rtp"; case "2": component = "rtcp"; default: return nil }
        let tcpType: String?
        if proto == "tcp", let keyword = fields.dropFirst(8).firstIndex(of: "tcptype"), fields.index(after: keyword) < fields.endIndex {
            let value = fields[fields.index(after: keyword)].lowercased()
            tcpType = ["active", "passive", "so"].contains(value) ? value : nil
        } else {
            tcpType = nil
        }
        return ParsedIceCandidate(candidateType: type, transportProtocol: proto, component: component,
            foundation: fields[0].replacingOccurrences(of: "candidate:", with: ""),
            priority: priority, address: fields[4], port: port, tcpType: tcpType)
    }

    /// Merges call-retained route facts into a full media snapshot. Facts the statistics
    /// report itself measured always win; the cache only fills what the report does not
    /// carry. `output_device_count` is never synthesized: iOS has no all-available-output
    /// inventory to measure it from (currentRoute.outputs is a selection, not a list).
    /// The structured `input_device` object is never emitted here either: its required
    /// `muted` field is an OS/browser-mute iOS cannot measure, and the contract requires
    /// all InputDevice fields together, so honest omission wins over fabricated fields.
    static func mediaWithRetainedFacts(_ media: [String: Any],
                                       inputDeviceCount: Double?,
                                       outputLabel: String?) -> [String: Any] {
        var merged = media
        if merged["input_device_count"] == nil, let inputDeviceCount = inputDeviceCount {
            merged["input_device_count"] = inputDeviceCount
        }
        if merged["output_device_label"] == nil, let outputLabel = outputLabel, !outputLabel.isEmpty {
            merged["output_device_label"] = outputLabel
        }
        return merged
    }

    /// Preserve measured zero, but never turn unavailable/boolean/nonfinite values into metrics.
    static func numbers(_ rows: [String: [String: Any]]) -> [String: Double] {
        func audio(_ row: [String: Any]) -> Bool { (row["kind"] as? String ?? row["mediaType"] as? String) == "audio" }
        let transport = rows.values.first { $0["type"] as? String == "transport" && $0["selectedCandidatePairId"] != nil }
            ?? rows.values.first { $0["type"] as? String == "transport" }
        let pair = (transport?["selectedCandidatePairId"] as? String).flatMap { rows[$0] }
        var result: [String: Double] = [:]
        for (prefix, type) in [("in", "inbound-rtp"), ("out", "outbound-rtp"), ("rin", "remote-inbound-rtp"),
                               ("rout", "remote-outbound-rtp"), ("src", "media-source"), ("play", "media-playout")] {
            // JS parity: media-playout is the one stat family matched without the
            // kind/mediaType audio filter (its rows carry no reliable qualifier),
            // so a kind-less playout row still feeds the play.* numbers.
            let row = type == "media-playout"
                ? rows.values.first { $0["type"] as? String == type }
                : rows.values.first { $0["type"] as? String == type && audio($0) }
            copyNumbers(row, prefix: prefix, into: &result)
        }
        copyNumbers(pair, prefix: "pair", into: &result)
        copyNumbers(transport, prefix: "tr", into: &result)
        // JS extractStats `pairs.*`: every candidate pair's counters summed (not only the
        // selected pair), which the reducer's call_ended totals read for pair_*/ice_*.
        for row in rows.values where row["type"] as? String == "candidate-pair" {
            for field in pairCounters {
                if let value = finiteNumber(row[field]) { result["pairs." + field, default: 0] += value }
            }
        }
        return result
    }
    /// JS PAIR_COUNTERS: the `count` rows read from `pair.*` (KMP V2Stats rows).
    static let pairCounters = ["requestsSent", "responsesReceived", "bytesSent", "bytesReceived", "packetsSent",
                               "packetsReceived", "packetsDiscardedOnSend", "bytesDiscardedOnSend",
                               "requestsReceived", "responsesSent", "consentRequestsSent",
    ]
    private static func copyNumbers(_ row: [String: Any]?, prefix: String, into result: inout [String: Double]) {
        row?.forEach { key, value in
            if let number = finiteNumber(value) { result[prefix + "." + key] = number }
        }
    }
    /// A finite, non-boolean number from the statistics rows; nil otherwise.
    static func finiteNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
    static func fields(_ rows: [String: [String: Any]]) -> [String: Any] {
        func audio(_ row: [String: Any]) -> Bool { (row["kind"] as? String ?? row["mediaType"] as? String) == "audio" }
        let inbound = rows.values.first { $0["type"] as? String == "inbound-rtp" && audio($0) }
        let outbound = rows.values.first { $0["type"] as? String == "outbound-rtp" && audio($0) }
        let transport = rows.values.first { $0["type"] as? String == "transport" && $0["selectedCandidatePairId"] != nil }
            ?? rows.values.first { $0["type"] as? String == "transport" }
        let pair = (transport?["selectedCandidatePairId"] as? String).flatMap { rows[$0] }
        var result: [String: Any] = [:]
        for (name, stream) in [("codec_in", inbound), ("codec_out", outbound)] {
            guard let id = stream?["codecId"] as? String, let row = rows[id], let mime = row["mimeType"] as? String,
                  let clock = row["clockRate"] as? NSNumber, let channels = row["channels"] as? NSNumber,
                  let pt = row["payloadType"] as? NSNumber else { continue }
            var codec: [String: Any] = ["mime_type": mime, "clock_rate": clock, "channels": channels, "payload_type": pt]
            codec["sdp_fmtp_line"] = row["sdpFmtpLine"] as? String
            result[name] = codec
        }
        for (name, key) in [("local_candidate", "localCandidateId"), ("remote_candidate", "remoteCandidateId")] {
            guard let id = pair?[key] as? String, let row = rows[id],
                  let type = row["candidateType"] as? String, ["host", "srflx", "prflx", "relay"].contains(type),
                  let proto = row["protocol"] as? String, ["udp", "tcp"].contains(proto.lowercased()) else { continue }
            var candidate: [String: Any] = ["candidate_type": type, "protocol": proto.lowercased()]
            for field in ["address", "port", "priority", "foundation", "url"] { candidate[field] = row[field] }
            if let relay = row["relayProtocol"] as? String, ["udp", "tcp", "tls"].contains(relay.lowercased()) { candidate["relay_protocol"] = relay.lowercased() }
            if let network = row["networkType"] as? String, ["ethernet", "wifi", "cellular", "vpn", "unknown"].contains(network.lowercased()) { candidate["network_type"] = network.lowercased() }
            if proto.lowercased() == "tcp", let tcp = row["tcpType"] as? String, ["active", "passive", "so"].contains(tcp.lowercased()) { candidate["tcp_type"] = tcp.lowercased() }
            result[name] = candidate
        }
        if let state = transport?["dtlsState"] as? String, ["new", "connecting", "connected", "closed", "failed"].contains(state) { result["dtls_state"] = state }
        result["srtp_cipher"] = transport?["srtpCipher"] as? String
        result["dtls_version"] = transport?["tlsVersion"] as? String ?? transport?["dtlsVersion"] as? String
        result["target_bitrate_bps"] = finiteNumber(outbound?["targetBitrate"])
        result["pair_changes"] = finiteNumber(transport?["selectedCandidatePairChanges"])
        let source = rows.values.first { $0["type"] as? String == "media-source" && audio($0) }
        result["echo_return_loss_db"] = finiteNumber(source?["echoReturnLoss"])
        result["echo_return_loss_enhancement_db"] = finiteNumber(source?["echoReturnLossEnhancement"])
        result["sending"] = outbound?["active"] as? Bool
        return result
    }
}

/// JS `readRtpParameters` / `_codecArea` / `_pairArea` / `_audioArea` facts the stats report
/// does not carry: they ride in the matching media event's `extra` (codec: mid, SSRCs and
/// the sender/receiver RTP parameters; candidate_pair: the selected pair's state; audio:
/// the transceiver directions and the local/remote track states).
enum NativeV2RtpFacts {
    static func direction(_ value: RTCRtpTransceiverDirection) -> String {
        switch value {
        case .sendRecv: return "sendrecv"
        case .sendOnly: return "sendonly"
        case .recvOnly: return "recvonly"
        case .inactive: return "inactive"
        case .stopped: return "stopped"
        @unknown default: return "inactive"
        }
    }
    static func priority(_ value: RTCPriority) -> String {
        switch value {
        case .veryLow: return "very-low"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        @unknown default: return "low"
        }
    }
    /// The W3C `priority` string for libwebrtc's relative bitrate priority (1.0 = low).
    static func bitratePriority(_ value: Double) -> String? {
        guard value.isFinite, value > 0 else { return nil }
        if value < 1 { return "very-low" }
        if value < 2 { return "low" }
        if value < 4 { return "medium" }
        return "high"
    }
    /// JS `codecList`: Chrome's mime/clock/channels/payload type and the fmtp line.
    static func codecs(_ codecs: [RTCRtpCodecParameters]) -> [[String: Any]] {
        codecs.compactMap { codec in
            guard !codec.name.isEmpty else { return nil }
            var row: [String: Any] = ["mime_type": "\(codec.kind.isEmpty ? "audio" : codec.kind)/\(codec.name)",
                                      "payload_type": Int(codec.payloadType)]
            row["clock_rate"] = codec.clockRate
            row["channels"] = codec.numChannels
            let fmtp = codec.parameters.compactMap { key, value -> String? in
                guard let key = key as? String else { return nil }
                return "\(key)=\(value)"
            }.sorted().joined(separator: ";")
            if !fmtp.isEmpty { row["sdp_fmtp_line"] = fmtp }
            return row
        }
    }
    /// JS `readRtpParameters`: empty lists and an empty object are omitted.
    static func parameters(_ params: RTCRtpParameters, sender: Bool) -> [String: Any]? {
        var result: [String: Any] = [:]
        let codecRows = codecs(params.codecs)
        if !codecRows.isEmpty { result["codecs"] = codecRows }
        let extensions = params.headerExtensions.map { $0.uri }.filter { !$0.isEmpty }
        if !extensions.isEmpty { result["header_extensions"] = extensions }
        result["rtcp_reduced_size"] = params.rtcp.isReducedSize
        if sender {
            let encodings: [[String: Any]] = params.encodings.map { encoding in
                var row: [String: Any] = ["active": encoding.isActive,
                                          "network_priority": priority(encoding.networkPriority)]
                row["max_bitrate_bps"] = encoding.maxBitrateBps
                row["priority"] = bitratePriority(encoding.bitratePriority)
                if let rid = encoding.rid, !rid.isEmpty { row["rid"] = rid }
                return row
            }
            if !encodings.isEmpty { result["encodings"] = encodings }
        }
        return result.isEmpty ? nil : result
    }
    static func audioTransceiver(_ peer: RTCPeerConnection?) -> RTCRtpTransceiver? {
        peer?.transceivers.first { $0.mediaType == .audio && !$0.isStopped }
    }
    /// call_codec_changed.extra: mid, ssrc_in/out (inbound/outbound-rtp) and the RTP parameters.
    static func codecExtra(rows: [String: [String: Any]], transceiver: RTCRtpTransceiver?) -> [String: Any] {
        func audio(_ row: [String: Any]) -> Bool { (row["kind"] as? String ?? row["mediaType"] as? String) == "audio" }
        var extra: [String: Any] = [:]
        if let mid = transceiver?.mid, !mid.isEmpty { extra["mid"] = mid }
        extra["ssrc_in"] = rows.values.first { $0["type"] as? String == "inbound-rtp" && audio($0) }?["ssrc"] as? NSNumber
        extra["ssrc_out"] = rows.values.first { $0["type"] as? String == "outbound-rtp" && audio($0) }?["ssrc"] as? NSNumber
        if let transceiver = transceiver {
            extra["send_parameters"] = parameters(transceiver.sender.parameters, sender: true)
            extra["receive_parameters"] = parameters(transceiver.receiver.parameters, sender: false)
        }
        return extra
    }
    /// call_candidate_pair_changed.extra: the selected pair's W3C state and nomination.
    static func pairExtra(rows: [String: [String: Any]]) -> [String: Any] {
        let transport = rows.values.first { $0["type"] as? String == "transport" && $0["selectedCandidatePairId"] != nil }
        guard let pair = (transport?["selectedCandidatePairId"] as? String).flatMap({ rows[$0] }) else { return [:] }
        var extra: [String: Any] = [:]
        extra["pair_state"] = pair["state"] as? String
        if let nominated = pair["nominated"] as? NSNumber, CFGetTypeID(nominated) == CFBooleanGetTypeID() {
            extra["pair_nominated"] = nominated.boolValue
        }
        return extra
    }
    /// The OS microphone mode the voice-processing input runs in (`AVCaptureDevice`
    /// `activeMicrophoneMode`, iOS 15+): the mode in use for the current route, which
    /// already accounts for the Control Center choice and Automatic mode.
    enum MicrophoneMode { case standard, wideSpectrum, voiceIsolation }
    static func activeMicrophoneMode() -> MicrophoneMode? {
        guard #available(iOS 15.0, *) else { return nil }
        switch AVCaptureDevice.activeMicrophoneMode {
        case .standard: return .standard
        case .wideSpectrum: return .wideSpectrum
        case .voiceIsolation: return .voiceIsolation
        @unknown default: return nil
        }
    }
    /// JS `getSettings()` echoCancellation / autoGainControl / noiseSuppression for the
    /// iOS capture path. libwebrtc on iOS turns its software EC/AGC/NS off and uses the
    /// VoiceProcessingIO unit instead (media/engine/webrtc_voice_engine.cc "Use built-in
    /// instead"); `Peer.factory` builds the default ADM, which never bypasses voice
    /// processing (`Peer.voiceProcessingBypassed`). So:
    /// - echo_cancellation: VPIO cancels echo in every microphone mode, Wide Spectrum
    ///   included (Apple WWDC21 10047).
    /// - noise_suppression: read from the active microphone mode; Wide Spectrum leaves
    ///   ambient noise unfiltered, Standard and Voice Isolation filter it.
    /// - auto_gain_control: libwebrtc's VoiceProcessingAudioUnit::Init reads
    ///   kAUVoiceIOProperty_VoiceProcessingEnableAGC and enables it when off. Reported
    ///   for Standard / Voice Isolation only; what Wide Spectrum's minimal processing
    ///   does with it is undocumented, so it stays absent there.
    /// An unreadable mode (iOS < 15, unknown case) leaves NS/AGC absent rather than assumed.
    static func voiceProcessingSettings(bypassed: Bool, mode: MicrophoneMode?) -> [String: Any] {
        guard !bypassed else { return [:] }
        var settings: [String: Any] = ["echo_cancellation": true]
        switch mode {
        case .standard?, .voiceIsolation?:
            settings["noise_suppression"] = true
            settings["auto_gain_control"] = true
        case .wideSpectrum?:
            settings["noise_suppression"] = false
        case nil:
            break
        }
        return settings
    }
    /// call_audio_changed `input_settings` as applied (JS `track.getSettings()`): the
    /// session's measured hardware sample rate, input channel count and input latency
    /// (JS `latency`, in ms), plus the voice-processing facts above. Nil without a live input.
    static func inputSettings(session: AVAudioSession) -> [String: Any]? {
        inputSettings(sampleRate: session.sampleRate, inputChannels: session.inputNumberOfChannels,
                      inputLatency: session.inputLatency,
                      voiceProcessing: voiceProcessingSettings(bypassed: Peer.voiceProcessingBypassed,
                                                               mode: activeMicrophoneMode()))
    }
    static func inputSettings(sampleRate: Double,
                              inputChannels: Int,
                              inputLatency: TimeInterval = .nan,
                              voiceProcessing: [String: Any] = [:]) -> [String: Any]? {
        var settings: [String: Any] = [:]
        if sampleRate.isFinite, sampleRate > 0 { settings["sample_rate"] = sampleRate }
        if inputChannels > 0 { settings["channel_count"] = Double(inputChannels) }
        if inputLatency.isFinite, inputLatency > 0 { settings["latency_ms"] = inputLatency * 1000 }
        // Processing facts describe a measured input; without one there is nothing to describe.
        guard !settings.isEmpty else { return nil }
        settings.merge(voiceProcessing) { current, _ in current }
        return settings
    }
    /// call_audio_changed typed `muted`/`direction` and extra requested_direction, the local
    /// track's ready state and the remote track (JS `_audioArea`; iOS has no HTML playback
    /// element and no OS-mute signal, so `playback` and `system_muted` stay absent).
    static func audio(_ transceiver: RTCRtpTransceiver?) -> (fields: [String: Any], extra: [String: Any]) {
        guard let transceiver = transceiver else { return ([:], [:]) }
        var fields: [String: Any] = [:]
        var extra: [String: Any] = ["requested_direction": direction(transceiver.direction)]
        var current = RTCRtpTransceiverDirection.inactive
        if transceiver.currentDirection(&current) { fields["direction"] = direction(current) }
        if let track = transceiver.sender.track {
            fields["muted"] = !track.isEnabled
            extra["input_ready_state"] = track.readyState == .live ? "live" : "ended"
            if track.readyState == .live, let settings = inputSettings(session: AVAudioSession.sharedInstance()) {
                fields["input_settings"] = settings
            }
        }
        if let remote = transceiver.receiver.track {
            extra["remote_track"] = ["enabled": remote.isEnabled,
                                     "ready_state": remote.readyState == .live ? "live" : "ended"]
        }
        return (fields, extra)
    }
    private static func signalingState(_ value: RTCSignalingState) -> String {
        switch value {
        case .stable: return "stable"
        case .haveLocalOffer: return "have-local-offer"
        case .haveLocalPrAnswer: return "have-local-pranswer"
        case .haveRemoteOffer: return "have-remote-offer"
        case .haveRemotePrAnswer: return "have-remote-pranswer"
        case .closed: return "closed"
        @unknown default: return "closed"
        }
    }
    private static func gatheringState(_ value: RTCIceGatheringState) -> String {
        switch value {
        case .new: return "new"
        case .gathering: return "gathering"
        case .complete: return "complete"
        @unknown default: return "new"
        }
    }
    /// JS `stripUrlCredentials`: a `user:pass@` in a server URL never leaves the device.
    static func stripUrlCredentials(_ url: String) -> String {
        url.replacingOccurrences(of: "^([A-Za-z][A-Za-z0-9+.-]*:(?://)?)[^@/?]*@", with: "$1", options: .regularExpression)
    }
    /// JS `toIceServerInfo` (sanitize.ts): servers as credential-stripped `url` plus
    /// `has_credential`; usernames and passwords never leave the device.
    static func iceServerRows(_ servers: [RTCIceServer]) -> [[String: Any]] {
        servers.flatMap { server in
            server.urlStrings.filter { !$0.isEmpty }.map { url in
                ["url": stripUrlCredentials(url),
                 "has_credential": !(server.credential ?? "").isEmpty] as [String: Any]
            }
        }
    }

    /// call_peer_state_changed extra from the live peer (JS `_checkPeerState`): the
    /// signaling and gathering states and the configuration; the roles and certificate
    /// algorithms ride only with the stats read.
    static func peerCallbackExtra(_ peer: RTCPeerConnection?) -> [String: Any] {
        guard let peer = peer else { return [:] }
        var extra: [String: Any] = [:]
        extra["signaling_state"] = NativeV2PeerStates.signaling(peer.signalingState)
        extra["ice_gathering_state"] = NativeV2PeerStates.gathering(peer.iceGatheringState)
        extra["peer_configuration"] = peerConfiguration(peer.configuration)
        return extra
    }
    /// JS `readPeerConfiguration`: servers as url + has_credential, the policies and the pool size.
    static func peerConfiguration(_ config: RTCConfiguration) -> [String: Any] {
        var result: [String: Any] = [:]
        result["ice_servers"] = iceServerRows(config.iceServers)
        switch config.iceTransportPolicy {
        case .all: result["ice_transport_policy"] = "all"
        case .relay: result["ice_transport_policy"] = "relay"
        case .noHost: result["ice_transport_policy"] = "nohost"
        case .none: result["ice_transport_policy"] = "none"
        @unknown default: break
        }
        switch config.bundlePolicy {
        case .balanced: result["bundle_policy"] = "balanced"
        case .maxCompat: result["bundle_policy"] = "max-compat"
        case .maxBundle: result["bundle_policy"] = "max-bundle"
        @unknown default: break
        }
        switch config.rtcpMuxPolicy {
        case .negotiate: result["rtcp_mux_policy"] = "negotiate"
        case .require: result["rtcp_mux_policy"] = "require"
        @unknown default: break
        }
        result["ice_candidate_pool_size"] = Int(config.iceCandidatePoolSize)
        result["sdp_semantics"] = config.sdpSemantics == .unifiedPlan ? "unified-plan" : "plan-b"
        return result
    }
    /// call_peer_state_changed.extra (JS `_peerArea`): transport roles/cipher and certificate
    /// algorithms from the stats, the signaling and gathering states and the configuration.
    static func peerExtra(rows: [String: [String: Any]], peer: RTCPeerConnection?) -> [String: Any] {
        let transport = rows.values.first { $0["type"] as? String == "transport" && $0["selectedCandidatePairId"] != nil }
            ?? rows.values.first { $0["type"] as? String == "transport" }
        var extra: [String: Any] = [:]
        extra["ice_role"] = transport?["iceRole"] as? String
        extra["dtls_role"] = transport?["dtlsRole"] as? String
        extra["dtls_cipher"] = transport?["dtlsCipher"] as? String
        for (side, key) in [("local", "localCertificateId"), ("remote", "remoteCertificateId")] {
            extra["\(side)_certificate_algorithm"] = (transport?[key] as? String).flatMap { rows[$0]?["fingerprintAlgorithm"] as? String }
        }
        if extra["remote_certificate_algorithm"] == nil {
            let dtlsState = transport?["dtlsState"] as? String
            extra["remote_certificate_algorithm"] = remoteCertificateAlgorithm(dtlsState: dtlsState, remoteSdp: peer?.remoteDescription?.sdp)
        }
        if let peer = peer {
            extra["signaling_state"] = signalingState(peer.signalingState)
            extra["ice_gathering_state"] = gatheringState(peer.iceGatheringState)
            extra["peer_configuration"] = peerConfiguration(peer.configuration)
        }
        return extra
    }
    /// The remote certificate's fingerprint algorithm when the stats cannot name it.
    /// libwebrtc caches certificate stats per transport and only clears that cache on
    /// renegotiation or an SCTP state change, so on an audio-only call whose first
    /// getStats ran before DTLS completed, the transport never gains
    /// `remoteCertificateId` (prod iOS: 0 of 10 connected snapshots; loopback probe
    /// reproduces it media-only and not with a data channel). Once DTLS is `connected`,
    /// the remote certificate has been verified against the remote description's
    /// `a=fingerprint:<algorithm>`, so that algorithm is its fingerprint algorithm.
    static func remoteCertificateAlgorithm(dtlsState: String?, remoteSdp: String?) -> String? {
        guard dtlsState == "connected", let sdp = remoteSdp else { return nil }
        // `\.isNewline`: Swift reads "\r\n" as ONE Character, so matching "\n"/"\r" never splits SDP.
        for raw in sdp.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("a=fingerprint:") else { continue }
            let algorithm = line.dropFirst("a=fingerprint:".count).split(separator: " ").first.map { $0.lowercased() }
            if let algorithm = algorithm, !algorithm.isEmpty { return algorithm }
        }
        return nil
    }
    /// ice_candidate.extra (JS `parseCandidate().extra` + sdp_mid/sdp_m_line_index).
    static func candidateExtra(_ candidate: RTCIceCandidate) -> [String: Any] {
        var line = candidate.sdp.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("a=") { line.removeFirst(2) }
        if line.hasPrefix("candidate:") { line.removeFirst("candidate:".count) }
        let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var attrs: [String: String] = [:]
        var index = 6
        while index + 1 < parts.count { attrs[parts[index]] = parts[index + 1]; index += 2 }
        var extra: [String: Any] = [:]
        for (name, key) in [("candidate_generation", "generation"), ("network_id", "network-id"), ("network_cost", "network-cost")] {
            if let value = attrs[key].flatMap(Double.init), value.isFinite { extra[name] = value }
        }
        if let mid = candidate.sdpMid, !mid.isEmpty { extra["sdp_mid"] = mid }
        extra["sdp_m_line_index"] = Int(candidate.sdpMLineIndex)
        return extra
    }

    /// One call_timings extra mark per field: the first observation wins, later marks
    /// never move the recorded establishment timing.
    static func advancedTimingExtras(_ current: [String: Double], adding field: String, elapsed: Double) -> [String: Double] {
        guard current[field] == nil else { return current }
        var advanced = current
        advanced[field] = elapsed
        return advanced
    }
}

/// JS pair tracking (`_lastPair`, `wireKey`, `pair_changes`) kept as pure helpers.
internal enum NativeV2PairTracking {
    /// The selected pair moved when either side's candidate record differs from the
    /// last sent pair event's record.
    static func pairMoved(previousLocal: [String: Any]?, previousRemote: [String: Any]?,
                          local: [String: Any]?, remote: [String: Any]?) -> Bool {
        guard let previousLocal = previousLocal, let previousRemote = previousRemote,
              let local = local, let remote = remote else { return false }
        return !NSDictionary(dictionary: local).isEqual(to: previousLocal)
            || !NSDictionary(dictionary: remote).isEqual(to: previousRemote)
    }

    /// The call's running pair-change count: the first observed pair counts 1, each
    /// later move adds 1, and a stats value that already grew is never decreased.
    static func advancedPairChangeCount(count: Double, moved: Bool, hadPrevious: Bool,
                                        reported: Double?) -> Double {
        var advanced = count
        if moved {
            advanced += 1
        } else if !hadPrevious {
            advanced = max(count, 1)
        }
        return max(advanced, reported ?? 0)
    }

    /// The candidate_pair area's fields, or nil when the record has no binary form.
    /// `call_candidate_pair_changed` needs both candidates: a pair_changes-only record
    /// (pair not resolved yet, or gone while the peer fails) would be dropped by the
    /// proxy after it took a sequence number, so it is not emitted. Both candidates ride
    /// on every pair record (a one-sided move still names the whole pair), and on a move
    /// the pair the call moved away from rides as `previous_*`.
    static func pairAreaFields(media: [String: Any], movedFrom: (local: [String: Any]?, remote: [String: Any]?)) -> [String: Any]? {
        guard let local = media["local_candidate"] as? [String: Any],
              let remote = media["remote_candidate"] as? [String: Any] else { return nil }
        var fields: [String: Any] = ["local_candidate": local, "remote_candidate": remote]
        if let count = media["pair_changes"] { fields["pair_changes"] = count }
        if let previous = movedFrom.local { fields["previous_local_candidate"] = previous }
        if let previous = movedFrom.remote { fields["previous_remote_candidate"] = previous }
        return fields
    }
}

#if TELNYX_CALL_REPORT_V2 && canImport(TelnyxSharedModule)
@available(iOS 13.0, *)
extension NativeV2RtpFacts {
    /// One area's media record as the KMP media event (nil when it does not decode).
    static func mediaEvent(_ payload: [String: Any]) -> EventPayload? {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return try? AppleV2Values.shared.mediaChanged(json: json)
    }

    /// JS `candidate.relayProtocol` (call.ts): only a relay candidate carries one, and
    /// the transport is the TURN URL's `transport` parameter (tls over turns), falling
    /// back to the SDP line's transport. Host/srflx/prflx candidates stay absent.
    static func relayProtocol(_ candidate: RTCIceCandidate) -> IceCandidateRelayProtocol? {
        guard let parsed = NativeV2MediaSnapshot.candidate(candidate.sdp), parsed.candidateType == "relay" else { return nil }
        return relayProtocol(sdpTransport: parsed.transportProtocol, serverUrl: candidate.serverUrl)
    }

    /// The relay transport vocabulary for one gathered relay candidate: the TURN URL's
    /// `transport` parameter wins (`turns:` with `transport=tcp` is `tls`), otherwise
    /// the SDP line's transport.
    static func relayProtocol(sdpTransport: String, serverUrl: String?) -> IceCandidateRelayProtocol? {
        var transport = sdpTransport
        if let url = serverUrl, let components = URLComponents(string: url) {
            let parameter = components.queryItems?.first(where: { $0.name.lowercased() == "transport" })?.value?.lowercased()
            if parameter == "tcp" {
                transport = components.scheme?.lowercased() == "turns" ? "tls" : "tcp"
            } else if parameter == "udp" {
                transport = "udp"
            }
        }
        switch transport {
        case "udp": return .udp
        case "tcp": return .tcp
        case "tls": return .tls
        default: return nil
        }
    }
}

/// The JS-parity facts the signaling socket carries at start/failure time, shaped for
/// the `socket_connect_started`/`socket_connected` and `socket_failed` payloads.
internal enum NativeV2SocketFacts {
    /// JS `socketConnectStarted` (session.ts): the resume routing identity is the
    /// `voice_sdk_id` the socket URL carries when the SDK resumes a session.
    static func resumeVoiceSdkId(from url: String) -> String? {
        guard let components = URLComponents(string: url) else { return nil }
        return components.queryItems?.first(where: { $0.name == "voice_sdk_id" })?.value
    }

    /// JS `socketEnded` (session.ts) socket-failed extra: the attempt duration when
    /// measured, the network fact, and the W3C clean fact (a socket that never opened
    /// was never clean, like Android's parity).
    static func failedExtra(close: NativeV2SocketClose?, online: Bool) -> [String: Any] {
        var extra: [String: Any] = ["online": online]
        if let reason = close?.reason, !reason.isEmpty { extra["close_reason"] = reason }
        if let elapsed = close?.attemptElapsedMs, elapsed.isFinite { extra["elapsed_ms"] = elapsed }
        extra["was_clean"] = close?.wasClean ?? false
        return extra
    }

    /// JS `socketEnded` (session.ts) socket_failed error: `SocketError` with the
    /// WEBSOCKET_CONNECTION_FAILED code (45001), the close reason as its message when the
    /// close carried one, else the never-opened default.
    static let connectionFailedCode = "45001"
    static let connectionFailedName = "SocketError"
    static func failedMessage(close: NativeV2SocketClose?) -> String {
        close?.reason.flatMap { $0.isEmpty ? nil : $0 } ?? "WebSocket closed before the connection was established"
    }
}

@available(iOS 13.0, *)
private final class NativeV2Owner {
    let runtime: V2Runtime
    let environment: String
    let captureOnly: Bool
    let endpointUrl: String?
    private let credentialIdentity: [String: String]
    func matchesCredentials(_ config: TxConfig) -> Bool { credentialIdentity == Self.credentials(config) }
    private static func credentials(_ config: TxConfig) -> [String: String] {
        if let token = config.token { return ["token": token] }
        return ["login": config.sipUser ?? "", "password": config.password ?? ""]
    }
    private let queue = DispatchQueue(label: "com.telnyx.v2.native-owner")
    private var pending: [(@escaping () -> Void) -> Void] = []
    private var busy = false
    private let ingressLock = NSLock()
    private var ingressDrops: Int64 = 0
    private var drainedWaiters: [() -> Void] = []
    private var stopped = false
    private var loginType: LoginType
    private var generation: Int64 = 0
    private var voiceSdkId: String?
    private var sessionId: String?
    /// The server-issued session id of the previous connection cycle, carried as
    /// `login_started.resume_session_id` when the SDK re-logs in (JS parity).
    private var previousSessionId: String?
    private var socketUrl = ""
    private var socketStartedAt = ProcessInfo.processInfo.systemUptime
    /// The SDK client's creation time: `session_timings.time_to_ready_ms` measures
    /// the whole first connection from here (JS parity), while
    /// `connect_to_ready_ms` keeps its socket-start anchor.
    private let creationStartedAt: Double
    private var socketOpenedAt: Double?
    /// JS `socket.ended`: the current socket's end is already recorded.
    private var socketEnded = false
    private var socketAttempt = 0.0
    /// JS `socket.target.resumeVoiceSdkId`: the session identity the current socket
    /// URL resumes (only set when the URL carries `voice_sdk_id`).
    private var resumeVoiceSdkId: String?
    private var loginMethod: LoginMethod?
    private var loginStartedAt = ProcessInfo.processInfo.systemUptime
    private var ready = false
    private var loginAttempt = 0.0
    private var previousGateway: GatewayState?
    private var previousNetwork: (type: NetworkChangedPayloadNetworkType, online: Bool)?
    // JS session extras: the gateway answer behind the latest result (sanitized, for
    // gateway_check_succeeded / client_ready `server_result`), the previous gateway
    // state's time, and the first socket start (`app_wait_ms`, first connect only).
    private var lastGatewayParams: [String: Any]?
    /// RPC ids whose server rejection already became login_failed / gateway_check_failed
    /// (bounded; only the latest few matter, the TxClient error follows its frame).
    private var answeredFailureRpcIds: [String] = []
    private func noteAnsweredFailure(_ id: String) {
        answeredFailureRpcIds.append(id)
        if answeredFailureRpcIds.count > 8 { answeredFailureRpcIds.removeFirst() }
    }
    private var previousGatewayAt: Double?
    private var firstSocketStartedAt: Double?
    /// JS `onlineNow()`: the last observed path state, online when not yet known.
    private var onlineNow: Bool { previousNetwork?.online ?? true }
    private func sessionExtra(_ fields: [String: Any?]) -> [String: Kotlinx_serialization_jsonJsonElement]? {
        let present = fields.compactMapValues { $0 }
        return present.isEmpty ? nil : NativeV2RawCallOptions.kotlinOptions(present)
    }
    /// JS `serverResult`: the server's answer whole, credentials removed, nothing
    /// for a missing or empty object.
    static func serverResult(_ result: [String: Any]?) -> [String: Any]? {
        guard let result = result else { return nil }
        let clean = NativeV2RawCallOptions.sanitized(result)
        return clean.isEmpty ? nil : clean
    }
    /// Set by `suspendAfterTerminalFlush`, cleared by `configure` (a new connect): the
    /// deferred park only applies to the disconnect that requested it.
    private var pendingDisconnectSuspend = false
    #if DEBUG
    var parkDecisionObserverForTesting: ((V2DisconnectParkPolicy.Decision) -> Void)?
    #endif
    /// Bounded window the disconnect flush waits before parking the sender.
    static let disconnectFlushGrace: TimeInterval = V2TerminalFlushBackgroundHold.transmitGrace
    private let pathMonitor = NWPathMonitor()
    private var lastOutputId: String?
    private var lastOutputLabel: String?
    private var lastInputId: String?
    private var lastInputLabel: String?
    private var lastInputInventory: [String: String]?
    // Latest measured route facts shared by every call of this owner. iOS has no
    // all-available-output inventory, so only the input count and the selected-port
    // labels are cached; unknown values stay nil, never zero.
    private let factsLock = NSLock()
    // Measured once per owner from existing SDK/system context only; reused by both
    // startup events so neither invents or re-measures facts.
    private var startupFacts: NativeV2StartupFacts?
    private var cachedInputDeviceCount: Double?
    private var cachedInputLabel: String?
    private var cachedOutputLabel: String?
    /// The credential-stripped ICE servers from the client configuration, reported by
    /// `call_started.extra.ice_servers` (JS `toIceServerInfo`).
    private var iceServerRows: [[String: Any]] = []
    /// The configured signaling region, reported by `sdk_creation_started.options.region`
    /// and `call_started.sdk_options.region` (JS sends `options.region || 'auto'`).
    private var region: String = Region.auto.rawValue
    /// The client-configuration facts the JS `sdkOptions()` snapshot carries
    /// (`call_started.sdk_options`); set at construction and refreshed on configure.
    private struct SdkConfigFacts {
        var login: String?
        var debug: Bool
        var trickleIce: Bool
        var forceRelayCandidate: Bool
        var pushWhenActive: Bool
        var pushProvider: SdkOptionsPushProvider
    }
    private var configFacts: SdkConfigFacts?

    struct RouteFacts {
        let inputDeviceCount: Double?
        let inputLabel: String?
        let outputLabel: String?
    }

    func cachedRouteFacts() -> RouteFacts {
        factsLock.lock(); defer { factsLock.unlock() }
        return RouteFacts(inputDeviceCount: cachedInputDeviceCount,
                          inputLabel: cachedInputLabel,
                          outputLabel: cachedOutputLabel)
    }

    private func cacheRoute(inputDeviceCount: Double?, inputLabel: String?, outputLabel: String?) {
        factsLock.lock(); defer { factsLock.unlock() }
        if let inputDeviceCount = inputDeviceCount { cachedInputDeviceCount = inputDeviceCount }
        if let inputLabel = inputLabel { cachedInputLabel = inputLabel }
        if let outputLabel = outputLabel { cachedOutputLabel = outputLabel }
    }
    private var gatewayCheckId: String?
    private var gatewayCheckAt = ProcessInfo.processInfo.systemUptime
    private var gatewayCheckNumber = 0.0
    private var loginSucceeded = false
    private var loginSucceededAt: Double?
    private var reattachedCallIds: [String] = []
    private var pendingPush: (callId: String, origin: String, requestId: String?)?
    private var lastPushRegistrationState: String?
    private var lastPermission: AVAudioSession.RecordPermission?
    private var loginRequestId: String?
    private var appState: AppState?
    private var appObservers: [NSObjectProtocol] = []

    init?(id: String, config: TxConfig, environment: String, sequence: NativeV2Sequence, anonymous: Bool = false, creationStartedAt: Double, onDisabled: (() -> Void)? = nil) {
        self.environment = environment
        self.creationStartedAt = creationStartedAt
        self.credentialIdentity = Self.credentials(config)
        self.endpointUrl = config.callReportsV2Endpoint
        self.captureOnly = anonymous || config.captureCallReportsV2Only
        loginType = anonymous ? .anonymous : (config.token == nil ? ((config.sipUser ?? "").hasPrefix("gencred") ? .gencred : .sipCredentials) : .token)
        configFacts = Self.configFacts(config, anonymous: anonymous)
        let client = ClientInfo(environment: environment == "production" ? .production : .development,
            sdk: .ios, sdk_version: Message.SDK_VERSION, os: .ios,
            os_version: ProcessInfo.processInfo.operatingSystemVersionString,
            user_agent: Message.USER_AGENT, browser: nil)
        guard let runtime = try? AppleV2RuntimeFactory.shared.createWithServerGateAndWireFormat(sdkInstanceId: id, client: client,
            loginType: loginType, captureOnly: anonymous || config.captureCallReportsV2Only,
            enabled: config.enableCallReportsV2,
            // Shared quality warnings (0.2.5+), like Android's runtime default.
            qualityWarnings: config.enableCallReportsV2, onFrame: { print($0) },
            sequenceProvider: { KotlinLong(longLong: sequence.next()) }, endpointUrl: config.callReportsV2Endpoint, onDisabledByServer: onDisabled,
            protobuf: true) else { return nil }
        self.runtime = runtime
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let type: NetworkChangedPayloadNetworkType
            if path.status != .satisfied { type = .none }
            else if path.usesInterfaceType(.wifi) { type = .wifi }
            else if path.usesInterfaceType(.cellular) { type = .cellular }
            else if path.usesInterfaceType(.wiredEthernet) { type = .ethernet }
            else { type = .unknown }
            self.network(type: type, online: path.status == .satisfied)
        }
        #if DEBUG
        if !CallReportV2.disablePathMonitorForTesting {
            pathMonitor.start(queue: queue)
        }
        #else
        pathMonitor.start(queue: queue)
        #endif
        for (name, state) in [(UIApplication.didEnterBackgroundNotification, AppState.background),
                              (UIApplication.willEnterForegroundNotification, AppState.foreground)] {
            appObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self = self else { return }
                let timestamp = Self.timestamp()
                self.enqueue { done in
                    if state == .foreground { self.samplePermission() }
                    // These notifications are edges: entering the background means the app was in
                    // the foreground (and vice versa), so the first report names its previous state
                    // like JS (which seeds it from the page visibility) instead of omitting it.
                    let previous = self.appState ?? (state == .foreground ? .background : .foreground)
                    self.appState = state
                    self.observeShared(EventPayload.AppStateChanged(value: AppStateChangedPayload(state: state,
                        previous_state: previous, extra: nil)), timestamp: timestamp, done: done)
                }
            })
        }
        // Shared JS log mirrors (KMP 0.2.14, off by default): iOS logs neither the runtime's
        // quality warnings nor the telemetry socket lifecycle itself, so it turns both on, as JS
        // CallReportCollector._emitWarning and the webrtc-telemetry sender do. Queued ahead of
        // every configure, so the first telemetry socket is covered.
        enqueue { done in
            self.runtime.logHooks(callWarningLogs: true, telemetrySocketLogs: true) { _ in done() }
        }
    }
    var isCollecting: Bool { ingressLock.lock(); defer { ingressLock.unlock() }; return !stopped }
    func nativeFact(_ fact: String, fields: [String: Any], call: NativeV2Call? = nil, timestamp: String? = nil, shared: Bool = false) {
        var details = fields
        details["fact"] = fact; details["fact_version"] = 1; details["source"] = "ios_sdk"
        details["scope"] = call == nil ? "app" : "call"
        guard let data = try? JSONSerialization.data(withJSONObject: details),
              let json = String(data: data, encoding: .utf8),
              let payload = try? AppleV2Values.shared.nativeFact(json: json) else { return }
        let timestamp = timestamp ?? Self.timestamp()
        enqueue { done in
            if shared { self.observeShared(payload, call: call, timestamp: timestamp, done: done) }
            else { self.observe(payload, call: call, timestamp: timestamp, done: done) }
        }
    }

    /// Typed native-push ingress on the serialized owner queue. `json` is the immutable
    /// JSON text frozen at the facade boundary; no owner state and no Kotlin decode run
    /// outside the queue. The operation enqueues exactly once: inside the queue the
    /// typed factory validates and decodes the text, and the observation is handed to
    /// the runtime with the original callback time and - only when the caller supplied
    /// an explicit call target - that call's own lease. A decode failure completes the
    /// queued operation and emits nothing: the event is never substituted and never
    /// blocks the call flow. Without a genuine target the observation stays SDK-wide
    /// and the existing fanout rule applies; a stale or foreign known-call target is
    /// dropped via the lease check rather than falling back to the SDK-wide fanout.
    func nativePushEvent(name: String, json: String, timestamp: String, target: NativeV2Call?) {
        enqueue { done in
            if let target = target, target.lease == nil { done(); return }
            guard let event = try? AppleV2Values.shared.nativePush(name: name, json: json) else { done(); return }
            self.observe(event, call: target, timestamp: timestamp, done: done)
        }
    }
    private func samplePermission() {
        sampleDevices()
        let permission = AVAudioSession.sharedInstance().recordPermission
        guard lastPermission != permission else { return }
        lastPermission = permission
        let status: String
        switch permission { case .granted: status = "granted"; case .denied: status = "denied"; default: status = "undetermined" }
        var fields: [String: Any] = ["status": status]
        if permission != .undetermined { fields["granted"] = permission == .granted }
        nativeFact("microphone_permission_observed", fields: fields)
    }
    private func sampleDevices() {
        // nil availableInputs means the inventory is unknown, not empty; a measured
        // inventory (even empty) records the device count for every call snapshot.
        guard let inputs = AVAudioSession.sharedInstance().availableInputs else { return }
        let inventory = Dictionary(inputs.map { ($0.uid, $0.portName) }, uniquingKeysWith: { first, _ in first })
        cacheRoute(inputDeviceCount: Double(inventory.count), inputLabel: nil, outputLabel: nil)
        guard inventory != lastInputInventory else { return }
        let previous = lastInputInventory ?? [:]; lastInputInventory = inventory
        let listed: (String, String) -> ListedDevice = { ListedDevice(id: $0, label: $1, kind: .audioinput) }
        let devices = inventory.keys.sorted().map { listed($0, inventory[$0]!) }
        let added = inventory.keys.sorted().filter { previous[$0] == nil }.map { listed($0, inventory[$0]!) }
        let removed = previous.keys.sorted().filter { inventory[$0] == nil }.map { listed($0, previous[$0]!) }
        let timestamp = Self.timestamp()
        enqueue { done in self.observeShared(EventPayload.DeviceListChanged(value: DeviceListChangedPayload(devices: devices,
            added: added, removed: removed, extra: nil)), timestamp: timestamp, done: done) }
    }
    /// Preserve host callback order without unbounded tasks. This is not a delivery/retry queue.
    /// Bounded like the JS sender (1000 queued operations): above the cap the
    /// oldest operation is dropped and counted, and reporting keeps going - an
    /// overflow never permanently stops the capture. Credential changes replace
    /// the owner, so a dropped account-change fact cannot leave an old
    /// authenticated sender live.
    func enqueue(_ operation: @escaping (@escaping () -> Void) -> Void) {
        ingressLock.lock()
        guard !stopped else { ingressLock.unlock(); return }
        if pending.count >= NativeV2Ingress.maxPendingOperations {
            pending.removeFirst()
            ingressDrops += 1
        }
        pending.append(operation)
        let shouldStart = !busy
        busy = true
        ingressLock.unlock()
        if shouldStart { queue.async { self.drain() } }
    }
    private func drain() {
        ingressLock.lock()
        guard !pending.isEmpty else {
            busy = false
            let drops = ingressDrops
            ingressDrops = 0
            if drops > 0 {
                ingressLock.unlock()
                reportDropped(drops)
                return
            }
            let waiters = drainedWaiters
            drainedWaiters.removeAll()
            ingressLock.unlock()
            waiters.forEach { $0() }
            return
        }
        let next = pending.removeFirst()
        ingressLock.unlock()
        next { self.queue.async { self.drain() } }
    }
    /// JS parity: the drops surface once per incident as a warn log when the
    /// queue drains, never per dropped operation.
    private func reportDropped(_ drops: Int64) {
        let details = NativeV2RawCallOptions.kotlinOptions(["dropped_pending": drops])
        let timestamp = Self.timestamp()
        enqueue { done in
            self.observe(EventPayload.Logs(value: TelnyxSharedModule.LogEntry(level: .warn, category: .telemetry,
                message: "Telemetry events dropped", details: details, extra: nil)), timestamp: timestamp, done: done)
        }
    }
    #if DEBUG
    /// Test-only ingress observation: the queued count and the drop counter.
    internal func ingressStateForTesting() -> (queued: Int, drops: Int64) {
        ingressLock.lock(); defer { ingressLock.unlock() }
        return (pending.count, ingressDrops)
    }
    /// Test-only drain barrier: the queued operation blocks until `release` runs,
    /// so a test can fill the queue deterministically.
    func enqueueTestBarrier(_ release: @escaping () -> Void) {
        enqueue { done in release(); done() }
    }
    /// Test-only trivial operation: occupies the bounded queue without a runtime
    /// round trip, so a test can fill it to the cap and drain it cheaply.
    internal func enqueueNoOpForTesting() {
        enqueue { done in done() }
    }
    /// Test-only drain completion: the completion runs when the queue has fully
    /// drained - every queued operation completed and any overflow-drop report
    /// observed. Delivered synchronously when already idle, otherwise by the drain
    /// on the owner queue. A signal for tests; production behavior never depends on it.
    internal func whenDrainedForTesting(_ completion: @escaping () -> Void) {
        ingressLock.lock()
        if stopped {
            ingressLock.unlock()
            completion()
            return
        }
        if !busy && pending.isEmpty && ingressDrops == 0 {
            ingressLock.unlock()
            completion()
            return
        }
        drainedWaiters.append(completion)
        ingressLock.unlock()
    }
    #endif
    func stop() {
        pathMonitor.cancel()
        ingressLock.lock(); stopped = true; pending.removeAll(); ingressLock.unlock()
        appObservers.forEach { NotificationCenter.default.removeObserver($0) }
        runtime.shutdown { _ in }
    }
    /// The `media_permission` record for one call attempt: `kind: microphone` with the
    /// call's own lease (JS parity), carrying the 42001 error info on a denial.
    func mediaPermission(granted: Bool, afterRecovery: Bool, call: NativeV2Call) {
        let timestamp = Self.timestamp()
        enqueue { done in
            self.observe(EventPayload.MediaPermission(value: MediaPermissionPayload(
                kind: MediaPermissionKind.microphone, granted: granted, after_recovery: afterRecovery,
                error: granted ? nil : NativeV2MediaPermissionDenied.errorInfo, extra: nil)),
                call: call, timestamp: timestamp, done: done)
        }
    }
    /// A coded call-scoped `error` event recorded on this call's report only. It is never
    /// pushed to the app-facing error flow (JS parity: a denial is recorded, not surfaced).
    func error(_ info: ErrorInfo, isFatal: Bool, call: NativeV2Call) {
        let timestamp = Self.timestamp()
        enqueue { done in
            self.observe(EventPayload.Error(value: ErrorPayload.Sdk(error: info, is_fatal: isFatal, details: nil, extra: nil)),
                call: call, timestamp: timestamp, done: done)
        }
    }
    /// A coded socket-stage `error` (JS 450xx/48001 `telnyx.error`, Android
    /// `ErrorPayload.Socket`): recorded with stage `socket`, fanned out to every live call.
    func socketError(_ code: NativeV2SocketErrorCode) {
        let timestamp = Self.timestamp()
        enqueue { done in
            self.emitSocketError(code, timestamp: timestamp, done: done)
        }
    }
    private func emitSocketError(_ code: NativeV2SocketErrorCode, timestamp: String, done: @escaping () -> Void) {
        let info = ErrorInfo(name: code.name, message: code.message, code: code.code,
                             server_code: nil, server_message: nil, stack: nil)
        let payload = ErrorPayload.Socket(error: info, is_fatal: code.isFatal, details: nil, extra: nil)
        observeShared(EventPayload.Error(value: payload), timestamp: timestamp, done: done)
    }
    /// A coded `error` event from a real `TxError`: the SDK error type's name,
    /// its code family, and the message, with the server code preserved when the
    /// error carries one. The log-mirrored error path (`recordLog`) stays as is.
    /// A known call routes the error through that call's report (JS stamps the
    /// call_id of the call the error belongs to); untokenized errors raised while
    /// calls are live fan out to every call (JS stamps the active call_id).
    func error(_ error: TxError, isFatal: Bool, call: NativeV2Call? = nil, rpcId: String? = nil) {
        let timestamp = Self.timestamp()
        let info = error.telemetryErrorInfo
        enqueue { done in
            // JS: a rejected login / gateway check is its login_failed /
            // gateway_check_failed event only, never also an `error` event. The inbound
            // frame was observed first (Socket records before TxClient handles it).
            if let rpcId = rpcId, self.answeredFailureRpcIds.contains(rpcId) { done(); return }
            if let call = call {
                self.observe(EventPayload.Error(value: ErrorPayload.Sdk(error: info, is_fatal: isFatal, details: nil, extra: nil)),
                             call: call, timestamp: timestamp, done: done)
            } else {
                self.observeShared(EventPayload.Error(value: ErrorPayload.Sdk(error: info, is_fatal: isFatal, details: nil, extra: nil)),
                                   timestamp: timestamp, done: done)
            }
        }
    }
    func recordLog(_ fact: NativeV2BufferedLog, call: NativeV2Call? = nil) {
        let level: LogEntryLevel
        switch fact.level {
        case .error: level = .error
        case .warning: level = .warn
        case .stats, .verto: level = .debug
        case .none: return
        default: level = .info
        }
        let category: LogCategory
        switch fact.category {
        case .connection: category = .connection
        case .call: category = .call
        case .media: category = .media
        case .ice: category = .ice
        case .iceCandidateError: category = .iceCandidateError
        case .telemetry: category = .telemetry
        case .warning: category = .warning
        case .error: category = .error
        case .general: category = .general
        }
        enqueue { done in
            // JS `forwardSdkLog`: an error-level SDK line is a `logs` entry (category
            // `error`), never an `error` event; error events come only from coded SDK
            // errors (TxError path), so every emitted error carries its SDK code.
            self.observe(EventPayload.Logs(value: TelnyxSharedModule.LogEntry(level: level, category: category,
                message: fact.message, details: nil, extra: nil)), call: call, timestamp: fact.timestamp, done: done)
        }
    }

    /// The measured startup facts for this owner, read once from existing SDK context
    /// (Message.SDK_VERSION, Bundle.main identity/versions, OS version) and the approved
    /// `hw.machine` sysctl; blanks and unknowns are omitted by NativeV2StartupFacts.
    private func startupFactsJSON() -> [String: Any] {
        factsLock.lock(); defer { factsLock.unlock() }
        let facts: NativeV2StartupFacts
        if let cached = startupFacts {
            facts = cached
        } else {
            let simulator: Bool
            #if targetEnvironment(simulator)
            simulator = true
            #else
            simulator = false
            #endif
            let debugBuild: Bool
            #if DEBUG
            debugBuild = true
            #else
            debugBuild = false
            #endif
            facts = NativeV2StartupFacts.read(debugBuild: debugBuild, simulator: simulator,
                                              machine: NativeV2Owner.machineIdentifier())
            startupFacts = facts
        }
        return facts.toJson()
    }

    private static func machineIdentifier() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 1 else { return "" }
        var value = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &value, &size, nil, 0)
        return String(cString: value)
    }

    /// The app-provided client options as `sdk_creation_started.raw_client_options`:
    /// the whole TxConfig with credentials redacted by the shared sanitizer (password,
    /// token and token-like keys keep only `[REDACTED]`; JWT/Bearer text is scrubbed in
    /// place), so the report never carries a credential.
    private static func rawClientOptions(_ config: TxConfig) -> [String: Any] {
        NativeV2RawCallOptions.clientOptions(config)
    }

    func creationStarted(_ config: TxConfig, iceServers: [[String: Any]] = [], region: String = Region.auto.rawValue) {
        // Facts and timestamp are captured synchronously at the observation point, before
        // the async enqueue; the Kotlin-owned typed decode runs once and any failure is
        // content-free (the event is skipped, never substituted, and the queue is intact).
        factsLock.lock(); self.region = region; factsLock.unlock()
        let facts = startupFactsJSON()
        let timestamp = Self.timestamp()
        let payload = NativeV2StartupPayloads.creationStarted(
            login: config.sipUser, debug: config.debug,
            loginType: config.token != nil ? "token" : ((config.sipUser ?? "").hasPrefix("gencred") ? "gencred" : "sip_credentials"),
            trickleIce: config.useTrickleIce,
            forceRelayCandidate: config.forceRelayCandidate,
            pushWhenActive: config.pushWhenActive,
            pushProvider: config.pushNotificationConfig == nil ? "none" : "apns",
            telemetryEnabled: !captureOnly, facts: facts, iceServers: iceServers, region: region,
            rawClientOptions: Self.rawClientOptions(config))
        guard let event = NativeV2Owner.startupEvent(payload, factory: { try AppleV2Values.shared.sdkCreationStarted(json: $0) }) else { return }
        enqueue { done in self.observe(event, timestamp: timestamp, done: done) }
    }
    func created(durationMs: Double, sdkId: String) {
        let facts = startupFactsJSON()
        let mediaFacts = NativeV2StartupMedia.facts()
        let timestamp = Self.timestamp()
        let payload = NativeV2StartupPayloads.created(durationMs: durationMs, sdkInstanceId: sdkId, facts: facts, mediaFacts: mediaFacts)
        guard let event = NativeV2Owner.startupEvent(payload, factory: { try AppleV2Values.shared.sdkCreated(json: $0) }) else { return }
        enqueue { done in self.observe(event, timestamp: timestamp, done: done) }
    }

    /// Serializes the plain payload dictionary to JSON text (sorted keys, well under the
    /// factory's 16 KiB byte bound) and hands it to the Kotlin-owned typed factory. A
    /// serialization or decode failure yields nil: the event is skipped without a
    /// substitute and without enqueueing anything, so the owner queue never stalls.
    private static func startupEvent(_ payload: [String: Any], factory: (String) throws -> EventPayload) -> EventPayload? {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return try? factory(json)
    }
    func gateway(_ state: GatewayStates) {
        let mapped: GatewayState
        switch state {
        case .UNREGED: mapped = .unreged
        case .TRYING: mapped = .trying
        case .REGISTER: mapped = .register_
        case .REGED: mapped = .reged
        case .UNREGISTER: mapped = .unregister
        case .FAILED: mapped = .failed
        case .FAIL_WAIT: mapped = .failWait
        case .EXPIRED: mapped = .expired
        case .NOREG: mapped = .noreg
        }
        let timestamp = Self.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        enqueue { done in
            let previous = self.previousGateway; self.previousGateway = mapped
            let previousAt = self.previousGatewayAt; self.previousGatewayAt = observedAt
            // iOS learns the gateway state only from the gatewayState poll's answer
            // (JS source `result`); it has no gateway notification path.
            self.observeShared(EventPayload.GatewayState(value: GatewayStatePayload(state: mapped,
                raw_state: state.rawValue, previous_state: previous,
                extra: self.sessionExtra(["since_previous_ms": previousAt.map { max(0, observedAt - $0) * 1000 },
                                          "source": "result"]))), timestamp: timestamp, done: done)
        }
    }
    private static func gatewayState(_ state: GatewayStates) -> GatewayState {
        switch state {
        case .UNREGED: return .unreged
        case .TRYING: return .trying
        case .REGISTER: return .register_
        case .REGED: return .reged
        case .UNREGISTER: return .unregister
        case .FAILED: return .failed
        case .FAIL_WAIT: return .failWait
        case .EXPIRED: return .expired
        case .NOREG: return .noreg
        }
    }
    func gatewayCheckStarted(id: String) {
        let timestamp = Self.timestamp(); let observedAt = ProcessInfo.processInfo.systemUptime
        enqueue { done in
            self.gatewayCheckId = id; self.gatewayCheckAt = observedAt; self.gatewayCheckNumber += 1
            self.observeShared(EventPayload.GatewayCheckStarted(value: GatewayCheckStartedPayload(
                check_number: self.gatewayCheckNumber, extra: self.sessionExtra(["rpc_id": id.isEmpty ? nil : id]))),
                timestamp: timestamp, done: done)
        }
    }
    func gatewayCheckResult(_ state: GatewayStates, id: String, params: [String: Any]? = nil) {
        let timestamp = Self.timestamp(); let observedAt = ProcessInfo.processInfo.systemUptime
        let serverResult = Self.serverResult(params)
        enqueue { done in
            // The REGED answer's params also feed the next client_ready (JS clientReady(params)).
            if params != nil { self.lastGatewayParams = serverResult }
            guard self.gatewayCheckId == id else { done(); return }
            self.gatewayCheckId = nil
            self.observeShared(EventPayload.GatewayCheckSucceeded(value: GatewayCheckSucceededPayload(
                check_number: self.gatewayCheckNumber, state: Self.gatewayState(state), raw_state: state.rawValue,
                response_time_ms: max(0, observedAt - self.gatewayCheckAt) * 1000,
                extra: self.sessionExtra(["rpc_id": id.isEmpty ? nil : id, "server_result": serverResult]))),
                timestamp: timestamp, done: done)
        }
    }
    func inputDevice(id: String, label: String) {
        // Timestamp captured before queueing: the event time is the callback time, not the drain time.
        let timestamp = Self.timestamp()
        enqueue { done in
            self.sampleDevices()
            self.cacheRoute(inputDeviceCount: nil, inputLabel: label, outputLabel: nil)
            // JS `_sendInitialDevices` (call.ts) / Android parity: each call announces the
            // microphone it starts with once, `initial = true`, stamped with that call; a
            // route report between calls is a plain session-level change (no `initial`).
            let pending = self.liveCalls.values.filter { !$0.inputInitialSent }
            guard self.lastInputId != id || !pending.isEmpty else { done(); return }
            self.lastInputId = id; self.lastInputLabel = label
            pending.forEach { $0.inputInitialSent = true }
            self.observeShared(EventPayload.InputDeviceChanged(value: DeviceChangedPayload(device: DeviceInfo(id: id, label: label),
                device_count: self.cachedRouteFacts().inputDeviceCount.map { KotlinDouble(double: $0) },
                extra: nil, initial: pending.isEmpty ? nil : KotlinBoolean(bool: true))), timestamp: timestamp, done: done)
        }
    }
    func network(_ state: NetworkMonitor.NetworkState) {
        let mapped: NetworkChangedPayloadNetworkType
        switch state {
        case .wifi: mapped = .wifi
        case .cellular: mapped = .cellular
        case .vpn: mapped = .vpn
        case .noConnection: mapped = .none
        }
        network(type: mapped, online: state != .noConnection)
    }
    private func network(type: NetworkChangedPayloadNetworkType, online: Bool) {
        let timestamp = Self.timestamp()
        enqueue { done in
            let previous = self.previousNetwork
            // JS parity: identical consecutive states never re-emit, and each transition
            // names its trigger; the offline/online edge is reported explicitly.
            if let previous = previous, previous.type == type, previous.online == online { done(); return }
            let trigger: String
            if previous == nil { trigger = "initial" }
            else if previous!.online && !online { trigger = "offline" }
            else if !previous!.online && online { trigger = "online" }
            else { trigger = "connection_change" }
            self.previousNetwork = (type, online)
            // JS `SignalingHealthMonitor`: the `offline` edge also raises NETWORK_OFFLINE
            // (48001, non-fatal), recorded right after the network fact on the live calls.
            let offlineEdge = trigger == "offline"
            self.observeShared(EventPayload.NetworkChanged(value: NetworkChangedPayload(initial: previous == nil,
                network_type: type, online: online, effective_type: nil,
                downlink_mbps: nil, extra: NativeV2RawCallOptions.kotlinOptions(["trigger": trigger]))),
                timestamp: timestamp, done: offlineEdge ? {
                    self.emitSocketError(.networkOffline, timestamp: timestamp, done: done)
                } : done)
        }
    }
    func outputDevice(id: String, label: String) {
        let timestamp = Self.timestamp()
        enqueue { done in
            self.sampleDevices()
            self.cacheRoute(inputDeviceCount: nil, inputLabel: nil, outputLabel: label)
            // A call without its initial output yet (begin() saw no route) takes this one.
            let pending = self.liveCalls.values.filter { !$0.outputInitialSent }
            guard self.lastOutputId != id || !pending.isEmpty else { done(); return }
            self.lastOutputId = id; self.lastOutputLabel = label
            pending.forEach { $0.outputInitialSent = true }
            // device_count stays nil: currentRoute.outputs is the selected output, not an
            // inventory, and iOS has no public all-available-output inventory to measure.
            self.observeShared(EventPayload.OutputDeviceChanged(value: DeviceChangedPayload(device: DeviceInfo(id: id, label: label),
                device_count: nil, extra: nil, initial: pending.isEmpty ? nil : KotlinBoolean(bool: true))),
                timestamp: timestamp, done: done)
        }
    }
    func socketStarted(url: String) {
        let timestamp = Self.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        let resume = NativeV2SocketFacts.resumeVoiceSdkId(from: url)
        enqueue { done in
            self.socketUrl = url; self.socketStartedAt = observedAt; self.socketOpenedAt = nil
            self.socketEnded = false
            if self.firstSocketStartedAt == nil { self.firstSocketStartedAt = observedAt }
            self.socketAttempt += 1; self.ready = false
            self.resumeVoiceSdkId = resume
            self.observeShared(EventPayload.SocketConnectStarted(value: SocketConnectStartedPayload(
                url: url, final_url: url, region: nil, rtc_ip: nil, rtc_port: nil,
                use_canary_server: false, skip_last_voice_sdk_id: false, skip_trailing: false,
                resume_voice_sdk_id: resume, is_reconnect: self.socketAttempt > 1,
                extra: self.sessionExtra(["attempt": self.socketAttempt, "online": self.onlineNow]))),
                timestamp: timestamp, done: done)
        }
    }

    /// JS `socketEnded` (session.ts): one end per socket, and the socket's own history
    /// picks the record: `socket_failed` when it never opened, else `socket_closed`.
    /// Starscream reports a server close or a transport error and then its own
    /// `.cancelled` teardown for the same socket; only the first end is recorded.
    /// A transport error on an open socket carries no close frame, so its close code
    /// is 1006 (RFC 6455 §7.1.5; the browser's close event for a lost network).
    func socketClosed(code: Int?, local: Bool, reconnect: Bool, transportError: Bool, close: NativeV2SocketClose?) {
        let timestamp = Self.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        enqueue { done in
            guard !self.socketEnded else { done(); return }
            self.socketEnded = true
            if self.socketOpenedAt == nil {
                let failedExtra = NativeV2SocketFacts.failedExtra(close: close, online: self.onlineNow)
                let failure = CodedErrorInfo(name: NativeV2SocketFacts.connectionFailedName,
                                             message: NativeV2SocketFacts.failedMessage(close: close),
                                             code: NativeV2SocketFacts.connectionFailedCode,
                                             server_code: nil, server_message: nil, stack: nil)
                self.observeShared(EventPayload.SocketFailed(value: SocketFailedPayload(
                    error: failure,
                    close_code: code.map { KotlinDouble(double: Double($0)) }, attempt: self.socketAttempt,
                    will_retry: reconnect, extra: NativeV2RawCallOptions.kotlinOptions(failedExtra))), timestamp: timestamp, done: done)
            } else {
                // JS `socketEnded` (session.ts): the close reason rides whole, the
                // measured counters always carry, and the since-last timings and the
                // clean fact only when observed.
                var extra: [String: Any] = ["online": self.onlineNow]
                if let close = close {
                    extra["frames_sent"] = close.framesSent
                    extra["frames_received"] = close.framesReceived
                    if let wasClean = close.wasClean { extra["was_clean"] = wasClean }
                    if let buffered = close.bufferedAmount { extra["buffered_amount"] = buffered }
                    if let sinceSent = close.sinceLastSentMs { extra["since_last_sent_ms"] = sinceSent }
                    if let sinceReceived = close.sinceLastReceivedMs { extra["since_last_received_ms"] = sinceReceived }
                }
                let closeCode = code ?? (transportError ? 1006 : nil)
                self.observeShared(EventPayload.SocketClosed(value: SocketClosedPayload(
                    close_code: closeCode.map { KotlinDouble(double: Double($0)) },
                    reason: close?.reason.flatMap { $0.isEmpty ? nil : $0 },
                    closed_by: Self.socketClosedBy(local: local, code: closeCode),
                    open_duration_ms: self.socketOpenedAt.map { max(0, observedAt - $0) * 1000 } ?? 0,
                    will_reconnect: KotlinBoolean(bool: reconnect),
                    extra: NativeV2RawCallOptions.kotlinOptions(extra))), timestamp: timestamp, done: done)
            }
        }
    }

    /// JS `closedBy`: a client-requested teardown is `client`, a missing close code is
    /// `unknown`, 1006 is the network dropping it, any other close frame is the server's.
    static func socketClosedBy(local: Bool, code: Int?) -> SocketClosedPayloadClosedBy {
        if local { return .client }
        guard let code = code else { return .unknown }
        return code == 1006 ? .network : .server
    }
    func opened() {
        let timestamp = Self.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        enqueue { done in
            self.generation += 1
            self.previousSessionId = self.sessionId
            self.sessionId = nil
            self.runtime.updateSignalingContext(generation: KotlinLong(longLong: self.generation),
                voiceSdkId: self.voiceSdkId, serverSessionId: nil, loginType: self.loginType) { _ in
                    self.socketOpenedAt = observedAt
                    self.observeShared(EventPayload.SocketConnected(value: SocketConnectedPayload(
                        url: self.socketUrl, final_url: self.socketUrl, region: nil, rtc_ip: nil, rtc_port: nil,
                        use_canary_server: false, skip_last_voice_sdk_id: false, skip_trailing: false,
                        resume_voice_sdk_id: self.resumeVoiceSdkId, connect_duration_ms: max(0, observedAt - self.socketStartedAt) * 1000,
                        extra: self.sessionExtra(["attempt": self.socketAttempt]))), timestamp: timestamp, done: done)
                }
        }
    }
    /// SDK-scope push_registration statement: the iOS SDK observes only that a push
    /// integration is declared and active on the client configuration. Token states
    /// belong to the host PushKit delegate and arrive through the public reporting
    /// hook; availability is never a backend-registration acknowledgment. The payload
    /// is frozen here and decoded inside the owner queue; the single enqueue happens
    /// before the configure operation is queued, so the queue never nests.
    private func announcePushRegistration(_ config: TxConfig) {
        guard config.pushNotificationConfig != nil, lastPushRegistrationState != "configured" else { return }
        lastPushRegistrationState = "configured"
        let payload = NativeV2PushPayloads.registration(
            state: "configured", observationSource: "sdk_entry", provider: "apns",
            observationId: NativeV2PushObservation.newObservationId())
        guard let json = NativeV2PushObservation.frozenJSON(payload) else { return }
        nativePushEvent(name: "push_registration", json: json,
                        timestamp: Self.timestamp(), target: nil)
    }

    /// The JS `sdkOptions()` facts read from the client configuration; no credentials
    /// ever ride along (`login` drops the token/anonymous methods, JS parity).
    private static func configFacts(_ config: TxConfig, anonymous: Bool) -> SdkConfigFacts {
        let tokenMethod = config.token != nil ? LoginType.token : nil
        let loginType = anonymous ? nil : (tokenMethod ?? ((config.sipUser ?? "").hasPrefix("gencred") ? .gencred : .sipCredentials))
        return SdkConfigFacts(login: (loginType == .token || loginType == .anonymous) ? nil : config.sipUser,
            debug: config.debug,
            trickleIce: config.useTrickleIce,
            forceRelayCandidate: config.forceRelayCandidate,
            pushWhenActive: config.pushWhenActive,
            pushProvider: config.pushNotificationConfig == nil ? .none : .apns)
    }

    /// The JS `sdkOptions()` snapshot for `call_started.sdk_options`, built from the
    /// client configuration and the resolved region (Android builds the same struct
    /// instead of relying on the shared runtime's fill).
    private func callSdkOptions() -> SdkOptions {
        factsLock.lock()
        let rows = iceServerRows
        let region = self.region
        let facts = configFacts
        factsLock.unlock()
        let servers = rows.compactMap { row -> IceServerInfo? in
            guard let url = row["url"] as? String, !url.isEmpty else { return nil }
            return IceServerInfo(url: url, has_credential: (row["has_credential"] as? Bool) ?? false)
        }
        let loginType: SdkOptionsLoginType
        switch self.loginType {
        case .token: loginType = .token
        case .anonymous: loginType = .anonymous
        case .gencred: loginType = .gencred
        default: loginType = .sipCredentials
        }
        return SdkOptions(login: facts?.login, debug: facts?.debug ?? false, login_type: loginType,
            explicit_rtc_provided: false, use_canary: nil, skip_trailing: false, region: region,
            keep_connection_alive_on_socket_close: KotlinBoolean(bool: false),
            hangup_on_before_unload: KotlinBoolean(bool: false),
            trickle_ice: facts?.trickleIce ?? false, prefetch_ice_candidates: KotlinBoolean(bool: false),
            force_relay_candidate: KotlinBoolean(bool: facts?.forceRelayCandidate ?? false),
            muted_mic_on_start: KotlinBoolean(bool: false),
            push_when_active: KotlinBoolean(bool: facts?.pushWhenActive ?? false),
            early_sdp_answer: KotlinBoolean(bool: false),
            media_permissions_recovery: KotlinBoolean(bool: false),
            ice_servers: servers, custom_ice_servers: false,
            push_provider: facts?.pushProvider ?? .none, log_level: .info,
            telemetry_enabled: !captureOnly, auto_reconnect: false)
    }

    func configure(_ config: TxConfig, iceServers: [[String: Any]] = [], region: String = Region.auto.rawValue) {
        factsLock.lock(); iceServerRows = iceServers; self.region = region
        configFacts = Self.configFacts(config, anonymous: false); factsLock.unlock()
        announcePushRegistration(config)
        enqueue { done in
            // A new connect cancels the deferred disconnect park of the previous cycle.
            self.pendingDisconnectSuspend = false
            self.samplePermission()
            // Initial route facts before any route callback: the selected input/output
            // and the measured inventory are cached now so calls begun earlier or later
            // still snapshot from these facts. Reading the route never selects or
            // activates audio.
            if let input = AVAudioSession.sharedInstance().currentRoute.inputs.first {
                self.inputDevice(id: input.uid, label: input.portName)
            }
            if let output = AVAudioSession.sharedInstance().currentRoute.outputs.first {
                self.outputDevice(id: output.uid, label: output.portName)
            }
            self.loginType = config.token == nil ? ((config.sipUser ?? "").hasPrefix("gencred") ? .gencred : .sipCredentials) : .token
            let credentials: [String: Any]
            if let token = config.token { credentials = ["login_token": token] }
            else { credentials = ["login": config.sipUser ?? "", "passwd": config.password ?? ""] }
            guard config.enableCallReportsV2,
                  let bytes = try? JSONSerialization.data(withJSONObject: credentials),
                  let text = String(data: bytes, encoding: .utf8) else {
                self.runtime.configure(credentials: nil) { _ in done() }; return
            }
            self.runtime.updateSignalingContext(generation: self.generation > 0 ? KotlinLong(longLong: self.generation) : nil,
                voiceSdkId: self.voiceSdkId, serverSessionId: self.sessionId, loginType: self.loginType) { _ in
                AppleV2Values.shared.configureCredentials(runtime: self.runtime, json: text) { _ in
                    self.runtime.resumeTelemetry { _ in done() }
                }
            }
        }
    }
    func context(voiceSdkId: String?, sessionId: String?) {
        enqueue { done in
            if let voiceSdkId = voiceSdkId { self.voiceSdkId = voiceSdkId }
            if let sessionId = sessionId { self.sessionId = sessionId }
            self.runtime.updateSignalingContext(generation: self.generation > 0 ? KotlinLong(longLong: self.generation) : nil,
                voiceSdkId: self.voiceSdkId, serverSessionId: self.sessionId, loginType: self.loginType) { _ in done() }
        }
    }
    func observe(_ payload: EventPayload, call: NativeV2Call? = nil, timestamp: String? = nil, done: @escaping () -> Void) {
        runtime.observe(payload: payload, timestamp: timestamp, lease: call?.lease, noActiveCall: call == nil,
            telnyxLegId: call?.legId, telnyxSessionId: call?.sessionId) { _ in done() }
    }
    /// Shared session fact (network, socket lifecycle, login, gateway, client_ready/session_timings,
    /// device and app-state changes, untokenized session error) raised while calls are live: the
    /// recorder fans it out to every active call (JS stamps the active call_id; Android uses the same
    /// default fan-out), and stays call-less when nothing is active. An explicit call target keeps
    /// its own lease. SDK creation, logs and signaling records keep their own scoping via `observe`.
    /// JS `_sendInitialDevices` / Android (68a62415): the microphone and output in use when a
    /// call starts are that call's own initial device events (owner queue).
    private func announceInitialDevices(_ call: NativeV2Call, timestamp: String) {
        if let inputId = lastInputId {
            call.inputInitialSent = true
            observe(EventPayload.InputDeviceChanged(value: DeviceChangedPayload(
                device: DeviceInfo(id: inputId, label: lastInputLabel ?? ""),
                device_count: cachedRouteFacts().inputDeviceCount.map { KotlinDouble(double: $0) },
                extra: nil, initial: KotlinBoolean(bool: true))),
                call: call, timestamp: timestamp, done: {})
        }
        if let outputId = lastOutputId {
            call.outputInitialSent = true
            observe(EventPayload.OutputDeviceChanged(value: DeviceChangedPayload(
                device: DeviceInfo(id: outputId, label: lastOutputLabel ?? ""),
                device_count: nil, extra: nil, initial: KotlinBoolean(bool: true))),
                call: call, timestamp: timestamp, done: {})
        }
    }
    func observeShared(_ payload: EventPayload, call: NativeV2Call? = nil, timestamp: String? = nil, done: @escaping () -> Void) {
        runtime.observe(payload: payload, timestamp: timestamp, lease: call?.lease, noActiveCall: false,
            telnyxLegId: call?.legId, telnyxSessionId: call?.sessionId) { _ in done() }
    }
    func signaling(_ text: String, outbound: Bool) {
        // Construct JsonElement entirely in Kotlin: nested JsonObject values bridge to
        // NSDictionary through generic Swift maps and cannot safely cast back to JsonElement.
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = try? AppleV2Values.shared.signalingMessage(json: text, outbound: outbound) else { return }
        let timestamp = Self.timestamp()
        if outbound, let method = object["method"] as? String,
           ["login", "anonymous_login", "telnyx_rtc.login", "telnyx_rtc.anonymous_login"].contains(method),
           let params = object["params"] as? [String: Any] {
            let observedAt = ProcessInfo.processInfo.systemUptime
            let login: LoginMethod
            if method == "anonymous_login" || method == "telnyx_rtc.anonymous_login" {
                login = LoginMethod.Anonymous(target_type: params["target_type"] as? String ?? "", target_id: params["target_id"] as? String ?? "")
            } else if params["login_token"] != nil { login = LoginMethod.Token() }
            else {
                let username = params["login"] as? String ?? ""
                login = username.hasPrefix("gencred") ? LoginMethod.Gencred(username: username) : LoginMethod.SipCredentials(username: username)
            }
            enqueue { done in
                self.loginSucceeded = false; self.loginSucceededAt = nil
                self.loginMethod = login; self.loginRequestId = object["id"] as? String
                self.loginStartedAt = observedAt; self.loginAttempt += 1; self.ready = false
                let rpcId = object["id"] as? String
                self.observeShared(EventPayload.LoginStarted(value: LoginStartedPayload(method: login,
                    is_reconnect: self.generation > 1,
                    resume_session_id: (self.generation > 1) ? self.previousSessionId : nil,
                    extra: self.sessionExtra(["attempt": self.loginAttempt,
                                              "rpc_id": (rpcId?.isEmpty ?? true) ? nil : rpcId]))),
                    timestamp: timestamp, done: done)
            }
        }
        if !outbound, let result = object["result"] as? [String: Any], result["sessid"] is String,
           let id = object["id"] as? String {
            let observedAt = ProcessInfo.processInfo.systemUptime
            let serverResult = Self.serverResult(result)
            enqueue { done in
                guard id == self.loginRequestId, !self.loginSucceeded, let method = self.loginMethod else { done(); return }
                self.loginSucceeded = true; self.loginSucceededAt = observedAt; self.loginRequestId = nil
                self.observeShared(EventPayload.LoginSucceeded(value: LoginSucceededPayload(method: method,
                    is_reconnect: self.generation > 1, login_duration_ms: max(0, observedAt - self.loginStartedAt) * 1000,
                    extra: self.sessionExtra(["attempt": self.loginAttempt, "server_result": serverResult]))),
                    timestamp: timestamp, done: done)
            }
        }
        if !outbound, let error = object["error"] as? [String: Any], let id = object["id"] as? String {
            // JS toErrorInfo on a raw Verto error object: name ServerError, the server's
            // code/message under server_code/server_message, the message itself scrubbed;
            // `code` is the SDK code (login: CODE_LOGIN_FAILED 46001 fallback; gateway: only
            // a 4xxxx server code).
            let rawCode = error["code"].map { String(describing: $0) }
            let message = (error["message"] as? String).flatMap(NativeV2RawCallOptions.scrubText) ?? ""
            let sdkRangeCode = (error["code"] as? NSNumber).map { $0.intValue }.flatMap { (40000..<50000).contains($0) ? String($0) : nil }
            let observedAt = ProcessInfo.processInfo.systemUptime
            enqueue { done in
                if id == self.loginRequestId, let method = self.loginMethod {
                    self.loginRequestId = nil; self.noteAnsweredFailure(id)
                    self.observeShared(EventPayload.LoginFailed(value: LoginFailedPayload(method: method,
                        is_reconnect: self.generation > 1,
                        error: CodedErrorInfo(name: "ServerError", message: message, code: sdkRangeCode ?? "46001",
                            server_code: rawCode, server_message: message.isEmpty ? nil : message, stack: nil),
                        will_retry: false,
                        extra: self.sessionExtra(["attempt": self.loginAttempt,
                                                  "duration_ms": max(0, observedAt - self.loginStartedAt) * 1000]))),
                        timestamp: timestamp, done: done)
                } else if id == self.gatewayCheckId {
                    self.gatewayCheckId = nil; self.noteAnsweredFailure(id)
                    self.observeShared(EventPayload.GatewayCheckFailed(value: GatewayCheckFailedPayload(check_number: self.gatewayCheckNumber,
                        error: ErrorInfo(name: "ServerError", message: message, code: sdkRangeCode, server_code: rawCode,
                            server_message: message.isEmpty ? nil : message, stack: nil), will_retry: false,
                        extra: self.sessionExtra(["rpc_id": id.isEmpty ? nil : id,
                                                  "response_time_ms": max(0, observedAt - self.gatewayCheckAt) * 1000]))),
                        timestamp: timestamp, done: done)
                } else { done() }
            }
        }
        enqueue { done in
            self.observe(payload, timestamp: timestamp, done: done)
        }
    }
    func clientReady() {
        let timestamp = Self.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        enqueue { done in
            guard !self.ready, self.loginSucceeded else { done(); return }
            self.ready = true
            let reattachedCallIds = self.reattachedCallIds
            self.reattachedCallIds = []
            // JS clientReady(params): the REGED answer's call_report_id and state, and the
            // answer whole under server_result.
            let params = self.lastGatewayParams
            let readyExtra = self.sessionExtra([
                "call_report_id": (params?["call_report_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                "gateway_state": (params?["state"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                "server_result": params])
            // JS `app_wait_ms`: client creation → the first connect, on the first connect only.
            let appWait: Double? = self.generation > 1 ? nil
                : self.firstSocketStartedAt.map { max(0, $0 - self.creationStartedAt) * 1000 }
            self.observeShared(EventPayload.ClientReady(value: ClientReadyPayload(is_reconnect: self.generation > 1,
                    remote_element_provided: nil, mic_id_provided: false, speaker_id_provided: nil,
                    reattached_call_ids: reattachedCallIds, extra: readyExtra)), timestamp: timestamp) {
                    self.observeShared(EventPayload.SessionTimings(value: SessionTimingsPayload(is_reconnect: self.generation > 1,
                        time_to_ready_ms: max(0, observedAt - self.creationStartedAt) * 1000,
                        connect_to_ready_ms: max(0, observedAt - self.socketStartedAt) * 1000,
                        app_wait_ms: appWait.map { KotlinDouble(double: $0) }, socket_connect_ms: self.socketOpenedAt.map { KotlinDouble(double: max(0, $0 - self.socketStartedAt) * 1000) },
                        login_ms: self.loginSucceededAt.map { KotlinDouble(double: max(0, $0 - self.loginStartedAt) * 1000) },
                        login_to_ready_ms: self.loginSucceededAt.map { KotlinDouble(double: max(0, observedAt - $0) * 1000) },
                        socket_attempts: self.socketAttempt, login_attempts: self.loginAttempt,
                        started_by_push: nil, push_to_ready_ms: nil, extra: nil)), timestamp: timestamp, done: done)
            }
        }
    }
    /// The server's `reattached_sessions` for this connect cycle, reported on the
    /// next clientReady (`reattached_call_ids`) and then cleared.
    func reattachedSessions(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        enqueue { done in
            self.reattachedCallIds = ids
            done()
        }
    }
    /// Drops a call from the live registry once its terminal `call_ended` was observed,
    /// so a recovery reattach for the same call ID no longer treats it as recoverable.
    func removeLiveCall(_ call: NativeV2Call) {
        guard let lease = call.lease else { return }
        if liveCalls[lease.callId] === call { liveCalls.removeValue(forKey: lease.callId) }
    }
    /// Calls owned by this instance that have begun and not ended, by call ID. A recovery
    /// reattach of the same call ID ends the previous segment (network_lost with the
    /// sdk:attach-recovery initiator) before the same-id lease is reissued.
    private var liveCalls: [String: NativeV2Call] = [:]
    func begin(id: String, outbound: Bool, reattach: Bool, trickleIce: Bool, forceRelay: Bool, iceServerCount: Int, legId: String?, sessionId: String?, callOptions: [String: Any]?) -> NativeV2Call {
        let call = NativeV2Call(owner: self, outbound: outbound)
        call.legId = legId; call.sessionId = sessionId
        let options = callOptions ?? [:]
        // JS order on a recovery attach: the old segment's call_ended is stamped before
        // the reattached segment's call_started (07b6e4b3 / d6c00243).
        let segmentEndTimestamp = Self.timestamp()
        let timestamp = Self.timestamp()
        let recovering = liveCalls.removeValue(forKey: id)
        if reattach, let recovering = recovering { call.inheritPairMemory(from: recovering) }
        enqueue { done in
            let beginSegment: () -> Void = {
                self.runtime.beginCall(callId: id) { lease, _ in
                    self.liveCalls[id] = call
                    call.lease = lease
                    guard lease != nil else { done(); return }
                    let callOptions = CallOptions(direction: outbound ? .outbound : .inbound,
                        caller_number: NativeV2RawCallOptions.optionString(options, "callerNumber"),
                        caller_name: NativeV2RawCallOptions.optionString(options, "callerName"),
                        destination_number: NativeV2RawCallOptions.optionString(options, "destinationNumber"),
                        audio: BooleanOrConstraints.Enabled(value: true), video: BooleanOrConstraints.Enabled(value: false),
                        trickle_ice: trickleIce, force_relay_candidate: KotlinBoolean(bool: forceRelay), prefetch_ice_candidates: nil,
                        keep_connection_alive_on_socket_close: nil, custom_ice_servers: false, ice_servers_count: Double(iceServerCount),
                        use_stereo: nil, use_sdp_as_bandwidth: nil, sdp_as_bandwidth_kbps: nil, preferred_codecs: NativeV2RawCallOptions.preferredCodecNames(options),
                        custom_header_names: NativeV2RawCallOptions.customHeaderNames(options), remote_element_provided: nil, local_element_provided: nil,
                        mic_id_provided: false, speaker_id_provided: nil, camera_id_provided: nil, is_reattach: reattach)
                    let raw = Self.rawCallOptions(options)
                    let sdkOptions = self.callSdkOptions()
                    var extraFields: [String: Any] = ["online": self.onlineNow]
                    self.factsLock.lock(); let iceRows = self.iceServerRows; self.factsLock.unlock()
                    if !iceRows.isEmpty { extraFields["ice_servers"] = iceRows }
                    self.observe(EventPayload.CallStarted(value: CallStartedPayload(options: callOptions,
                        raw_call_options: raw, sdk_options: sdkOptions, active_calls: nil,
                        extra: extraFields.isEmpty ? nil : NativeV2RawCallOptions.kotlinOptions(extraFields))),
                        call: call, timestamp: timestamp, done: done)
                    self.announceInitialDevices(call, timestamp: timestamp)
                    if !outbound, !reattach {
                        // JS parity: an inbound call's state path starts at new, then rings
                        // while the INVITE is presented; answer() moves it to answering.
                        self.observe(EventPayload.CallState(value: CallStatePayload(state: .theNew,
                            previous_state: .theNew, extra: call.stateExtra(at: ProcessInfo.processInfo.systemUptime, peer: nil))),
                            call: call, timestamp: timestamp, done: {})
                        self.observe(EventPayload.CallState(value: CallStatePayload(state: .ringing,
                            previous_state: .theNew, extra: call.stateExtra(at: ProcessInfo.processInfo.systemUptime, peer: nil))),
                            call: call, timestamp: timestamp, done: {})
                        call.previous = .ringing
                        call.lastNonTerminal = .ringing
                    }
                    guard reattach, let _ = recovering else { return }
                    // JS parity: the reattached segment starts in recovery, then goes active.
                    self.observe(EventPayload.CallState(value: CallStatePayload(state: .recovering,
                        previous_state: .theNew, extra: nil)), call: call, timestamp: timestamp, done: {})
                    call.previous = .recovering
                    call.answeredAt = ProcessInfo.processInfo.systemUptime
                }
            }
            guard let recovering = recovering else { beginSegment(); return }
            // A recovery attach replaces the live call segment (JS `sdk:attach-recovery`):
            // the old segment ends network_lost with NORMAL_CLEARING before the lease is reissued.
            // beginSegment owns `done`: releasing the queue when the old segment ends would let
            // the reattached call's next state run before its call_started/recovering records
            // (and would release it twice).
            recovering.endAsRecoveredSegment(owner: self, endedAt: ProcessInfo.processInfo.systemUptime,
                                             timestamp: segmentEndTimestamp, done: {},
                                             continuation: beginSegment)
        }
        return call
    }
    /// The sanitized `raw_call_options`: the whole options object with credentials
    /// taken out, built as Kotlin-owned `JsonElement` values (nested Foundation
    /// maps never cross into Kotlin - see `signalingMessage`). A serialization or
    /// decode failure yields an empty struct: nothing is invented, nothing stalls.
    private static func rawCallOptions(_ options: [String: Any]) -> [String: Kotlinx_serialization_jsonJsonElement] {
        NativeV2RawCallOptions.kotlinOptions(NativeV2RawCallOptions.sanitized(options))
    }
    static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
    func suspend() { enqueue { done in self.runtime.suspendTelemetry { _ in done() } } }
    /// Disconnect flush: the teardown hangups just queued the terminal `call_ended`
    /// records. Park the sender only after they had a bounded transmit window, under a
    /// UIKit background task so iOS does not suspend the process before the last frame
    /// actually leaves the device (the decline gap: a parked sender keeps the frame in
    /// the queue until a reconnect that never comes).
    func suspendAfterTerminalFlush() {
        let hold = V2TerminalFlushBackgroundHold()
        enqueue { done in
            self.pendingDisconnectSuspend = true
            done()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + V2DisconnectParkPolicy.undeliveredMaxWait
        DispatchQueue.main.asyncAfter(deadline: .now() + NativeV2Owner.disconnectFlushGrace) { [weak self] in
            guard let self else { hold.release(); return }
            self.parkWhenDelivered(hold: hold, deadline: deadline, sawUndelivered: false)
        }
    }
    /// Parks the sender only once nothing is left undelivered. A terminal `call_ended`
    /// queued while offline (the reconnect give-up) stays pending: the unparked sender
    /// keeps its own retry policy and delivers it once the network returns (Android does
    /// not park on the give-up at all). Past the bound it parks with the records still
    /// pending; the next connect resumes the sender and flushes them. Never dropped.
    private func parkWhenDelivered(hold: V2TerminalFlushBackgroundHold, deadline: TimeInterval, sawUndelivered: Bool) {
        enqueue { done in
            guard self.pendingDisconnectSuspend else { hold.release(); done(); return }
            self.runtime.snapshot { snapshot, _ in
                let decision = V2DisconnectParkPolicy.decide(
                    pendingCount: Int(snapshot?.pendingCount ?? 0),
                    sendsToServer: snapshot.map { $0.sendsToServer && !$0.disabledByServer } ?? false,
                    sawUndelivered: sawUndelivered, now: ProcessInfo.processInfo.systemUptime, deadline: deadline)
                #if DEBUG
                self.parkDecisionObserverForTesting?(decision)
                #endif
                guard case .park = decision else {
                    // The UIKit hold only covers the first bounded window.
                    hold.release()
                    done()
                    let delay = decision == .linger ? NativeV2Owner.disconnectFlushGrace : V2DisconnectParkPolicy.pollInterval
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.parkWhenDelivered(hold: hold, deadline: deadline, sawUndelivered: decision == .wait)
                    }
                    return
                }
                self.runtime.suspendTelemetry { _ in
                    hold.release()
                    done()
                }
            }
        }
    }
    deinit {
        pathMonitor.cancel()
        appObservers.forEach { NotificationCenter.default.removeObserver($0) }
        runtime.shutdown { _ in }
    }
}

/// A server-initiated `telnyx_rtc.bye` initiator fact (JS parity: `remote:telnyx_rtc.bye`).
internal enum NativeV2RemoteBye {
    static let initiator = "remote:telnyx_rtc.bye"
}

/// The JS `hangup.initiator` vocabulary for the native end paths (BaseCall.ts /
/// BrowserSession.ts): the app's own hangup, the client disconnect retiring live
/// calls, and the SDK ending a call it cannot give media.
internal enum NativeV2HangupInitiator {
    static let appHangup = "app:call.hangup"
    static let clientDisconnect = "app:client.disconnect"
    static let mediaError = "sdk:media-error"

    /// The recorded initiator for one terminal: a recovery give-up wins, then an
    /// explicit initiator from the end path, then the remote BYE, then the app's own
    /// hangup. A non-local end without a known origin carries none (JS: an absent
    /// initiator), never a guessed one.
    static func resolve(exhausted: Bool, explicit: String?, remoteBye: Bool, local: Bool) -> String? {
        if exhausted { return NativeV2RecoveryGiveUp.initiator }
        if let explicit = explicit, !explicit.isEmpty { return explicit }
        if remoteBye { return NativeV2RemoteBye.initiator }
        return local ? appHangup : nil
    }
}

/// JS `call.ts` final stats: `_buildEnded`'s `finalUsed` and the snapshot a stats
/// report reduces to. A final read is used only when it carries stats and at least
/// the RTP packets of the newest tick (a tick after it can be newer); otherwise the
/// totals come from the last tick.
internal enum NativeV2FinalStats {
    /// JS `packets`: RTP packets received plus sent so far (which snapshot is newer).
    static func packets(_ numbers: [String: Double]) -> Double {
        (numbers["in.packetsReceived"] ?? 0) + (numbers["out.packetsSent"] ?? 0)
    }
    static func isUsable(final: [String: Double]?, lastTickPackets: Double?) -> Bool {
        guard let final = final else { return false }
        return packets(final) >= (lastTickPackets ?? 0)
    }
    /// The report's rows keyed by stats id, each with its `type` (the shape every
    /// NativeV2MediaSnapshot reader takes).
    static func rows(_ report: RTCStatisticsReport) -> [String: [String: Any]] {
        report.statistics.mapValues { $0.values.mapValues { $0 as Any }.merging(["type": $0.type], uniquingKeysWith: { _, new in new }) }
    }
}

/// JS `readPeerStates`: the owning peer's signaling, ICE gathering, ICE connection
/// and connection states as W3C strings, read from the live peer. A missing peer
/// yields nil, never an invented state.
internal enum NativeV2PeerStates {
    static func read(_ peer: RTCPeerConnection?) -> [String: String]? {
        guard let peer = peer else { return nil }
        return [
            "signaling_state": signaling(peer.signalingState),
            "ice_gathering_state": gathering(peer.iceGatheringState),
            "ice_connection_state": iceConnection(peer.iceConnectionState),
            "connection_state": connection(peer.connectionState),
        ].compactMapValues { $0 }
    }
    static func signaling(_ state: RTCSignalingState) -> String? {
        switch state {
        case .stable: return "stable"
        case .haveLocalOffer: return "have-local-offer"
        case .haveLocalPrAnswer: return "have-local-pranswer"
        case .haveRemoteOffer: return "have-remote-offer"
        case .haveRemotePrAnswer: return "have-remote-pranswer"
        case .closed: return "closed"
        @unknown default: return nil
        }
    }
    static func gathering(_ state: RTCIceGatheringState) -> String? {
        switch state {
        case .new: return "new"
        case .gathering: return "gathering"
        case .complete: return "complete"
        @unknown default: return nil
        }
    }
    static func iceConnection(_ state: RTCIceConnectionState) -> String? {
        switch state {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        case .count: return nil
        @unknown default: return nil
        }
    }
    static func connection(_ state: RTCPeerConnectionState) -> String? {
        switch state {
        case .new: return "new"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnected: return "disconnected"
        case .failed: return "failed"
        case .closed: return "closed"
        @unknown default: return nil
        }
    }
}

/// Recovery give-up facts shared by the native call-ended classification (JS parity).
internal enum NativeV2RecoveryGiveUp {
    static let cause = "RECOVERY_ON_TIMER_EXPIRE"
    static let causeCode = 102
    static let initiator = "sdk:reconnection-timeout"
    static let attachRecoveryCause = "NORMAL_CLEARING"
    static let attachRecoveryCauseCode = 16
    static let attachRecoveryInitiator = "sdk:attach-recovery"
}

/// Builds the terminal call_ended event. Since TelnyxSharedModule 0.2.11
/// `AppleV2Values.callEnded(payload:totals:)` merges the host `extra`
/// (hangup_initiator, peer, counters, ...) with the reducer's `extra.totals` on the
/// Kotlin side. Swift never reads the returned `extra` back: Kotlin/Native bridges a
/// nested `JsonObject` value as a Foundation map, which traps when force-cast to
/// `JsonElement` (the 0.2.10 RemoteBye crash).
internal enum NativeV2CallEnded {
    static func event(_ payload: CallEndedPayload, totals: TelnyxSharedModule.V2StatsFields?) -> EventPayload {
        AppleV2Values.shared.callEnded(payload: payload, totals: totals)
    }
}

/// Classify only facts available at the native termination boundary, following the
/// JS `mapEndReason` rules exactly (remote BYE causes, the app's local side, and
/// SDK-initiated failures). A missing server cause is not evidence that a remote
/// party deliberately hung up.
@available(iOS 13.0, *)
internal enum NativeV2Termination {
    /// - Parameters:
    ///   - reason: the server's cause facts (BYE/REMOTE_ERROR); `nil` when none.
    ///   - local: the SDK's own hangup path ran (the app asked for the end).
    ///   - sdkInitiated: an SDK-initiated failure ended the call (reconnect
    ///     timeout, SDP/peer failure). Reserved for such end paths; only they
    ///     may classify as `failed` - a server cause never does.
    static func classify(reason: CallTerminationReason?, local: Bool, outbound: Bool, answered: Bool,
                         sdkInitiated: Bool = false) -> CallEndReason {
        if local { return answered ? .localHangup : (outbound ? .cancelled : .rejected) }
        // JS: the SDK dropped a call it lost (`hangup({}, false)` without an
        // initiator). The only iOS end path without a reason is a cause-free
        // server BYE, which is still the remote side ending the call.
        guard let reason = reason, !sdkInitiated else { return sdkInitiated ? .failed : .remoteHangup }
        // JS remote initiator: `remote:`. An answered call always ended by the
        // remote side hanging up; the busy/no-answer causes only apply before
        // the answer.
        if answered { return .remoteHangup }
        let cause = reason.cause?.uppercased()
        let sip = reason.sipCode
        if cause == "USER_BUSY" || cause == "CALL_REJECTED_BUSY" || sip == 486 || sip == 600 { return .busy }
        if cause == "NO_ANSWER" || cause == "NO_USER_RESPONSE" || cause == "ORIGINATOR_CANCEL_TIMEOUT"
            || sip == 480 || sip == 408 { return .noAnswer }
        return .remoteHangup
    }
}

/// The coded 42001 microphone-permission denial facts (JS
/// `MEDIA_MICROPHONE_PERMISSION_DENIED`), used by the V2 `media_permission` and `error`
/// records and by the `failed` termination of a call that cannot obtain the microphone.
internal enum NativeV2MediaPermissionDenied {
    static let causeCode = 42001
    static let errorInfo = ErrorInfo(name: "MEDIA_MICROPHONE_PERMISSION_DENIED",
                                     message: "Microphone access denied",
                                     code: "42001",
                                     server_code: nil, server_message: nil, stack: nil)
    static var terminationReason: CallTerminationReason {
        CallTerminationReason(cause: "MEDIA_MICROPHONE_PERMISSION_DENIED", causeCode: causeCode)
    }
}

/// The coded `TxError` mapping for the V2 `error` events: the SDK type's name,
/// its code family (JS families: 440xx call control, 450xx socket, 460xx login),
/// the message, and the server code when the error carries one. These are SDK
/// code-family bases - the JS runtime uses numbered family codes the iOS error
/// enum does not carry, so the family base is the honest code here.
internal extension TxError {
    var telemetryName: String { "TxError" }
    var telemetryCode: String {
        switch self {
        case .socketConnectionFailed: return "45000"
        case .clientConfigurationFailed: return "46000"
        case .callFailed: return "44000"
        case .serverError(let reason):
            switch reason {
            case .gatewayNotRegistered: return "46000"
            case .signalingServerError: return "45000"
            }
        }
    }
    /// The message exactly as the app sees it, with credentials never present and
    /// JWT/Bearer text scrubbed like the JS `toErrorInfo`.
    var telemetryMessage: String {
        let message = errorDescription ?? "Telnyx WebRTC error"
        return NativeV2RawCallOptions.scrubText(message) ?? message
    }
    /// The server's own code when this error wraps one (`signalingServerError`).
    var telemetryServerCode: String? {
        if case .serverError(let reason) = self, case .signalingServerError(_, let code) = reason {
            return code
        }
        return nil
    }
    var telemetryErrorInfo: ErrorInfo {
        ErrorInfo(name: telemetryName, message: telemetryMessage, code: telemetryCode,
                  server_code: telemetryServerCode, server_message: nil, stack: nil)
    }
}

@available(iOS 13.0, *)
private final class NativeV2Call {
    let owner: NativeV2Owner
    private let outbound: Bool
    var lease: V2CallLease?
    var legId: String?
    var sessionId: String?
    var previous: TelnyxSharedModule.CallState?
    private var timing: [CallTimingMilestone: KotlinDouble] = [:]
    private var timingComplete = false
    // Contract: ice_generation is 1 for the first gathering, +1 per ICE restart.
    private var iceGeneration = 1.0
    private let startTime = ProcessInfo.processInfo.systemUptime
    var answeredAt: Double?
    private var lastSampleAt = ProcessInfo.processInfo.systemUptime
    private var samples = 0.0
    private var timer: DispatchSourceTimer?
    private let sampleQueue = DispatchQueue(label: "com.telnyx.v2.stats")
    private var sampling = false
    private var previousMedia: [String: Any] = [:]
    private let peerStateTracker = NativeV2PeerStateTracker()
    /// JS pair tracking: the running count of selected-pair changes (JS totals the
    /// transport's `selectedCandidatePairChanges` over every pair the call used; the
    /// native value is trusted when it grows) and the last sent pair, whose candidates
    /// ride as `previous_local_candidate`/`previous_remote_candidate` on a move.
    private var pairChangeCount = 0.0
    private var previousPairLocal: [String: Any]?
    private var previousPairRemote: [String: Any]?
    /// JS keeps one call object across a net-loss reattach, so its `_lastPair` and
    /// `pair_changes` survive the re-attach: the new segment inherits the recovered
    /// segment's pair memory and reports the re-selected pair as a move from it.
    /// Both segments mutate pair memory on their own stats queue only.
    func inheritPairMemory(from recovered: NativeV2Call) {
        let count = recovered.sampleQueue.sync { recovered.pairChangeCount }
        let pair = recovered.sampleQueue.sync { (recovered.previousPairLocal, recovered.previousPairRemote) }
        sampleQueue.async {
            self.pairChangeCount = count
            self.previousPairLocal = pair.0
            self.previousPairRemote = pair.1
        }
    }
    /// JS `gatheringStartedPerf`: when the owning peer's gathering began, for the
    /// `ice_candidate.since_gathering_started_ms` timing. Reset when the peer is
    /// replaced so a reconnected peer reports its own gathering start.
    private var gatheringStartedAt: Double?
    /// JS telemetry's own timing marks (Android `EXTRA_TIMINGS`): `ice_checking_ms`,
    /// `peer_connecting_ms` and `first_packet_sent_ms` ride on `call_timings.extra`,
    /// measured from the call start like the schema timings.
    private var timingExtras: [String: Double] = [:]
    private var finished = false
    // FIX4 B4: a recovering call (DROPPED / RECONNECTING) is not terminal. The segment
    // ends network_lost (RECOVERY_ON_TIMER_EXPIRE/102, sdk:reconnection-timeout) only
    // when recovery gives up, and a recovery reattach ends it sdk:attach-recovery.
    private var recoveryExhausted = false
    var lastNonTerminal: TelnyxSharedModule.CallState?
    // JS parity: the call_state hangup and destroy are emitted once, before call_ended;
    // a later DONE state must not produce a second hangup.
    var terminalStatesEmitted = false
    /// JS `_inputSent` / `_outputSent`: this call's initial devices were announced (owner queue).
    var inputInitialSent = false
    var outputInitialSent = false
    private weak var latestPeer: RTCPeerConnection?
    private let playoutTracker = NativeV2PlayoutTracker()
    // JS call_ended counters. Peer count and stats failures are owned by the sample
    // queue; candidate counts and the state clock by the owner queue.
    private var peerConnections = 0.0
    private var statsFailures = 0.0
    /// JS `packets(lastTick)`: the newest tick's RTP packets, which a final read must
    /// reach to be used (sample queue).
    private var lastTickPackets: Double?
    /// The peer read before the SDK closed it for a recovery reattach (JS `noteHangup`):
    /// its states and whether its final stats were used (sample queue).
    private var closingPeerStates: [String: String]?
    private var closingFinalUsed = false
    /// Set when the SDK announced the peer's close (no stats read afterwards). A flag,
    /// not a peer state read: those are blocking calls onto the signaling thread.
    private var peerClosed = false
    private var localCandidates = 0.0
    private var remoteCandidates = 0.0
    private var lastStateAt: Double?
    init(owner: NativeV2Owner, outbound: Bool) { self.owner = owner; self.outbound = outbound }

    /// JS `onState` extra: elapsed time since the call started and since the previous
    /// call_state, plus the owning peer's states when a peer exists. Runs on the owner
    /// queue; `at` is the callback's own monotonic time.
    func stateExtra(at: Double, peer: [String: String]?) -> [String: Kotlinx_serialization_jsonJsonElement] {
        var extra: [String: Any] = ["since_call_started_ms": max(0, at - startTime) * 1000]
        if let last = lastStateAt { extra["since_previous_state_ms"] = max(0, at - last) * 1000 }
        lastStateAt = at
        if let peer = peer, !peer.isEmpty { extra["peer"] = peer }
        return NativeV2RawCallOptions.kotlinOptions(extra)
    }

    func nativeFact(_ fact: String, fields: [String: Any]) {
        // Direct delegation: NativeV2Owner.nativeFact owns the enqueue and its done; an
        // outer enqueue here would drop that done and permanently stall the drain.
        // The observation timestamp is captured synchronously at the fact occurrence.
        let timestamp = NativeV2Owner.timestamp()
        owner.nativeFact(fact, fields: fields, call: self, timestamp: timestamp)
    }

    func candidate(_ candidate: RTCIceCandidate, remote: Bool = false) {
        guard let parsed = NativeV2MediaSnapshot.candidate(candidate.sdp) else { return }
        let timestamp = NativeV2Owner.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        let relayProtocol = NativeV2RtpFacts.relayProtocol(candidate)
        var extraFields = NativeV2RtpFacts.candidateExtra(candidate)
        let serverUrl = candidate.serverUrl.map(NativeV2RtpFacts.stripUrlCredentials).flatMap { $0.isEmpty ? nil : $0 }
        owner.enqueue { done in
            if remote { self.remoteCandidates += 1 } else { self.localCandidates += 1 }
            if let peer = self.latestPeer, let gatheringState = NativeV2PeerStates.gathering(peer.iceGatheringState) {
                extraFields["ice_gathering_state"] = gatheringState
            }
            let sinceGathering = self.gatheringStartedAt.map { max(0, observedAt - $0) * 1000 }
            let extra = NativeV2RawCallOptions.kotlinOptions(extraFields)
            self.owner.observe(EventPayload.IceCandidate(value: IceCandidatePayload(candidate_type: Self.candidateType(parsed.candidateType),
                protocol: parsed.transportProtocol == "udp" ? .udp : .tcp, relay_protocol: relayProtocol, network_type: nil,
                foundation: parsed.foundation, priority: KotlinDouble(double: parsed.priority),
                tcp_type: Self.tcpType(parsed.tcpType), address: parsed.address,
                port: KotlinDouble(double: parsed.port), url: remote ? nil : serverUrl, side: remote ? .remote : .local,
                ice_generation: self.iceGeneration, component: parsed.component == "rtp" ? .rtp : .rtcp,
                since_gathering_started_ms: sinceGathering.map { KotlinDouble(double: $0) },
                signaled: nil, extra: extra.isEmpty ? nil : extra)), call: self, timestamp: timestamp, done: done)
        }
    }

    private static func candidateType(_ value: String) -> IceCandidateCandidateType {
        switch value {
        case "srflx": return .srflx
        case "prflx": return .prflx
        case "relay": return .relay
        default: return .host
        }
    }

    private static func tcpType(_ value: String?) -> IceCandidateTcpType? {
        switch value {
        case "active": return .active
        case "passive": return .passive
        case "so": return .so
        default: return nil
        }
    }
    /// JS `_checkPeerState`: the peer connection's states ride on `call_peer_state_changed`
    /// together — the ICE state change also carries the current aggregated connection
    /// state, and the previous values of the states that changed since the last event.
    /// Runs on the peer callback queue; the tracker is lock-protected (peer callbacks and
    /// the stats sampler land on different queues).
    func iceState(_ state: RTCIceConnectionState, peerConnectionState: RTCPeerConnectionState) {
        let ice = NativeV2PeerStates.iceConnection(state)
        if ice == "checking" { markTimingExtra("ice_checking_ms") }
        peerStateEvent(ice: ice, peerConnection: NativeV2PeerStates.connection(peerConnectionState))
    }

    /// JS `connectionstatechange`: the aggregated connection state change carries the
    /// current ICE state beside it.
    func peerConnectionState(_ state: RTCPeerConnectionState, iceState: RTCIceConnectionState) {
        let connection = NativeV2PeerStates.connection(state)
        if connection == "connecting" { markTimingExtra("peer_connecting_ms") }
        peerStateEvent(ice: NativeV2PeerStates.iceConnection(iceState), peerConnection: connection)
    }

    /// The telemetry's own call_timings extras are marked the first time they happen;
    /// the elapsed is measured from the call start like the schema timings.
    private func markTimingExtra(_ field: String) {
        let markedAt = ProcessInfo.processInfo.systemUptime
        owner.enqueue { done in
            let elapsed = max(0, markedAt - self.startTime) * 1000
            self.timingExtras = NativeV2RtpFacts.advancedTimingExtras(self.timingExtras, adding: field, elapsed: elapsed)
            done()
        }
    }

    private func peerStateEvent(ice: String?, peerConnection: String?) {
        guard ice != nil || peerConnection != nil else { return }
        let timestamp = NativeV2Owner.timestamp()
        observePeerArea(ice: ice, peerConnection: peerConnection, dtls: nil, srtpCipher: nil, dtlsVersion: nil,
                        extra: NativeV2RtpFacts.peerCallbackExtra(latestPeer), timestamp: timestamp)
    }

    /// One `call_peer_state_changed` emission from the peer-area states: the tracker is
    /// applied first (gating and `previous_*`), then the event carries every known
    /// state beside the extra. `nil` values keep the tracker's last known value.
    private func observePeerArea(ice: String?, peerConnection: String?, dtls: String?,
                                 srtpCipher: String?, dtlsVersion: String?,
                                 extra: [String: Any]?, timestamp: String) {
        let applied = peerStateTracker.apply(ice: ice, dtls: dtls, peerConnection: peerConnection,
                                             srtpCipher: srtpCipher, dtlsVersion: dtlsVersion)
        guard applied.changed else { return }
        let current = peerStateTracker.current
        var changed: [MediaChange] = []
        if applied.previousIce != nil { changed.append(.iceState) }
        if applied.previousDtls != nil { changed.append(.dtlsState) }
        var areaExtra = extra ?? [:]
        if applied.previousPeerConnection != nil {
            var changedKinds = areaExtra["changed"] as? [String] ?? []
            changedKinds.append("peer_state")
            areaExtra["changed"] = changedKinds
        }
        let payload = CallMediaChangedPayload(changed: changed, codec_in: nil, codec_out: nil,
            target_bitrate_bps: nil, local_candidate: nil, remote_candidate: nil,
            previous_local_candidate: nil, previous_remote_candidate: nil, pair_changes: nil,
            ice_state: Self.iceState(current["ice_state"]), dtls_state: Self.dtlsState(current["dtls_state"]),
            srtp_cipher: current["srtp_cipher"], dtls_version: current["dtls_version"], sending: nil,
            input_device: nil, output_device_label: nil, input_device_count: nil, output_device_count: nil,
            echo_return_loss_db: nil, echo_return_loss_enhancement_db: nil,
            extra: areaExtra.isEmpty ? nil : NativeV2RawCallOptions.kotlinOptions(areaExtra),
            peer_connection_state: current["peer_connection_state"],
            previous_peer_connection_state: applied.previousPeerConnection,
            previous_ice_state: Self.iceState(applied.previousIce),
            previous_dtls_state: Self.dtlsState(applied.previousDtls),
            muted: nil, system_muted: nil, direction: nil, input_settings: nil)
        owner.enqueue { done in self.owner.observe(EventPayload.CallMediaChanged(value: payload), call: self,
            timestamp: timestamp, done: done) }
    }

    /// The KMP ice-state enum for a W3C state string; nil when unknown.
    private static func iceState(_ value: String?) -> CallMediaChangedPayloadIceState? {
        switch value {
        case "new": return .theNew
        case "checking": return .checking
        case "connected": return .connected
        case "completed": return .completed
        case "disconnected": return .disconnected
        case "failed": return .failed
        case "closed": return .closed
        default: return nil
        }
    }

    /// The KMP dtls-state enum for a W3C state string; nil when unknown.
    private static func dtlsState(_ value: String?) -> CallMediaChangedPayloadDtlsState? {
        switch value {
        case "new": return .theNew
        case "connecting": return .connecting
        case "connected": return .connected
        case "closed": return .closed
        case "failed": return .failed
        default: return nil
        }
    }

    /// JS `_checkPeerState` per-call tracker of the last recorded peer-connection
    /// states (the ones `previous_*` refer to). The peer callbacks and the stats
    /// sampler land on different queues, so access is lock-protected.
    private final class NativeV2PeerStateTracker {
        struct Applied {
            var changed = false
            var previousIce: String?
            var previousDtls: String?
            var previousPeerConnection: String?
        }

        private let lock = NSLock()
        private var ice: String?
        private var dtls: String?
        private var peerConnection: String?
        private var srtpCipher: String?
        private var dtlsVersion: String?

        var current: [String: String] {
            lock.lock(); defer { lock.unlock() }
            var values: [String: String] = [:]
            if let ice = ice { values["ice_state"] = ice }
            if let dtls = dtls { values["dtls_state"] = dtls }
            if let peerConnection = peerConnection { values["peer_connection_state"] = peerConnection }
            if let srtpCipher = srtpCipher { values["srtp_cipher"] = srtpCipher }
            if let dtlsVersion = dtlsVersion { values["dtls_version"] = dtlsVersion }
            return values
        }

        /// Records the given values (`nil` keeps the last one) and returns the previous
        /// values of the states that changed (JS `previous_*` semantics); `changed` is
        /// true when any of the five peer-area values differs from the last record.
        func apply(ice: String?, dtls: String?, peerConnection: String?,
                   srtpCipher: String?, dtlsVersion: String?) -> Applied {
            lock.lock(); defer { lock.unlock() }
            var applied = Applied()
            if let ice = ice, ice != self.ice { applied.previousIce = self.ice; applied.changed = true }
            self.ice = ice ?? self.ice
            if let dtls = dtls, dtls != self.dtls { applied.previousDtls = self.dtls; applied.changed = true }
            self.dtls = dtls ?? self.dtls
            if let peerConnection = peerConnection, peerConnection != self.peerConnection {
                applied.previousPeerConnection = self.peerConnection
                applied.changed = true
            }
            self.peerConnection = peerConnection ?? self.peerConnection
            if let srtpCipher = srtpCipher, srtpCipher != self.srtpCipher { applied.changed = true }
            self.srtpCipher = srtpCipher ?? self.srtpCipher
            if let dtlsVersion = dtlsVersion, dtlsVersion != self.dtlsVersion { applied.changed = true }
            self.dtlsVersion = dtlsVersion ?? self.dtlsVersion
            return applied
        }
    }
    func milestone(_ milestone: CallTimingMilestone, elapsed: Double) {
        guard elapsed.isFinite, elapsed >= 0 else { return }
        let timestamp = NativeV2Owner.timestamp()
        owner.enqueue { done in
            self.timing[milestone] = KotlinDouble(double: elapsed)
            if milestone == .answerInitiated, !self.outbound,
               self.previous == .ringing, !self.terminalStatesEmitted {
                // JS parity: answering an inbound call moves ringing → answering → active.
                let answeringAt = ProcessInfo.processInfo.systemUptime
                self.owner.observe(EventPayload.CallState(value: CallStatePayload(state: .answering,
                    previous_state: .ringing, extra: self.stateExtra(at: answeringAt, peer: nil))),
                    call: self, timestamp: timestamp, done: {})
                self.previous = .answering
                self.lastNonTerminal = .answering
            }
            if !self.timingComplete, self.timing[.callActive] != nil, self.timing[.dtlsConnected] != nil {
                self.timingComplete = true
                self.emitTimings(complete: true, timestamp: timestamp, done: done)
            } else { done() }
        }
    }
    private func emitTimings(complete: Bool, timestamp: String, done: @escaping () -> Void) {
        let t = timing
        let extras = timingExtras
        owner.observe(EventPayload.CallTimings(value: CallTimingsPayload(complete: complete,
            answer_called_ms: t[.answerInitiated], peer_created_ms: t[.peerCreated],
            media_devices_acquired_ms: t[.mediaDevicesAcquired], peer_setup_complete_ms: t[.peerSetupComplete],
            sdp_negotiation_started_ms: t[.sdpNegotiationStarted], sdp_local_created_ms: t[.localSdpCreated],
            local_description_applied_ms: t[.localSdpSet], ice_gathering_started_ms: t[.iceGatheringStarted],
            sdp_sent_ms: t[.inviteSent] ?? t[.answerSent], first_ice_candidate_ms: t[.firstIceCandidate],
            first_srflx_or_relay_candidate_ms: t[.firstSrflxRelayCandidate], all_ice_candidates_gathered_ms: t[.iceGatheringComplete],
            remote_ringing_ms: t[.remoteRinging], early_media_ms: t[.earlyMedia], remote_answered_ms: t[.callAnsweredByRemote],
            first_remote_track_ms: t[.firstRemoteTrack], remote_description_applied_ms: t[.remoteSdpSet], call_active_ms: t[.callActive],
            ice_connected_ms: t[.iceConnected], dtls_connected_ms: t[.dtlsConnected], first_packet_received_ms: nil,
            extra: extras.isEmpty ? nil : NativeV2RawCallOptions.kotlinOptions(extras))), call: self, timestamp: timestamp, done: done)
    }
    func state(_ state: CallState, peer: [String: String]? = nil) {
        let timestamp = NativeV2Owner.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        owner.enqueue { done in
            let mapped: TelnyxSharedModule.CallState
            switch state {
            case .NEW: mapped = .theNew
            case .CONNECTING: mapped = .requesting
            case .RINGING: mapped = .ringing
            case .ACTIVE: mapped = .active; if self.answeredAt == nil { self.answeredAt = observedAt }
            case .HELD: mapped = .held
            case .RECONNECTING, .DROPPED: mapped = .recovering
            case .DONE: mapped = .hangup
            }
            if self.terminalStatesEmitted, mapped == .hangup {
                // The terminal call_states were emitted before call_ended; the DONE
                // disposition that follows it must not repeat them.
                done(); return
            }
            if mapped == .theNew, self.previous != nil {
                // begin() already opened an inbound call's state path at new; the
                // construction-time NEW that follows cannot move a ringing/answering
                // call back.
                done(); return
            }
            let previous = self.previous
            if mapped == .hangup, previous == .recovering {
                // Reconnection gave up on a recovering call (DONE): the segment ends
                // network_lost instead of a generic local hangup.
                self.recoveryExhausted = true
            }
            // JS telemetry `onState`: last_state never records hangup/destroy/purge or
            // recovering, so a call lost or reattached mid-recovery reports the state it
            // was in before recovery (JS 07b6e4b3 seq 788, d6c00243 seq 1763: active).
            if mapped != .hangup, mapped != .recovering {
                self.lastNonTerminal = mapped
            }
            self.previous = mapped
            self.owner.observe(EventPayload.CallState(value: CallStatePayload(state: mapped,
                previous_state: previous, extra: self.stateExtra(at: observedAt, peer: peer))),
                call: self, timestamp: timestamp, done: done)
        }
    }
    /// JS parity: the invite reply moves Requesting → Trying exactly once. A reply that
    /// arrives after another transition must not move the call back.
    func inviteReply(peer: [String: String]? = nil) {
        let timestamp = NativeV2Owner.timestamp()
        let observedAt = ProcessInfo.processInfo.systemUptime
        owner.enqueue { done in
            guard !self.terminalStatesEmitted,
                  self.previous == .theNew || self.previous == .requesting || self.previous == nil else {
                done(); return
            }
            let previous = self.previous
            self.previous = .trying
            self.lastNonTerminal = .trying
            self.owner.observe(EventPayload.CallState(value: CallStatePayload(state: .trying,
                previous_state: previous, extra: self.stateExtra(at: observedAt, peer: peer))),
                call: self, timestamp: timestamp, done: done)
        }
    }
    /// JS `icegatheringstatechange`: when the owning peer begins gathering, the
    /// `ice_candidate.since_gathering_started_ms` anchor starts. Runs on the peer
    /// callback queue; the value is owned by the owner queue.
    func gathering(_ state: RTCIceGatheringState) {
        guard state == .gathering else { return }
        let observedAt = ProcessInfo.processInfo.systemUptime
        owner.enqueue { done in
            if self.gatheringStartedAt == nil { self.gatheringStartedAt = observedAt }
            done()
        }
    }

    func start(_ peer: RTCPeerConnection?) {
        sampleQueue.async {
            guard !self.finished, self.owner.isCollecting, let peer = peer else { return }
            // JS `_peerConnections`: one per distinct peer this call ran on.
            if self.latestPeer !== peer { self.peerConnections += 1 }
            if let old = self.latestPeer, old !== peer {
                self.previousMedia = [:]
                // A reconnected peer starts a fresh playout observation; the emission cap
                // and its already-sent notice survive peer replacement.
                self.playoutTracker.resetObservation()
                self.owner.enqueue { done in
                    guard let lease = self.lease else { done(); return }
                    self.iceGeneration += 1
                    self.gatheringStartedAt = nil
                    self.owner.runtime.peerReplaced(lease: lease) { _ in done() }
                }
            }
            self.latestPeer = peer
            guard self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.sampleQueue)
            timer.schedule(deadline: .now(), repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self = self else { return }
                guard self.owner.isCollecting else { self.timer?.cancel(); self.timer = nil; return }
                // JS `_tick`: a closed connection is never sampled (its stats no longer carry
                // the RTP streams, so a read would reset the call's totals to zero).
                guard !self.sampling, !self.finished, !self.peerClosed, let peer = self.latestPeer else { return }
                self.sampling = true
                peer.statistics { report in
                    self.sampleQueue.async {
                        self.sampling = false
                        // A tick that lands after the final read is older than it.
                        if !self.finished && !self.closingFinalUsed { self.sample(report) }
                    }
                }
            }
            self.timer = timer
            timer.resume()
        }
    }
    private func sample(_ report: RTCStatisticsReport, final: Bool = false) {
        // JS `_statsFailures`: a stats read that produced nothing loses this interval
        // only. The native API has no error path; an empty report is its failure.
        if report.statistics.isEmpty {
            if !final { statsFailures += 1 }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let interval = max(1, (now - lastSampleAt) * 1000)
        lastSampleAt = now
        let rows = NativeV2FinalStats.rows(report)
        let numbers = noteTick(NativeV2MediaSnapshot.numbers(rows), final: final).mapValues { KotlinDouble(double: $0) }
        // JS extra.first_packet_sent_ms: the first stats sample with outbound packets.
        if (numbers["out.packetsSent"]?.doubleValue ?? 0) > 0 { markTimingExtra("first_packet_sent_ms") }
        let timestamp = NativeV2Owner.timestamp()
        // Bounded playout observation first: family/member presence and type only, deduped
        // per call and hard-capped for the call's lifetime.
        if !final {
            switch playoutTracker.ingest(NativeV2PlayoutDiagnostic.observe(rows)) {
            case .observation(let observation):
                nativeFact("playout_stats_observation", fields: observation)
            case .capNotice:
                nativeFact("playout_observation_capped", fields: [
                    "cap": Double(NativeV2PlayoutTracker.emissionCap),
                    "emitted": Double(playoutTracker.emitted),
                ])
            case .none: break
            }
        }
        var media = NativeV2MediaSnapshot.fields(rows)
        // Every full snapshot keeps the latest measured route facts: the statistics report
        // is authoritative when it carries a fact itself, otherwise the owner cache fills
        // it. Facts stay absent when unknown; nothing is synthesized. The structured
        // input_device object stays omitted on iOS: its required muted field is an
        // OS/browser-mute the SDK cannot measure, and the contract requires all fields
        // together. The measured input_device_count and selected-output label remain.
        let facts = owner.cachedRouteFacts()
        media = NativeV2MediaSnapshot.mediaWithRetainedFacts(media,
            inputDeviceCount: facts.inputDeviceCount, outputLabel: facts.outputLabel)
        // JS `_lastPair`/`previous_local_candidate`/`previous_remote_candidate`: when the
        // selected pair moved since the last snapshot, the prior pair's candidates ride
        // on the event, and `pair_changes` is the call's running count of moves.
        var pairMoved = false
        // The pair the call moved away from: captured before the tracking advances, so the
        // event names the prior pair rather than repeating the current one.
        var movedFrom: (local: [String: Any]?, remote: [String: Any]?) = (nil, nil)
        if let local = media["local_candidate"] as? [String: Any], let remote = media["remote_candidate"] as? [String: Any] {
            let reported = NativeV2MediaSnapshot.finiteNumber(media["pair_changes"])
            pairMoved = NativeV2PairTracking.pairMoved(previousLocal: previousPairLocal, previousRemote: previousPairRemote,
                                       local: local, remote: remote)
            pairChangeCount = NativeV2PairTracking.advancedPairChangeCount(count: pairChangeCount, moved: pairMoved,
                                                           hadPrevious: previousPairLocal != nil, reported: reported)
            if pairMoved { movedFrom = (previousPairLocal, previousPairRemote) }
            previousPairLocal = local
            previousPairRemote = remote
            media["pair_changes"] = max(reported ?? 0, pairChangeCount)
        }
        var changed: [String] = []
        let fieldChanges: [(String, String)] = [("codec_in", "codec"), ("codec_out", "codec"), ("target_bitrate_bps", "codec"),
                              ("pair_changes", "candidate_pair"), ("echo_return_loss_db", "echo"), ("echo_return_loss_enhancement_db", "echo"), ("local_candidate", "candidate_pair"),
                              ("remote_candidate", "candidate_pair"), ("sending", "sending"),
                              ("input_device_count", "input_device"),
                              ("output_device_label", "output_device"), ("output_device_count", "output_device")]
        for (key, change) in fieldChanges {
            if let value = media[key], !NSDictionary(dictionary: [key: value]).isEqual(to: previousMedia[key].map { [key: $0] } ?? [:]), !changed.contains(change) { changed.append(change) }
        }
        // The first snapshot waits for the measured `sending` state: a device-only initial
        // record has no protobuf event (the audio record requires sending) and would be
        // dropped. Later records carry only the fields of the groups that changed (plus
        // `sending` for audio-group changes); unchanged retained facts would otherwise be
        // split into records with an empty `changed` list, which have no protobuf event.
        let initial = previousMedia.isEmpty
        if !media.isEmpty && !changed.isEmpty && !(initial && media["sending"] == nil) {
            // One record per area (codec, candidate_pair, audio): the KMP splitter copies
            // a record's `extra` to every area it splits into, and the JS area extras
            // (RTP parameters, pair state, track states) belong to one area.
            let transceiver = NativeV2RtpFacts.audioTransceiver(latestPeer)
            let audioFacts = NativeV2RtpFacts.audio(transceiver)
            let areas: [(String, [String])] = [("codec", ["codec"]), ("candidate_pair", ["candidate_pair"]),
                                               ("audio", ["sending", "input_device", "output_device", "echo"])]
            previousMedia.merge(media, uniquingKeysWith: { _, new in new })
            for (area, changes) in areas {
                let areaChanges = changed.filter { changes.contains($0) }
                // The audio record's binary form requires the measured `sending` state.
                guard !areaChanges.isEmpty, area != "audio" || media["sending"] != nil else { continue }
                var payload: [String: Any] = [:]
                for (key, change) in fieldChanges where changes.contains(change) && (initial || areaChanges.contains(change)) {
                    payload[key] = media[key]
                }
                var extra: [String: Any] = [:]
                switch area {
                case "codec": extra = NativeV2RtpFacts.codecExtra(rows: rows, transceiver: transceiver)
                case "candidate_pair":
                    guard let fields = NativeV2PairTracking.pairAreaFields(media: media, movedFrom: movedFrom) else { continue }
                    payload = fields
                    extra = NativeV2RtpFacts.pairExtra(rows: rows)
                case "audio":
                    payload["sending"] = media["sending"]
                    payload.merge(audioFacts.fields, uniquingKeysWith: { current, _ in current })
                    extra = audioFacts.extra
                default: break
                }
                if !extra.isEmpty { payload["extra"] = extra }
                payload["changed"] = initial ? ["initial"] + areaChanges : areaChanges
                if let event = NativeV2RtpFacts.mediaEvent(payload) {
                    owner.enqueue { done in self.owner.observe(event, call: self, timestamp: timestamp, done: done) }
                }
            }
        }
        // call_peer_state_changed: the connection/ICE states from the live peer and the
        // DTLS facts from this stats snapshot (JS `_checkPeerState`, deduped per call).
        observePeerArea(ice: latestPeer.map { NativeV2PeerStates.iceConnection($0.iceConnectionState) } ?? nil,
                        peerConnection: latestPeer.map { NativeV2PeerStates.connection($0.connectionState) } ?? nil,
                        dtls: media["dtls_state"] as? String,
                        srtpCipher: media["srtp_cipher"] as? String,
                        dtlsVersion: media["dtls_version"] as? String,
                        extra: NativeV2RtpFacts.peerExtra(rows: rows, peer: latestPeer),
                        timestamp: timestamp)
        let pairId = rows.values.first { $0["type"] as? String == "transport" && $0["selectedCandidatePairId"] != nil }?["selectedCandidatePairId"] as? String
        let snapshot = V2StatsSnapshot(numbers: numbers, pairId: pairId,
            reportedPairChanges: numbers["tr.selectedCandidatePairChanges"])
        owner.enqueue { done in
            guard let lease = self.lease else { done(); return }
            self.owner.runtime.sampleStatsRecordedAt(lease: lease, snapshot: snapshot, intervalMs: interval, timestamp: timestamp) { recorded, error in
                if error == nil && recorded?.boolValue == true { self.samples += 1 }; done()
            }
        }
    }
    func finish(peer: RTCPeerConnection?, reason: CallTerminationReason?, local: Bool, sdkInitiated: Bool,
                remoteBye: Bool, initiator: String? = nil, hangupPeer: [String: String]? = nil,
                completion: @escaping () -> Void) {
        let endedAt = ProcessInfo.processInfo.systemUptime
        let timestamp = NativeV2Owner.timestamp()
        sampleQueue.async {
            guard !self.finished else { return }
            self.finished = true
            self.timer?.cancel(); self.timer = nil
            var completed = false
            let finish: (RTCStatisticsReport?) -> Void = { report in
                self.sampleQueue.async {
                    guard !completed else { return }; completed = true
                    // JS `final_stats`: whether a final stats read was used for the totals
                    // (or the one read before a recovery close was).
                    let finalUsed = self.useFinal(report) || self.closingFinalUsed
                    // Sample-queue counters are frozen here, before the owner hop.
                    let peerConnections = self.peerConnections
                    let statsFailures = self.statsFailures
                    self.owner.enqueue { done in
                        guard let lease = self.lease else { done(); return }
                        // JS parity: the call_state hangup and destroy precede call_ended.
                        let emitTerminalStates: (TelnyxSharedModule.V2StatsFields?) -> Void = { totals in
                            // The classification is captured before the terminal states
                            // change the recorded previous state.
                            let exhausted = self.recoveryExhausted || self.previous == .recovering
                            let endReason: CallEndReason = exhausted ? .networkLost
                                : NativeV2Termination.classify(reason: reason, local: local,
                                    outbound: self.outbound, answered: self.answeredAt != nil, sdkInitiated: sdkInitiated)
                            let cause = exhausted ? NativeV2RecoveryGiveUp.cause : reason?.cause
                            let causeCode = exhausted ? NativeV2RecoveryGiveUp.causeCode : reason?.causeCode
                            // JS `_frozenLastState ?? _lastState`: the last state that is not
                            // hangup/destroy/recovering, also when DONE already mapped hangup.
                            let lastState: TelnyxSharedModule.CallState = self.lastNonTerminal ?? .theNew
                            let extraFields = self.endedExtra(exhausted: exhausted, initiator: initiator, remoteBye: remoteBye,
                                local: local, reason: reason, hangupPeer: hangupPeer, peerConnections: peerConnections,
                                statsFailures: statsFailures, finalUsed: finalUsed)
                            let observeEnded: () -> Void = {
                                let zero = CallTotals(in_packets: 0, in_bytes: 0, in_lost: 0, in_discarded: 0,
                                    in_samples: nil, in_concealed_samples: nil, in_concealment_events: nil,
                                    out_packets: 0, out_bytes: 0, out_retransmitted_packets: nil, out_nacks: nil,
                                    remote_lost: nil, rtt_avg_ms: nil, rtt_max_ms: nil, rtcp_rtt_avg_ms: nil, pair_changes: 0)
                                let now = endedAt
                                let payload = CallEndedPayload(end_reason: endReason, cause: cause,
                                    cause_code: causeCode.map { KotlinDouble(double: Double($0)) },
                                    sip_code: reason?.sipCode.map { KotlinDouble(double: Double($0)) }, sip_reason: reason?.sipReason,
                                    last_state: lastState, answered: self.answeredAt != nil,
                                    duration_ms: (now - self.startTime) * 1000,
                                    talk_ms: self.answeredAt.map { KotlinDouble(double: (now - $0) * 1000) },
                                    metrics_samples: self.samples, totals: zero,
                                    extra: NativeV2RawCallOptions.kotlinOptions(extraFields))
                                let event = NativeV2CallEnded.event(payload, totals: totals)
                                if !self.timingComplete {
                                    self.emitTimings(complete: false, timestamp: timestamp) {
                                        self.owner.observe(event, call: self, timestamp: timestamp) {
                                            self.owner.removeLiveCall(self)
                                            done()
                                        }
                                    }
                                } else {
                                    self.owner.observe(event, call: self, timestamp: timestamp) {
                                        self.owner.removeLiveCall(self)
                                        done()
                                    }
                                }
                            }
                            guard self.previous != .hangup else {
                                if self.terminalStatesEmitted {
                                    observeEnded()
                                } else {
                                    // DONE already mapped the hangup call_state; the
                                    // destroy still precedes call_ended.
                                    self.owner.observe(EventPayload.CallState(value: CallStatePayload(state: .destroy,
                                        previous_state: .hangup, extra: self.stateExtra(at: endedAt, peer: hangupPeer))),
                                        call: self, timestamp: timestamp) {
                                        self.previous = .destroy
                                        self.terminalStatesEmitted = true
                                        observeEnded()
                                    }
                                }
                                return
                            }
                            self.owner.observe(EventPayload.CallState(value: CallStatePayload(state: .hangup,
                                previous_state: self.previous, extra: self.stateExtra(at: endedAt, peer: hangupPeer))),
                                call: self, timestamp: timestamp) {
                                self.previous = .hangup
                                self.terminalStatesEmitted = true
                                self.owner.observe(EventPayload.CallState(value: CallStatePayload(state: .destroy,
                                    previous_state: .hangup, extra: self.stateExtra(at: endedAt, peer: hangupPeer))),
                                    call: self, timestamp: timestamp) {
                                    self.previous = .destroy
                                    observeEnded()
                                }
                            }
                        }
                        self.owner.runtime.callTotals(lease: lease) { totals, _ in emitTerminalStates(totals) }
                    }
                    DispatchQueue.main.async(execute: completion)
                }
            }
            // JS `_startFinalStats`: a closed connection is not read.
            if let peer = peer, !self.peerClosed { peer.statistics { finish($0) } } else { finish(nil) }
            self.sampleQueue.asyncAfter(deadline: .now() + 0.5) { finish(nil) }
        }
    }
    /// Records a tick's RTP packets (JS `packets(lastTick)`); a final read does not move it.
    private func noteTick(_ numbers: [String: Double], final: Bool) -> [String: Double] {
        if !final { lastTickPackets = NativeV2FinalStats.packets(numbers) }
        return numbers
    }
    /// JS `finalUsed`: feeds a final stats report into the totals only when it carries
    /// stats and at least the newest tick's RTP packets. Runs on the sample queue.
    private func useFinal(_ report: RTCStatisticsReport?) -> Bool {
        guard let report = report, !report.statistics.isEmpty,
              NativeV2FinalStats.isUsable(final: NativeV2MediaSnapshot.numbers(NativeV2FinalStats.rows(report)),
                                          lastTickPackets: lastTickPackets)
        else { return false }
        sample(report, final: true)
        return true
    }
    /// The SDK closes this segment's peer for a recovery reattach (JS `noteHangup` then
    /// `_startFinalStats`): its states and final stats are read now, while it is open.
    /// libwebrtc's close waits for a pending stats request, so the read still sees the
    /// RTP streams. Ticks stop; the segment end later reports these values.
    func peerClosing(_ peer: RTCPeerConnection?) {
        guard let peer = peer else { return }
        let states = NativeV2PeerStates.read(peer)
        sampleQueue.async {
            guard !self.finished else { return }
            self.peerClosed = true
            self.closingPeerStates = states
            self.timer?.cancel(); self.timer = nil
        }
        peer.statistics { report in
            self.sampleQueue.async {
                guard !self.finished, !self.closingFinalUsed else { return }
                self.closingFinalUsed = self.useFinal(report)
            }
        }
    }
    /// The call_ended `extra` (JS `call_ended.extra`): hangup initiator, SIP call id, BYE
    /// peer, and the call's peer/ICE/stats counters.
    private func endedExtra(exhausted: Bool, initiator: String?, remoteBye: Bool, local: Bool,
                            reason: CallTerminationReason?, hangupPeer: [String: String]?,
                            peerConnections: Double, statsFailures: Double, finalUsed: Bool) -> [String: Any] {
        var extraFields: [String: Any] = [:]
        if let initiator = NativeV2HangupInitiator.resolve(exhausted: exhausted, explicit: initiator,
                                                           remoteBye: remoteBye, local: local) {
            extraFields["hangup_initiator"] = initiator
        }
        if let sipCallId = reason?.sipCallId, !sipCallId.isEmpty { extraFields["sip_call_id"] = sipCallId }
        if let hangupPeer = hangupPeer, !hangupPeer.isEmpty { extraFields["peer"] = hangupPeer }
        extraFields["peer_connections"] = peerConnections
        extraFields["ice_restarts"] = max(0, iceGeneration - 1)
        extraFields["local_candidates"] = localCandidates
        extraFields["remote_candidates"] = remoteCandidates
        extraFields["stats_failures"] = statsFailures
        extraFields["final_stats"] = finalUsed
        return extraFields
    }
    /// Ends a live segment when a recovery reattach replaces it (JS `sdk:attach-recovery`):
    /// the recovering segment ends network_lost with NORMAL_CLEARING before the same-id
    /// lease is reissued. Called from inside an owner queue operation: `done` completes
    /// that operation and `continuation` runs exactly once, after the segment end is
    /// observed, so the next `begin` for the same call ID cannot evict the lease early.
    /// `timestamp` is taken by `begin` before the reattached call_started's, so the old
    /// segment's end is stamped first, as in JS. last_state is the state before recovery
    /// (JS never records recovering as last_state).
    func endAsRecoveredSegment(owner: NativeV2Owner, endedAt: Double, timestamp: String,
                               done: @escaping () -> Void, continuation: @escaping () -> Void) {
        guard !finished else { done(); continuation(); return }
        // JS `_buildEnded` for the replaced connection: the same extra as any call_ended,
        // from the sample queue's counters and the peer as it was before its close. The
        // owner operation stays open (until `done`) across the hop, as across the
        // runtime callbacks, so the owner-queue counters are not touched concurrently.
        sampleQueue.async {
            self.finished = true
            self.timer?.cancel(); self.timer = nil
            var extra = self.endedExtra(exhausted: false, initiator: NativeV2RecoveryGiveUp.attachRecoveryInitiator,
                                        remoteBye: false, local: false, reason: nil,
                                        hangupPeer: self.closingPeerStates,
                                        peerConnections: self.peerConnections, statsFailures: self.statsFailures,
                                        finalUsed: self.closingFinalUsed)
            extra["final_stats_source"] = self.closingFinalUsed ? "before_peer_disposal" : "last_observed_snapshot"
            self.emitRecoveredSegmentEnd(owner: owner, endedAt: endedAt, timestamp: timestamp, extra: extra,
                                         done: done, continuation: continuation)
        }
    }
    private func emitRecoveredSegmentEnd(owner: NativeV2Owner, endedAt: Double, timestamp: String,
                                         extra segmentExtra: [String: Any],
                                         done: @escaping () -> Void, continuation: @escaping () -> Void) {
        let emitSegmentEnd: (TelnyxSharedModule.V2StatsFields?) -> Void = { totals in
            let now = endedAt
            let zero = CallTotals(in_packets: 0, in_bytes: 0, in_lost: 0, in_discarded: 0,
                in_samples: nil, in_concealed_samples: nil, in_concealment_events: nil,
                out_packets: 0, out_bytes: 0, out_retransmitted_packets: nil, out_nacks: nil,
                remote_lost: nil, rtt_avg_ms: nil, rtt_max_ms: nil, rtcp_rtt_avg_ms: nil, pair_changes: 0)
            let payload = CallEndedPayload(end_reason: .networkLost,
                cause: NativeV2RecoveryGiveUp.attachRecoveryCause,
                cause_code: KotlinDouble(double: Double(NativeV2RecoveryGiveUp.attachRecoveryCauseCode)),
                sip_code: nil, sip_reason: nil,
                last_state: self.lastNonTerminal ?? .theNew, answered: self.answeredAt != nil,
                duration_ms: (now - self.startTime) * 1000,
                talk_ms: self.answeredAt.map { KotlinDouble(double: (now - $0) * 1000) },
                metrics_samples: self.samples, totals: zero,
                extra: NativeV2RawCallOptions.kotlinOptions(segmentExtra))
            let event = NativeV2CallEnded.event(payload, totals: totals)
            let complete = { done(); continuation() }
            if !self.timingComplete {
                self.emitTimings(complete: false, timestamp: timestamp) {
                    owner.observe(event, call: self, timestamp: timestamp, done: complete)
                }
            } else {
                owner.observe(event, call: self, timestamp: timestamp, done: complete)
            }
        }
        let endSegment: () -> Void = {
            guard let lease = self.lease else { done(); continuation(); return }
            owner.runtime.callTotals(lease: lease) { totals, _ in emitSegmentEnd(totals) }
        }
        if self.previous != .recovering {
            owner.observe(EventPayload.CallState(value: CallStatePayload(state: .recovering,
                previous_state: self.previous, extra: nil)), call: self, timestamp: timestamp) {
                self.previous = .recovering
                endSegment()
            }
        } else {
            endSegment()
        }
    }
    deinit { timer?.cancel() }
}
#endif
