import WebRTC
import Foundation

extension RTCIceGatheringState {
    func telnyx_to_string() -> String {
        switch self {
            case .new: return "new"
            case .gathering: return "gathering"
            case .complete: return "complete"
            @unknown default: return "unknown"
        }
    }

    /// Captures the ICE gathering state as a stats dictionary, used as part
    /// of media-path RTP captures when ICE ufrag changes (e.g. after an ICE
    /// restart).
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return ["iceGatheringState": self.telnyx_to_string()]
    }
}
