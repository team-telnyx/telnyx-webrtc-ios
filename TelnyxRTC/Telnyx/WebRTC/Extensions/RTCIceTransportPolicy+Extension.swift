import WebRTC
import Foundation

extension RTCIceTransportPolicy {
    func telnyx_to_string() -> String {
        switch self {
            case .all: return "all"
            case .noHost: return "noHost"
            case .none: return "none"
            case .relay: return "relay"
            @unknown default: return "unknown"
        }
    }

    /// Captures the ICE transport policy as a stats dictionary, used as part
    /// of media-path RTP captures when ICE ufrag changes (e.g. after an ICE
    /// restart).
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return ["iceTransportPolicy": self.telnyx_to_string()]
    }
}
