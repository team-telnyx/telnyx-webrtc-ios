//
//  Socket.swift
//  TelnyxRTC
//
//  Created by Guillermo Battistel on 02/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import Foundation
import Starscream

class Socket: ScopedSDKLogSource {
    func recordSDKLog(level: LogLevel, message: String) {
        callReportV2?.recordLog(level: level, message: message)
    }
    
    weak var delegate: SocketDelegate?
    weak var callReportV2: CallReportV2?
    var isConnected : Bool = false
    private var socket : WebSocket?
    private var reconnect : Bool = false
    internal var signalingServer:URL? = nil
    
    /// Timer for manual connection timeout.
    private var connectionTimeoutTimer: Timer?
    
    /// Prevents the socket's disconnect callback from sending a second non-timeout disconnect
    /// after a connection timeout has already requested a reconnect.
    private var suppressDisconnectCallbackAfterConnectionTimeout = false

    /// JS sender-parity socket counters for the `socket_closed` extra: the frames this
    /// socket sent and received and when the last one happened. Reset on every connect,
    /// like the JS `SocketState` per socket.
    private let countersLock = NSLock()
    private var framesSentCount = 0
    private var framesReceivedCount = 0
    private var lastSentAt: TimeInterval?
    private var lastReceivedAt: TimeInterval?
    /// UTF-8 bytes handed to the socket whose write has not completed yet (the JS
    /// `WebSocket.bufferedAmount`); `counterGeneration` drops completions of an older socket.
    private var pendingWriteBytes = 0
    private var counterGeneration = 0
    /// When the current connect attempt started, for the `socket_failed` extra
    /// `elapsed_ms` (the JS `socket.startedAt` timing).
    private var attemptStartedAt: TimeInterval?

    /// Counts one outbound frame and returns the write completion that releases its bytes.
    private func noteFrameSent(bytes: Int) -> () -> Void {
        countersLock.lock(); defer { countersLock.unlock() }
        framesSentCount += 1
        lastSentAt = ProcessInfo.processInfo.systemUptime
        pendingWriteBytes += bytes
        let generation = counterGeneration
        return { [weak self] in
            guard let self = self else { return }
            self.countersLock.lock(); defer { self.countersLock.unlock() }
            guard self.counterGeneration == generation else { return }
            self.pendingWriteBytes = max(0, self.pendingWriteBytes - bytes)
        }
    }

    private func noteFrameReceived() {
        countersLock.lock(); defer { countersLock.unlock() }
        framesReceivedCount += 1
        lastReceivedAt = ProcessInfo.processInfo.systemUptime
    }

    /// The measured close facts for this socket; the counters keep counting until the
    /// next connect resets them.
    private func socketClose(reason: String?, wasClean: Bool?) -> NativeV2SocketClose {
        countersLock.lock()
        let sent = framesSentCount
        let received = framesReceivedCount
        let sentAt = lastSentAt
        let receivedAt = lastReceivedAt
        let buffered = pendingWriteBytes
        let startedAt = attemptStartedAt
        countersLock.unlock()
        let now = ProcessInfo.processInfo.systemUptime
        return NativeV2SocketClose(reason: reason,
                                   wasClean: wasClean,
                                   bufferedAmount: Double(buffered),
                                   framesSent: Double(sent),
                                   framesReceived: Double(received),
                                   sinceLastSentMs: sentAt.map { max(0, now - $0) * 1000 },
                                   sinceLastReceivedMs: receivedAt.map { max(0, now - $0) * 1000 },
                                   attemptElapsedMs: startedAt.map { max(0, now - $0) * 1000 })
    }

    /// Test seam that allows unit tests to validate request/timer setup without opening a network connection.
    internal var automaticallyConnectWebSocket = true

    /// Connection timeout interval in seconds
    private var connectionTimeout: TimeInterval = 5.0
    
    /// Call report ID captured from REGED message for stateless authentication
    /// Used to authenticate call quality reports posted to voice-sdk-proxy
    var callReportId: String?

    /// Voice SDK ID captured from REGED message
    /// Used as x-voice-sdk-id header when posting call reports
    var voiceSdkId: String?

    func connect(signalingServer: URL) {
        Logger.log.scoped(self).i(message: "Socket:: connect()")
        
        // Cancel any existing timeout timer
        cancelConnectionTimeout()
        suppressDisconnectCallbackAfterConnectionTimeout = false
        
        var request = URLRequest(url: signalingServer)
        request.timeoutInterval = connectionTimeout

        let pinner: FoundationSecurity
        #if DEBUG
        if SSLValidationHelper.shouldAllowSelfSigned(for: signalingServer) {
            pinner = FoundationSecurity(allowSelfSigned: true)
        } else {
            pinner = FoundationSecurity(allowSelfSigned: false)
        }
        #else
        pinner = FoundationSecurity(allowSelfSigned: false)
        #endif

        self.signalingServer = signalingServer
        // A fresh socket attempt restarts the counted frames, like the JS SocketState.
        countersLock.lock()
        framesSentCount = 0
        framesReceivedCount = 0
        lastSentAt = nil
        lastReceivedAt = nil
        pendingWriteBytes = 0
        attemptStartedAt = ProcessInfo.processInfo.systemUptime
        counterGeneration += 1
        countersLock.unlock()
        callReportV2?.socketStarted(url: signalingServer)
        
        self.socket = WebSocket(request: request, certPinner: pinner)
        self.socket?.delegate = self
        
        // Apply the SDK dial timeout to every signaling server, including the default auto URL.
        startConnectionTimeout()
        
        if automaticallyConnectWebSocket {
            self.socket?.connect()
        }
    }
    
