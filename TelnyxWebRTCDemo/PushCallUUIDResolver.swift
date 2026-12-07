//
//  PushCallUUIDResolver.swift
//  TelnyxWebRTCDemo
//

import Foundation
import CallKit

enum PushCallUUIDResolver {

    static func callEndedReason(forAlert alert: String) -> CXCallEndedReason? {
        switch alert {
        case "Missed call!":
            return .unanswered
        case "Answered Elsewhere":
            return .answeredElsewhere
        default:
            return nil
        }
    }

    /// What the integration genuinely observed the push to be about; the SDK records
    /// only this message kind and never guesses one. The cleanup alerts map to their
    /// kinds so the SDK can correlate the delivery with the earlier incoming-call push.
    static func pushMessageKind(forPayload payload: [AnyHashable: Any]) -> String? {
        let alert = (payload["aps"] as? [String: Any])?["alert"] as? String
        switch alert {
        case "Missed call!":
            return "missed_call"
        case "Answered Elsewhere":
            return "answered_elsewhere"
        default:
            return nil
        }
    }

    static func uuid(
        from metadata: [String: Any]?,
        fallbackUUID: () -> UUID = { UUID() },
        logInvalidCallID: (Any, UUID) -> Void = { callID, uuid in
            print("AppDelegate:: Replacing invalid VoIP push call_id '\(callID)' with fallback UUID: \(uuid)")
        }
    ) -> UUID {
        guard let callIDValue = metadata?["call_id"] else {
            return fallbackUUID()
        }

        guard let callID = callIDValue as? String,
              !callID.isEmpty else {
            let uuid = fallbackUUID()
            logInvalidCallID(callIDValue, uuid)
            return uuid
        }

        guard let uuid = UUID(uuidString: callID) else {
            let uuid = fallbackUUID()
            logInvalidCallID(callID, uuid)
            return uuid
        }

        return uuid
    }

    static func handleMissedCall(
        metadata: [String: Any]?,
        fallbackUUID: () -> UUID = { UUID() },
        handleMissedCallNotification: (UUID, [String: Any]) -> Void
    ) {
        let pushMetadata = metadata ?? [:]
        let uuid = uuid(from: pushMetadata, fallbackUUID: fallbackUUID)
        print("AppDelegate:: Received missed call notification for call: \(uuid)")

        handleMissedCallNotification(uuid, pushMetadata)
    }

    static func handleIncomingCall(
        metadata: [String: Any]?,
        fallbackUUID: () -> UUID = { UUID() },
        processVoIPNotification: (UUID, [String: Any]) -> Void,
        reportNewIncomingCall: (String, UUID) -> Void
    ) {
        let pushMetadata = metadata ?? [:]
        let uuid = uuid(from: pushMetadata, fallbackUUID: fallbackUUID)
        let caller: String

        if metadata == nil {
            caller = "Incoming call"
        } else {
            let callerName = (pushMetadata["caller_name"] as? String) ?? ""
            let callerNumber = (pushMetadata["caller_number"] as? String) ?? ""
            caller = callerName.isEmpty ? (callerNumber.isEmpty ? "Unknown" : callerNumber) : callerName
        }

        processVoIPNotification(uuid, pushMetadata)
        reportNewIncomingCall(caller, uuid)
    }

    static func handleIncomingCall(
        metadata: [String: Any],
        fallbackUUID: () -> UUID = { UUID() },
        processVoIPNotification: (UUID, [String: Any]) -> Void,
        reportNewIncomingCall: (String, UUID) -> Void
    ) {
        handleIncomingCall(
            metadata: Optional(metadata),
            fallbackUUID: fallbackUUID,
            processVoIPNotification: processVoIPNotification,
            reportNewIncomingCall: reportNewIncomingCall
        )
    }
}
