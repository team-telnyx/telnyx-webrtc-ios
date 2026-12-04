import WebRTC
import Foundation

extension RTCIceCandidate {

    /// Extracts the ICE username fragment (`ufrag`) carried by the candidate.
    ///
    /// A `ufrag` is made of ICE characters, which include `+` and `/` in
    /// addition to letters and digits. Matching only word characters drops the
    /// rest of the value, so a fragment such as `aB+/cD` would be reported as
    /// `aB` and no longer identify the ICE generation it belongs to.
    ///
    /// - Returns: The full `ufrag` value, or `nil` when the candidate has none.
    func telnyx_stats_extractUfrag() -> String? {
        let pattern = "ufrag\\s+([A-Za-z0-9+/]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: sdp, range: NSRange(sdp.startIndex..., in: sdp)),
              let range = Range(match.range(at: 1), in: sdp) else {
            return nil
        }
        return String(sdp[range])
    }
}