    func disconnect(reconnect:Bool) {
        Logger.log.scoped(self).i(message: "Socket:: disconnect()")
        self.reconnect  = reconnect
        
        // Cancel timeout timer since we're explicitly disconnecting
        cancelConnectionTimeout()
        
        self.socket?.disconnect()
    }
    
    internal func telemetrySignalingMessage(_ message: String) -> String {
        guard let reporter = callReportV2,
              let data = message.data(using: .utf8),
              var frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = frame["method"] as? String,
              ["login", "anonymous_login", "telnyx_rtc.login", "telnyx_rtc.anonymous_login"].contains(method),
              var params = frame["params"] as? [String: Any] else { return message }
        params["sdk_instance_id"] = reporter.sdkInstanceId
        params["telemetry_enabled"] = !method.contains("anonymous_login") && reporter.canUpload
        frame["params"] = params
        guard let encoded = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: encoded, encoding: .utf8) else { return message }
        return text
    }

    func sendMessage(message: String?) {
        if self.isConnected == false {
            Logger.log.scoped(self).e(message: "Socket:: not connected...")
            return
        }
        if let message = message,
           let socket = self.socket {
            let transmitted = telemetrySignalingMessage(message)
            callReportV2?.signaling(transmitted, outbound: true)
            let written = noteFrameSent(bytes: transmitted.utf8.count)
            socket.write(string: transmitted, completion: written)
            Logger.log.scoped(self).verto(message: "Socket:: sendMessage() message: \(message)", direction: .outbound)
        } else {
            Logger.log.scoped(self).e(message: "Socket:: sendMessage() Error sending message...")
        }
    }
    
}

// MARK:- WebSocketDelegate
extension Socket : WebSocketDelegate {
    // Fallback to .auto Region
    func shouldFallbackToAuto(signalingServer: URL?) -> Bool {
        guard let url = signalingServer,
              let host = url.host,
              isTelnyxRTCRegionalHost(host),
              let regionPrefix = extractRegionPrefix(from: url),
              let region = Region(rawValue: regionPrefix) else {
            return false
        }
        return region != .auto
    }
    
    private func isTelnyxRTCRegionalHost(_ host: String) -> Bool {
        host.hasSuffix(".rtc.telnyx.com") || host.hasSuffix(".rtcdev.telnyx.com")
    }

