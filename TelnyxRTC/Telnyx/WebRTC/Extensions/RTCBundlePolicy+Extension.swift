import WebRTC
import Foundation

extension RTCBundlePolicy {
    func telnyx_to_string() -> String {
        switch self {
            case .balanced: return "balanced"
            case .maxBundle: return "maxBundle"
            case .maxCompat: return "maxCompat"
            @unknown default: return "unknown"
        }
    }

    /// Captures the bundle policy as a stats dictionary, used as part
    /// of media-path RTP captures when ICE ufrag changes (e.g. after an ICE
    /// restart).
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return ["bundlePolicy": self.telnyx_to_string()]
    }
}
