import WebRTC
import Foundation

extension RTCIceCandidate {

    /// Extracts the ICE username fragment (ufrag) from the candidate's SDP string.
    ///
    /// The candidate SDP typically ends with `ufrag <value>`. This method
    /// returns the full ufrag value, including characters such as `+`, `-`,
    /// `.`, `/`, `=`, `_`, and `~` that are valid per RFC 8440 but were
    /// previously dropped by the `\w+` pattern, causing truncated ufrags that
    /// broke ufrag-change detection and media-path RTP captures after ICE
    /// restarts.
    ///
    /// - Returns: The ufrag string, or `nil` if no `ufrag` attribute is present.
    func telnyx_stats_extractUfrag() -> String? {
        // Covers the full RFC 8440 / ICE character set: letters, digits,
        // `+`, `/`, `=`, `_`, `-`, `.`, and `~`. The original `\w+` only
        // captured `[a-zA-Z0-9_]`, truncating ufrags with additional chars.
        let pattern = "ufrag\\s+([A-Za-z0-9+/=_.~-]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: sdp, range: NSRange(sdp.startIndex..., in: sdp)),
              let range = Range(match.range(at: 1), in: sdp) else {
            return nil
        }
        return String(sdp[range])
    }

    /// Detects whether the ICE ufrag has changed between this candidate and a
    /// previous candidate.
    ///
    /// Used to trigger media-path RTP captures after an ICE restart, where the
    /// ufrag is refreshed. The comparison relies on `telnyx_stats_extractUfrag()`
    /// so it correctly handles ufrags containing non-word characters.
    ///
    /// - Parameter previous: The previous ICE candidate, or `nil` if this is
    ///   the first candidate observed (treated as a change when the current
    ///   candidate has an ufrag).
    /// - Returns: `true` if the ufrag differs between the two candidates,
    ///   `false` otherwise.
    func telnyx_hasUfragChanged(from previous: RTCIceCandidate?) -> Bool {
        let currentUfrag = self.telnyx_stats_extractUfrag()
        guard let previousUfrag = previous?.telnyx_stats_extractUfrag() else {
            // No previous ufrag to compare against — treat as a change if
            // the current candidate has an ufrag.
            return currentUfrag != nil
        }
        return previousUfrag != currentUfrag
    }

    /// Captures an RTP-path diagnostic snapshot of this ICE candidate.
    ///
    /// When an ICE ufrag change is detected (e.g. after an ICE restart), this
    /// method produces a dictionary that can be correlated with media-stream
    /// RTP samples to verify media-path recovery.
    ///
    /// - Returns: A dictionary with the candidate SDP, `sdpMLineIndex`,
    ///   `sdpMid`, and extracted `usernameFragment`.
    func telnyx_captureRtpSample() -> [String: Any] {
        var sample: [String: Any] = [
            "candidate": self.sdp,
            "sdpMLineIndex": Int(self.sdpMLineIndex)
        ]
        if let sdpMid = self.sdpMid {
            sample["sdpMid"] = sdpMid
        }
        if let ufrag = self.telnyx_stats_extractUfrag() {
            sample["usernameFragment"] = ufrag
        }
        return sample
    }
}
