import WebRTC
import Foundation

// MARK: - RTCIceServer Extension
extension RTCIceServer {
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return [
            "urlStrings": self.urlStrings,
            "username": self.username ?? NSNull(),
            "credential": self.credential ?? NSNull(),
            "tlsCertPolicy": self.tlsCertPolicy.telnyx_to_string(),
            "hostname": self.hostname ?? NSNull(),
            "tlsAlpnProtocols": self.tlsAlpnProtocols.isEmpty ? NSNull() : self.tlsAlpnProtocols,
            "tlsEllipticCurves": self.tlsEllipticCurves.isEmpty ? NSNull() : self.tlsEllipticCurves
        ]
    }

    /// Captures ICE server configuration relevant to media-path RTP routing.
    ///
    /// When an ICE ufrag change is detected (e.g. after an ICE restart), this
    /// method produces a simplified dictionary focused on relay/TURN info,
    /// which affects the RTP packet path.
    ///
    /// - Returns: A dictionary with `isTurnRelay`, `hasUsername`, and
    ///   `hasCredential` keys.
    func telnyx_captureRtpSample() -> [String: Any] {
        let isTurnRelay = (self.urlStrings ?? []).contains { url in
            url.hasPrefix("turn:") || url.hasPrefix("turns:")
        }
        return [
            "isTurnRelay": isTurnRelay,
            "hasUsername": self.username != nil,
            "hasCredential": self.credential != nil
        ]
    }
}
