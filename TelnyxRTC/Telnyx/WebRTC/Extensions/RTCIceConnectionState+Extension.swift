import WebRTC
import Foundation

extension RTCIceConnectionState {
    func telnyx_to_string() -> String {
        switch self {
            case .new: return "new"
            case .checking: return "checking"
            case .connected: return "connected"
            case .completed: return "completed"
            case .failed: return "failed"
            case .disconnected: return "disconnected"
            case .closed: return "closed"
            case .count: return "count"
            @unknown default: return "unknown"
        }
    }

    /// Captures the ICE connection state as a stats dictionary, used as part
    /// of media-path RTP captures when ICE ufrag changes (e.g. after an ICE
    /// restart).
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return ["iceConnectionState": self.telnyx_to_string()]
    }
}
