import WebRTC
import Foundation

extension RTCMediaStream {
    func telnyx_to_stats_dictionary() -> [String: Any] {
        return ["id": self.streamId]
    }

    /// Captures RTP sample snapshots for all audio and video tracks in the
    /// stream.
    ///
    /// When an ICE ufrag change is detected (e.g. after an ICE restart), this
    /// method can be called to generate media-path RTP captures for each track,
    /// providing a baseline for verifying media flow recovery.
    ///
    /// - Returns: An array of track-level RTP sample dictionaries.
    func telnyx_captureRtpSamples() -> [[String: Any]] {
        var samples: [[String: Any]] = []
        samples.append(contentsOf: self.audioTracks.map { $0.telnyx_captureRtpSample() })
        samples.append(contentsOf: self.videoTracks.map { $0.telnyx_captureRtpSample() })
        return samples
    }
}
