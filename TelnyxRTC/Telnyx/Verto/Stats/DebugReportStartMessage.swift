import Foundation

class DebugReportStartMessage: StatsMessage  {
    init(reportID: String) {
        super.init(type: .DEBUG_REPORT_START,
                   reportID: reportID,
                   reportData: [
                       MediaPathCaptureSchema.key: [
                           "enabled": true,
                           "schemaVersion": MediaPathCaptureSchema.version,
                           "trigger": MediaPathCaptureSchema.iceUfragChangeTrigger,
                           "rtpSampleTypes": [
                               "inbound-rtp",
                               "outbound-rtp",
                               "remote-inbound-rtp",
                               "remote-outbound-rtp",
                               "media-source",
                               "transport"
                           ]
                       ]
                   ])
    }
}
