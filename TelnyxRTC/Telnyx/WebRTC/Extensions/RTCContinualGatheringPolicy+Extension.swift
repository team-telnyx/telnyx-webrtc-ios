import WebRTC
import Foundation

extension RTCContinualGatheringPolicy {
    func telnyx_to_string() -> String {
        switch self {
            case .gatherContinually: return "gatherContinually"
            case .gatherOnce: return "gatherOnce"
            @unknown default: return "unknown"
        }
    }

    /// Captures the continual gathering policy as a stats dictionary, used as
    /// part of media-path RTP captures when ICE ufrag changes (e.g. after an
    /// ICE restart).
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return ["continualGatheringPolicy": self.telnyx_to_string()]
    }
}