    func extractRegionPrefix(from url: URL) -> String? {
        let host = url.host ?? ""
        let components = host.components(separatedBy: ".")
        if components.count >= 2 {
            return components[0] // e.g., "us-west"
        }
        return nil
    }

    
    func didReceive(event: WebSocketEvent, client: WebSocketClient) {
        // Telemetry describes the current socket only: a replaced socket's late teardown
        // must not end the socket that superseded it (JS keys its SocketState per ws).
        let isCurrentSocket = client === socket
        switch event {
        case .connected(let headers):
            // Connection successful - cancel timeout timer
            cancelConnectionTimeout()
            isConnected = true
            callReportV2?.opened()
            self.delegate?.onSocketConnected()
            Logger.log.scoped(self).i(message: "Socket:: websocket is connected: \(headers)")
            break;
            
        case .disconnected(let reason, let code):
            //This are server side disconnections
            cancelConnectionTimeout()
            isConnected = false
            if isCurrentSocket {
                callReportV2?.socketClosed(code: Int(code), local: false, reconnect: reconnect,
                    close: socketClose(reason: reason, wasClean: Int(code) != 1006))
            }
            if suppressDisconnectCallbackAfterConnectionTimeout {
                suppressDisconnectCallbackAfterConnectionTimeout = false
                Logger.log.scoped(self).i(message: "Socket:: websocket disconnected after connection timeout: \(reason) with code: \(code)")
                break
            }
            self.delegate?.onSocketDisconnected(reconnect: self.reconnect,region: nil)
            Logger.log.scoped(self).i(message: "Socket:: websocket is disconnected: \(reason) with code: \(code)")
            break;
            
        case .text(let message):
            noteFrameReceived()
            callReportV2?.signaling(message, outbound: false)
            Logger.log.scoped(self).verto(message: "\(message)", direction: .inbound)
            self.delegate?.onMessageReceived(message: message)
            break;

        case .cancelled:
            if isCurrentSocket {
                callReportV2?.socketClosed(code: nil, local: true, reconnect: reconnect,
                    close: socketClose(reason: nil, wasClean: nil))
            }
            cancelConnectionTimeout()
            isConnected = false
            if suppressDisconnectCallbackAfterConnectionTimeout {
                suppressDisconnectCallbackAfterConnectionTimeout = false
                Logger.log.scoped(self).i(message: "Socket:: WebSocketDelegate .cancelled after connection timeout")
                break
            }
            self.delegate?.onSocketDisconnected(reconnect: self.reconnect,region: nil)
            self.reconnect = false
            Logger.log.scoped(self).i(message: "Socket:: WebSocketDelegate .cancelled")
            break
            
        case .error(let error):
            // JS Connection.ts onerror: every socket error raises WEBSOCKET_ERROR (45002,
            // non-fatal) next to the close facts.
            callReportV2?.socketError(.websocketError)
            if isCurrentSocket {
                callReportV2?.socketClosed(code: nil, local: false,
                    reconnect: shouldFallbackToAuto(signalingServer: signalingServer), transportError: true,
                    close: socketClose(reason: nil, wasClean: false))
            }
            cancelConnectionTimeout()
            isConnected = false
            if suppressDisconnectCallbackAfterConnectionTimeout {
                suppressDisconnectCallbackAfterConnectionTimeout = false
                Logger.log.scoped(self).i(message: "Socket:: WebSocketDelegate .error after connection timeout")
                break
            }
            guard let error = error else {
                Logger.log.scoped(self).e(message: "Socket:: WebSocketDelegate .error UNKNOWN")
                return
            }
            if(shouldFallbackToAuto(signalingServer: self.signalingServer)) {
                Logger.log.scoped(self).i(message: "Socket:: Triggering fallback to auto region due to error: \(error)")
                self.delegate?.onSocketDisconnected(reconnect: true,region: .auto)
            }
            self.delegate?.onSocketError(error: error)
            Logger.log.scoped(self).e(message: "Socket:: WebSocketDelegate .error \(error)")
            break;
            
        case .binary(let data):
            break
        case .ping(_):
            break
        case .pong(_):
            break
        case .viabilityChanged(_):
            break
        case .reconnectSuggested(_):
            break
        case .peerClosed:
            break
        @unknown default:
            break
        }
    }
    
    // MARK: - Connection Timeout Management
    
    /// Sets the connection timeout interval
    /// - Parameter timeout: Timeout interval in seconds (minimum 5 seconds)
    public func setConnectionTimeout(_ timeout: TimeInterval) {
        connectionTimeout = max(5.0, timeout)
    }
    
    /// The currently configured WebSocket request timeout interval.
    internal var currentRequestTimeoutInterval: TimeInterval? {
        socket?.request.timeoutInterval
    }

    /// Whether the manual connection timeout timer is currently scheduled.
    internal var hasConnectionTimeoutTimer: Bool {
        connectionTimeoutTimer != nil
    }

    /// Starts the connection timeout timer.
    private func startConnectionTimeout() {
        connectionTimeoutTimer = Timer.scheduledTimer(withTimeInterval: connectionTimeout, repeats: false) { [weak self] _ in
            self?.handleConnectionTimeout()
        }
    }
    
    /// Cancels the connection timeout timer
    private func cancelConnectionTimeout() {
        connectionTimeoutTimer?.invalidate()
        connectionTimeoutTimer = nil
    }
    
    /// Handles connection timeout by triggering the reconnect mechanism.
    internal func handleConnectionTimeout() {
        Logger.log.scoped(self).e(message: "Socket:: Connection timeout after \(connectionTimeout) seconds")
        cancelConnectionTimeout()
        
        // Mark as not connected and disconnect socket
        isConnected = false
        let shouldSuppressDisconnectCallback = socket != nil
        suppressDisconnectCallbackAfterConnectionTimeout = shouldSuppressDisconnectCallback
        socket?.disconnect()
        if !shouldSuppressDisconnectCallback {
            suppressDisconnectCallbackAfterConnectionTimeout = false
        }
        
        let reconnectRegion = connectionTimeoutReconnectRegion(signalingServer: signalingServer)
        Logger.log.scoped(self).i(message: "Socket:: Triggering reconnect due to timeout with region: \(String(describing: reconnectRegion))")
        delegate?.onSocketDisconnected(reconnect: true, region: reconnectRegion)
    }

    /// Region override to pass to TxClient after a connection timeout.
    /// Region URLs fall back to `.auto`; default/auto URLs keep `nil` so TxClient redials the same URL.
    internal func connectionTimeoutReconnectRegion(signalingServer: URL?) -> Region? {
        shouldFallbackToAuto(signalingServer: signalingServer) ? .auto : nil
    }
    
    
}
