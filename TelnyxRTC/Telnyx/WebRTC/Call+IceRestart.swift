import Foundation
import TelnyxWebRTC

/// Per-call attempt state; raw SDP, ICE passwords and ufrags never enter logs.
internal struct IceRestartDiagnosticAttempt {
    let id = UUID().uuidString.lowercased()
    private let local: [String]
    private let remote: [String]

    init(localSDP: String?, remoteSDP: String?) {
        local = Self.ufrags(localSDP)
        remote = Self.ufrags(remoteSDP)
    }

    private static func ufrags(_ sdp: String?) -> [String] {
        let values = (sdp ?? "").components(separatedBy: .newlines).compactMap { line -> String? in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("a=ice-ufrag:") else { return nil }
            let value = String(line.dropFirst("a=ice-ufrag:".count))
            return value.isEmpty ? nil : value
        }
        return Array(Set(values)).sorted()
    }

    func context(phase: String, localSDP: String?, remoteSDP: String?) -> [String: Any] {
        let currentLocal = Self.ufrags(localSDP)
        let currentRemote = Self.ufrags(remoteSDP)
        var result: [String: Any] = [
            "restartAttemptId": id, "phase": phase,
            "localUfragAvailable": !currentLocal.isEmpty,
            "remoteUfragAvailable": !currentRemote.isEmpty
        ]
        if !local.isEmpty && !currentLocal.isEmpty {
            result["localUfragChanged"] = local != currentLocal
        }
        if !remote.isEmpty && !currentRemote.isEmpty {
            result["remoteUfragChanged"] = remote != currentRemote
        }
        return result
    }

    static func safeSample(type: String, values: [String: NSObject]) -> [String: Any]? {
        guard ["inbound-rtp", "outbound-rtp", "remote-inbound-rtp", "remote-outbound-rtp", "transport"].contains(type) else { return nil }
        var sample: [String: Any] = ["type": type]
        for key in ["packetsSent", "packetsReceived", "bytesSent", "bytesReceived", "packetsLost", "jitter", "roundTripTime", "totalRoundTripTime", "retransmittedPacketsSent", "concealedSamples", "totalSamplesReceived"] {
            if let value = values[key] as? NSNumber, value.doubleValue.isFinite {
                sample[key] = value
            }
        }
        return sample
    }
}

// MARK: - ICE Restart handling
extension Call {

    private func recordIceMediaSnapshot(attempt: IceRestartDiagnosticAttempt, phase: String) {
        guard let collector = callReportCollector, let connection = peer?.connection else { return }
        var context = attempt.context(
            phase: phase,
            localSDP: connection.localDescription?.sdp,
            remoteSDP: connection.remoteDescription?.sdp
        )
        context["callId"] = signalingCallId.uuidString.lowercased()
        // Record SDP application separately: stats completion is asynchronous and
        // neither this point nor one counter snapshot proves audio recovery.
        collector.addLogEntry(level: "info", message: "ICE restart media-path observation", context: context)
        connection.statistics { report in
            var snapshot = context
            snapshot["rtpSamples"] = report.statistics.values.compactMap { stat -> [String: Any]? in
                guard var sample = IceRestartDiagnosticAttempt.safeSample(type: stat.type, values: stat.values) else { return nil }
                sample["id"] = stat.id
                sample["timestampUs"] = stat.timestamp_us
                return sample
            }
            collector.addLogEntry(level: "info", message: "ICE restart RTP counter snapshot", context: snapshot)
        }
    }

    /// Mirrors the JavaScript SDK's ICE-restart lifecycle entries in the
    /// call-report `logs` array. These are signaling lifecycle events, not
    /// WebRTC statistics snapshots.
    private func recordIceRestartEvent(level: String = "info", message: String, context: [String: Any] = [:]) {
        var eventContext = context
        eventContext["callId"] = signalingCallId.uuidString
        if let sessionId = sessionId {
            eventContext["sessionId"] = sessionId
        }
        callReportCollector?.addLogEntry(
            level: level,
            message: message,
            context: eventContext
        )
    }
    
