import WebRTC
import Foundation

extension RTCMediaStreamTrack {
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return [
            "enabled": self.isEnabled,
            "id": self.trackId,
            "kind": self.kind,
            "readyState": self.readyState.rawValue
        ]
    }

    /// Captures an RTP sample snapshot of the track's current state.
    ///
    /// The returned dictionary includes metadata that can be correlated with
    /// WebRTC RTP statistics to verify media-path health after an ICE ufrag
    /// change (e.g. after an ICE restart). The `isLive` field indicates
    /// whether the track is actively streaming.
    ///
    /// - Returns: A dictionary with `enabled`, `id`, `kind`, `readyState`,
    ///   and `isLive` keys.
    func telnyx_captureRtpSample() -> [String: Any] {
        let isLive = self.readyState == .live
        return [
            "enabled": self.isEnabled,
            "id": self.trackId ?? NSNull(),
            "kind": self.kind,
            "readyState": self.readyState.rawValue,
            "isLive": isLive
        ]
    }
}
