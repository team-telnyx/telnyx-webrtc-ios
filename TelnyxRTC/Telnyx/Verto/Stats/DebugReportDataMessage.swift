import Foundation

/// Wire contract for the media-path RTP capture that accompanies an ICE ufrag
/// change. The debug-report messages normalize capture payloads here so the
/// backend can rely on one schema for every capture, regardless of the caller.
enum MediaPathCaptureSchema {
    /// Payload key carried inside `debug_report_data`.
    static let key = "mediaPathCapture"
    /// Version of the capture payload layout.
    static let version = 1
    /// Capture trigger used for cellular handovers that restart ICE.
    static let iceUfragChangeTrigger = "iceUfragChange"

    /// Adds the fields the backend expects to a capture payload supplied by
    /// `Call+IceRestart`.
    ///
    /// - Parameter capture: Raw media-path capture context.
    /// - Returns: A copy of the context stamped with the schema version, the
    ///   capture trigger, the number of RTP samples and derived ufrag-change
    ///   flags.
    static func normalized(_ capture: [String: Any]) -> [String: Any] {
        var normalized = capture
        normalized["schemaVersion"] = version
        if normalized["trigger"] == nil {
            normalized["trigger"] = iceUfragChangeTrigger
        }

        let rtpSamples = capture["rtpSamples"] as? [[String: Any]] ?? []
        if normalized["rtpSampleCount"] == nil {
            normalized["rtpSampleCount"] = rtpSamples.count
        }

        normalized["localUfragChanged"] = capture["localUfragChanged"] as? Bool
            ?? changed(previous: capture["previousLocalUfrag"], current: capture["localUfrag"])
        normalized["remoteUfragChanged"] = capture["remoteUfragChanged"] as? Bool
            ?? changed(previous: capture["previousRemoteUfrag"], current: capture["remoteUfrag"])
        return normalized
    }

    private static func changed(previous: Any?, current: Any?) -> Bool {
        guard let previous = previous as? String, let current = current as? String else { return false }
        return previous != current
    }
}

class DebugReportDataMessage: StatsMessage  {
    init(reportID: String, reportData: [String: Any]) {

        var data = reportData
        data["timeTaken"] = 1
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = dateFormatter.string(from: Date())
        data["timestamp"] = timestamp
        if let capture = reportData[MediaPathCaptureSchema.key] as? [String: Any] {
            data[MediaPathCaptureSchema.key] = MediaPathCaptureSchema.normalized(capture)
        }
        super.init(type: .DEBUG_REPORT_DATA,
                   reportID: reportID,
                   reportData: data)
    }
}
