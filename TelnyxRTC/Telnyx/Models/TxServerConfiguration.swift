//
//  TxServerConfiguration.swift
//  TelnyxRTC
//
//  Created by Guillermo Battistel on 18/08/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import TelnyxWebRTC
import Foundation

public enum WebRTCEnvironment {
    case development
    case production
}
/// This class contains all the properties related to: Signaling server URL and  STUN / TURN servers
public struct TxServerConfiguration {

    public internal(set) var environment: WebRTCEnvironment = .production
    public internal(set) var region: Region = .auto
    public internal(set) var signalingServer: URL
    public internal(set) var pushMetaData: [String:Any]?
    public internal(set) var webRTCIceServers: [RTCIceServer]

    /// Replace only the routing hint, preserving custom paths, ports and query options.
    /// Passing nil also removes a hint embedded in an already-built configuration.
    internal func replacingVoiceSdkId(_ voiceSdkId: String?, clearPushMetadata: Bool = false) -> TxServerConfiguration {
        var configuration = self
        if clearPushMetadata {
            configuration.pushMetaData = nil
        }
        var components = URLComponents(url: signalingServer, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems?.filter { $0.name != "voice_sdk_id" } ?? []
        if let voiceSdkId, !voiceSdkId.isEmpty {
            queryItems.append(URLQueryItem(name: "voice_sdk_id", value: voiceSdkId))
        }
        components?.queryItems = queryItems.isEmpty ? nil : queryItems
        configuration.signalingServer = components?.url ?? signalingServer
        return configuration
    }

    /// Constructor for the Server configuration parameters.
    /// - Parameters:
    ///   - signalingServer: To define the signaling server URL `wss://address:port`
    ///   - webRTCIceServers: To define custom ICE servers
    ///   - pushMetaData: Contains push info when a PN is received
    public init(signalingServer: URL? = nil, webRTCIceServers: [RTCIceServer]? = nil, environment: WebRTCEnvironment = .production,pushMetaData:[String: Any]? = nil,region:Region = Region.auto) {
        
        self.region = region
        self.pushMetaData = pushMetaData
        // Get rtc_id  to setup TxPushServerConfig
        let rtc_id = (pushMetaData?["voice_sdk_id"] as? String)


        Logger.log.i(message: "TxServerConfiguration:: signalingServer [\(String(describing: signalingServer))] webRTCIceServers [\(String(describing: webRTCIceServers))] environment [\(String(describing: environment))] ip - [\(String(describing: rtc_id))] region [\(region)]")
        
        
        func createQuery(with rtc_id: String) -> String {
            let encodedId = rtc_id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            return "?voice_sdk_id=\(encodedId)"
        }
        
        let regionPrefix: String = {
            if region != .auto {
                   return "\(region.rawValue)."
               }
               return ""
           }()

        // Determine the base URL or host based on the environment or signalingServer
        if let signalingServer = signalingServer {
            if let rtc_id = rtc_id {
                // Use only the host of signalingServer if it already has queries
                let host = "wss://\(regionPrefix)\(signalingServer.host ?? "")"
                let query = createQuery(with: rtc_id)
                let pushRtcServer = "\(host)\(query)"
                self.signalingServer = URL(string: pushRtcServer) ?? signalingServer
            } else {
                self.signalingServer = signalingServer
            }
        } else {
            // Always use production server unless explicitly set to development
            let baseURL = (environment == .development) ? InternalConfig.default.developmentSignalingServer : InternalConfig.default.prodSignalingServer
            if let rtc_id = rtc_id {
                let query = createQuery(with: rtc_id)
                let pushRtcServer = "wss://\(regionPrefix)\(baseURL.host ?? "")\(query)"
                self.signalingServer = URL(string: pushRtcServer) ?? baseURL
            } else {
                self.signalingServer = URL(string: "wss://\(regionPrefix)\(baseURL.host ?? "")")!
            }
            self.environment = environment
        }

        if region != .auto {
            Logger.log.i(message: "TxServerConfiguration:: resolved signaling server for region [\(region)]: \(self.signalingServer.absoluteString)")
        }

        if let webRTCIceServers = webRTCIceServers {
            self.webRTCIceServers = webRTCIceServers
        } else {
            // Always use production servers unless explicitly set to development
            self.webRTCIceServers = (environment == .development)
                ? InternalConfig.default.devWebRTCIceServers
                : InternalConfig.default.prodWebRTCIceServers
        }
    }
}

import Foundation

extension String {

    func fromBase64() -> String? {
        guard let data = Data(base64Encoded: self) else {
            return nil
        }

        return String(data: data, encoding: .utf8)
    }

    func toBase64() -> String {
        return Data(self.utf8).base64EncodedString()
    }

}
