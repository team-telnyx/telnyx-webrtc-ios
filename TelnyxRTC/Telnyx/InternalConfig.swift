//
//  Config.swift
//  TelnyxRTC
//
//  Created by Guillermo Battistel on 02/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import Foundation
import WebRTC

// MARK: - Production Servers
private let prodHost = "wss://rtc.telnyx.com"
// UDP preferred for lower latency, TCP as fallback for restrictive firewalls
private let prodTurnServerUdp = "turn:turn.telnyx.com:3478?transport=udp"
private let prodTurnTcpUrl = "turn:turn.telnyx.com:3478?transport=tcp"
private let prodTurns443Url = "turns:turn.telnyx.com:443"
private let prodStunUrl = "stun:stun.telnyx.com:3478"
// UDP TURN server (primary - lower latency)
private let prodTurnUdp = RTCIceServer(urlStrings: [prodTurnServerUdp],
                                        username: "testuser",
                                        credential: "testpassword")
// TCP TURN server (fallback - for restrictive firewalls)
private let prodTurnTcp = RTCIceServer(urlStrings: [prodTurnTcpUrl],
                                        username: "testuser",
                                        credential: "testpassword")
// TURNS 443 server (last-resort fallback for highly restrictive firewalls that only allow outbound HTTPS)
private let prodTurns443 = RTCIceServer(urlStrings: [prodTurns443Url],
                                          username: "testuser",
                                          credential: "testpassword")
private let prodStun = RTCIceServer(urlStrings: [prodStunUrl])
// Google STUN server for additional STUN redundancy (aligned with JS WebRTC SDK)
private let googleStun = RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302"])
private let prodIceServers = [prodStun, googleStun, prodTurnUdp, prodTurnTcp, prodTurns443]

// MARK: - Development Servers
private let developmentHost = "wss://rtcdev.telnyx.com"
// UDP preferred for lower latency, TCP as fallback for restrictive firewalls
private let devTurnServerUdp = "turn:turndev.telnyx.com:3478?transport=udp"
private let devTurnTcpUrl = "turn:turndev.telnyx.com:3478?transport=tcp"
private let devTurns443Url = "turns:turndev.telnyx.com:443"
private let devStunUrl = "stun:stundev.telnyx.com:3478"
// UDP TURN server (primary - lower latency)
private let devTurnUdp = RTCIceServer(urlStrings: [devTurnServerUdp],
                                       username: "testuser",
                                       credential: "testpassword")
// TCP TURN server (fallback - for restrictive firewalls)
private let devTurnTcp = RTCIceServer(urlStrings: [devTurnTcpUrl],
                                       username: "testuser",
                                       credential: "testpassword")
// TURNS 443 server (last-resort fallback for highly restrictive firewalls that only allow outbound HTTPS)
private let devTurns443 = RTCIceServer(urlStrings: [devTurns443Url],
                                          username: "testuser",
                                          credential: "testpassword")
private let devStun = RTCIceServer(urlStrings: [devStunUrl])
private let devIceServers = [devStun, googleStun, devTurnUdp, devTurnTcp, devTurns443]

/// Builds a signaling server URL without force unwrapping the parse result.
///
/// `prodHost` and `developmentHost` are compile-time constants, so a malformed
/// value is a programming error rather than a runtime condition. If that ever
/// happens, log it and fall back to a file URL so constructing the SDK cannot
/// crash; the connection attempt then fails through the existing socket error
/// path instead of trapping.
private func signalingServerURL(from address: String) -> URL {
    if let url = URL(string: address) {
        return url
    }
    Logger.log.e(message: "InternalConfig:: invalid signaling server address [\(address)]")
    return URL(fileURLWithPath: address)
}

struct InternalConfig {
    let prodSignalingServer: URL
    let developmentSignalingServer: URL
    let prodWebRTCIceServers: [RTCIceServer]
    let devWebRTCIceServers: [RTCIceServer]

    // Primary TURN servers (UDP - lower latency)
    static let prodTurnServer = prodTurnServerUdp
    static let prodTurnServerTcp = prodTurnTcpUrl
    static let prodStunServer = prodStunUrl
    static let devTurnServer = devTurnServerUdp
    static let devTurnServerTcp = devTurnTcpUrl
    static let devStunServer = devStunUrl

    static let `default` = InternalConfig(prodSignalingServer: signalingServerURL(from: prodHost),
                                          developmentSignalingServer: signalingServerURL(from: developmentHost),
                                          prodWebRTCIceServers: prodIceServers,
                                          devWebRTCIceServers: devIceServers)

    // MARK: - Notification Names
    struct NotificationNames {
        static let acmResetStarted = "ACMResetStarted"
        static let acmResetCompleted = "ACMResetCompleted"
        static let audioRouteChanged = "AudioRouteChanged"
    }
}
