import Foundation

enum WebRTCStatsTag: String {
    case peer = "peer"
    case stats = "stats"
    case connection = "connection"
    case track = "track"
    case dataChannel = "datachannel"
    case getUserMedia = "getUserMedia"
    /// Tag for media-path capture data gathered around an ICE ufrag change.
    case mediaPath = "mediapath"
}