    /// Performs ICE restart to renegotiate ICE candidates when network conditions change
    /// This helps resolve audio delay issues by establishing new network paths
    /// - Parameter completion: Callback indicating success or failure of the ICE restart
    public func iceRestart(completion: @escaping (_ success: Bool, _ error: Error?) -> Void) {
        guard let peer = self.peer,
              let sessionId = self.sessionId else {
            Logger.log.e(message: "[ICE-RESTART] Call:: ICE restart failed - missing peer, callId, or sessionId")
            recordIceRestartEvent(
                level: "error",
                message: "ICE restart failed - missing required parameters"
            )
            completion(false, NSError(domain: "Call", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing required parameters for ICE restart"]))
            return
        }

        guard let socket = self.socket, socket.isConnected else {
            let error = NSError(domain: "Call", code: -5, userInfo: [NSLocalizedDescriptionKey: "Signaling socket is not connected"])
            Logger.log.w(message: "[ICE-RESTART] Call:: ICE restart skipped - signaling socket is not connected")
            recordIceRestartEvent(
                level: "warn",
                message: "ICE restart skipped - signaling socket is not connected"
            )
            completion(false, error)
            return
        }
        
        // Check if call is in a valid state for ICE restart
        guard self.callState == .ACTIVE || self.callState == .CONNECTING else {
            Logger.log.w(message: "[ICE-RESTART] Call:: ICE restart skipped - call not in active state: \(self.callState)")
            recordIceRestartEvent(
                level: "warn",
                message: "ICE restart skipped - call not in active state",
                context: ["callState": callState.value]
            )
            completion(false, NSError(domain: "Call", code: -2, userInfo: [NSLocalizedDescriptionKey: "Call not in active state"]))
            return
        }
        
        // Set ICE restart flag to prevent automatic answer
        self.isIceRestarting = true
        recordIceRestartEvent(message: "ICE restart: initiated")
        if callReportCollector != nil {
            let attempt = IceRestartDiagnosticAttempt(
                localSDP: peer.connection?.localDescription?.sdp,
                remoteSDP: peer.connection?.remoteDescription?.sdp
            )
            iceRestartDiagnosticAttempt = attempt
            recordIceMediaSnapshot(attempt: attempt, phase: "beforeRestart")
        }
        
        // Mark that we need to reset audio after ICE restart to clear jitter buffers
        self.shouldResetAudioAfterIceRestart = true
        
        // Perform ICE restart on the peer connection
        peer.iceRestart { [weak self] (sdp, error) in
            guard let self = self else {
                completion(false, NSError(domain: "Call", code: -3, userInfo: [NSLocalizedDescriptionKey: "Call instance deallocated"]))
                return
            }
            
            if let error = error {
                Logger.log.e(message: "[ICE-RESTART] Call:: ICE restart failed: \(error)")
                self.recordIceRestartEvent(
                    level: "error",
                    message: "ICE restart offer creation failed",
                    context: ["error": error.localizedDescription]
                )
                
                // Reset ICE restart flags
                self.isIceRestarting = false
                self.shouldResetAudioAfterIceRestart = false
                self.iceRestartDiagnosticAttempt = nil
                
                completion(false, error)
                return
            }
            
            guard let sdp = sdp else {
                Logger.log.e(message: "[ICE-RESTART] Call:: ICE restart failed - no SDP generated")
                self.recordIceRestartEvent(
                    level: "error",
                    message: "ICE restart failed - no SDP generated"
                )
                
                // Reset ICE restart flags
                self.isIceRestarting = false
                self.shouldResetAudioAfterIceRestart = false
                self.iceRestartDiagnosticAttempt = nil
                
                completion(false, NSError(domain: "Call", code: -4, userInfo: [NSLocalizedDescriptionKey: "No SDP generated"]))
                return
            }
            
            // Send ICE restart message via telnyx_rtc.modify
            let iceRestartMessage = ICERestartMessage(sessionId: sessionId, callId: self.signalingCallId.uuidString, sdp: sdp.sdp)
            let message = iceRestartMessage.encode() ?? ""
            socket.sendMessage(message: message)
            self.recordIceRestartEvent(
                message: "ICE restart: sending \(self.useTrickleIce ? "trickle " : "")Modify with new offer SDP",
                context: ["trickle": self.useTrickleIce]
            )

            // Keep the restart in flight until the updateMedia answer is applied.
            // Sending an SDP offer is only a request, not successful recovery.
            
            // Stop ICE gathering to prevent further candidates
            self.peer?.stopICEGathering()
            
            completion(true, nil)
        }
    }
    
    /// Automatically triggers ICE restart when network conditions change
    /// This is called internally when network quality degrades
    internal func autoIceRestart() {
        iceRestart { [weak self] (success, error) in
            if success {
                Logger.log.i(message: "[ICE-RESTART] Call:: Auto ICE restart completed successfully")
            } else {
                Logger.log.e(message: "[ICE-RESTART] Call:: Auto ICE restart failed: \(error?.localizedDescription ?? "Unknown error")")
            }
        }
    }
    
    /// Sets up automatic ICE restart when network conditions improve
    /// This should be called when the call becomes active
    internal func setupAutoIceRestart() {
        // Note: Auto ICE restart setup removed as NetworkQualityMonitor is not being ported
        // This method is kept for future implementation if needed
    }
    
    /// Removes automatic ICE restart monitoring
    /// This should be called when the call ends
    internal func removeAutoIceRestart() {
        // Note: Auto ICE restart removal removed as NetworkQualityMonitor is not being ported
        // This method is kept for future implementation if needed
    }
    
    /// Handles ICE restart response from the server
    /// - Parameters:
    ///   - message: The verto message containing the ICE restart response
    ///   - dataMessage: The raw message data
    ///   - txClient: The TxClient instance
    internal func handleIceRestartResponse(message: Message, dataMessage: String, txClient: TxClient) {
        guard let result = message.result,
              let action = result["action"] as? String,
              action == "updateMedia" else {
            return
        }

        guard let sdp = result["sdp"] as? String else {
            let error = NSError(
                domain: "Call",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "ICE restart Modify response missing SDP"]
            )
            Logger.log.e(message: "[ICE-RESTART] Call:: ICE restart Modify response missing SDP")
            recordIceRestartEvent(
                level: "error",
                message: "ICE restart Modify response missing SDP"
            )
            isIceRestarting = false
            shouldResetAudioAfterIceRestart = false
            iceRestartDiagnosticAttempt = nil
            delegate?.callIceRestartFailed(call: self, error: error)
            return
        }
        
        Logger.log.i(message: "[ICE-RESTART] Call:: Processing ICE restart response")
        recordIceRestartEvent(message: "ICE restart Modify response received")
        
        // Set the new remote SDP from the ICE restart response as answer
        let remoteDescription = RTCSessionDescription(type: .answer, sdp: sdp)
        self.peer?.connection?.setRemoteDescription(remoteDescription, completionHandler: { [weak self] (error) in
            guard let self = self else { return }
            
            if let error = error {
                Logger.log.e(message: "[ICE-RESTART] Call:: Error setting ICE restart remote description: \(error)")
                self.recordIceRestartEvent(
                    level: "error",
                    message: "ICE restart remote SDP apply failed",
                    context: ["error": error.localizedDescription]
                )
                
                // Reset ICE restart flags
                self.isIceRestarting = false
                self.shouldResetAudioAfterIceRestart = false
                self.iceRestartDiagnosticAttempt = nil
                self.delegate?.callIceRestartFailed(call: self, error: error)
            } else {
                
                // Reset audio to clear jitter buffers after successful ICE restart
                if self.shouldResetAudioAfterIceRestart {
                    Logger.log.i(message: "[ICE-RESTART] Call:: Resetting audio to clear jitter buffers after ICE restart with preserved speaker state")
                    self.resetAudioDeviceWithNetworkState()
                }
                
                // Reset ICE restart flags
                self.isIceRestarting = false
                self.shouldResetAudioAfterIceRestart = false
                
                Logger.log.i(message: "[ICE-RESTART] Call:: ICE restart completed successfully - connection should be stable")
                self.recordIceRestartEvent(message: "ICE restart remote SDP applied")
                if let attempt = self.iceRestartDiagnosticAttempt {
                    self.recordIceMediaSnapshot(attempt: attempt, phase: "remoteSDPApplied")
                }
                self.iceRestartDiagnosticAttempt = nil
                self.delegate?.callIceRestartCompleted(call: self)
            }
        })
    }
}
