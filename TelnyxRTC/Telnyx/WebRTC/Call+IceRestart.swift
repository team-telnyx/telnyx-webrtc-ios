import Foundation
import WebRTC

/// Process-wide store for in-flight media-path captures. Keyed by call identity
/// so a capture can be armed before an ICE restart and consumed when the answer
/// arrives, while still allowing concurrent calls.
private enum MediaPathCaptureStore {
    static let lock = NSLock()
    static var pending: [ObjectIdentifier: [String: Any]] = [:]
}

// MARK: - ICE Restart handling
extension Call {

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

        // Snapshot the current ICE ufrags before the restart so the media-path
        // capture sent when the answer arrives can show exactly what changed.
        let captureAttemptId = beginMediaPathCaptureAttempt()
        recordIceRestartEvent(
            message: "ICE restart: media-path capture armed",
            context: ["restartAttemptId": captureAttemptId]
        )
        
        // Mark that we need to reset audio after ICE restart to clear jitter buffers
        self.shouldResetAudioAfterIceRestart = true
        
        // Perform ICE restart on the peer connection
        let captureKey = ObjectIdentifier(self)
        peer.iceRestart { [weak self] (sdp, error) in
            guard let self = self else {
                Self.discardMediaPathCaptureAttempt(for: captureKey)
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
                _ = self.takeMediaPathCaptureAttempt()
                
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
                _ = self.takeMediaPathCaptureAttempt()
                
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
            _ = takeMediaPathCaptureAttempt()
            isIceRestarting = false
            shouldResetAudioAfterIceRestart = false
            delegate?.callIceRestartFailed(call: self, error: error)
            return
        }
        
        Logger.log.i(message: "[ICE-RESTART] Call:: Processing ICE restart response")
        recordIceRestartEvent(message: "ICE restart Modify response received")
        
        // Set the new remote SDP from the ICE restart response as answer
        let remoteDescription = RTCSessionDescription(type: .answer, sdp: sdp)
        let captureKey = ObjectIdentifier(self)
        self.peer?.connection?.setRemoteDescription(remoteDescription, completionHandler: { [weak self] (error) in
            guard let self = self else {
                Self.discardMediaPathCaptureAttempt(for: captureKey)
                return
            }
            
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
                _ = self.takeMediaPathCaptureAttempt()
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

                // The answer carries the new ICE ufrags. Capture the media path
                // now so ICE-ufrag changes can be correlated with RTP behaviour.
                if let captureAttempt = self.takeMediaPathCaptureAttempt() {
                    self.emitMediaPathCapture(attempt: captureAttempt)
                }

                self.delegate?.callIceRestartCompleted(call: self)
            }
        })
    }

    // MARK: - Media-path RTP capture

    /// Snapshots the ICE ufrags in use before the restart and returns a
    /// correlation identifier for the capture sent when the answer arrives.
    private func beginMediaPathCaptureAttempt() -> String {
        let attemptId = UUID().uuidString.lowercased()
        let attempt: [String: Any] = [
            "restartAttemptId": attemptId,
            "previousLocalUfrag": Self.extractIceUfrag(from: peer?.connection?.localDescription?.sdp) ?? "unavailable",
            "previousRemoteUfrag": Self.extractIceUfrag(from: peer?.connection?.remoteDescription?.sdp) ?? "unavailable",
            "startedAt": Self.captureTimestamp()
        ]

        MediaPathCaptureStore.lock.lock()
        MediaPathCaptureStore.pending[ObjectIdentifier(self)] = attempt
        MediaPathCaptureStore.lock.unlock()
        return attemptId
    }

    private func takeMediaPathCaptureAttempt() -> [String: Any]? {
        MediaPathCaptureStore.lock.lock()
        defer { MediaPathCaptureStore.lock.unlock() }
        return MediaPathCaptureStore.pending.removeValue(forKey: ObjectIdentifier(self))
    }

    private static func discardMediaPathCaptureAttempt(for key: ObjectIdentifier) {
        MediaPathCaptureStore.lock.lock()
        MediaPathCaptureStore.pending.removeValue(forKey: key)
        MediaPathCaptureStore.lock.unlock()
    }

    private static func extractIceUfrag(from sdp: String?) -> String? {
        guard let sdp = sdp else { return nil }
        for line in sdp.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("a=ice-ufrag:") else { continue }
            let ufrag = String(trimmed.dropFirst("a=ice-ufrag:".count))
            if !ufrag.isEmpty { return ufrag }
        }
        return nil
    }

    private static func captureTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    /// Reports the ICE ufrag pair that changed and the RTP counters observed
    /// after the new media path was applied. The payload is queued as a debug
    /// report data message so b2bua-rtc behaviour can be analyzed server-side,
    /// and the same context is posted locally for the sample app's diagnostics.
    private func emitMediaPathCapture(attempt: [String: Any]) {
        let previousLocal = attempt["previousLocalUfrag"] as? String ?? "unavailable"
        let previousRemote = attempt["previousRemoteUfrag"] as? String ?? "unavailable"
        let local = Self.extractIceUfrag(from: peer?.connection?.localDescription?.sdp) ?? "unavailable"
        let remote = Self.extractIceUfrag(from: peer?.connection?.remoteDescription?.sdp) ?? "unavailable"

        var change: [String: Any] = [
            "restartAttemptId": attempt["restartAttemptId"] as? String ?? UUID().uuidString.lowercased(),
            "previousLocalUfrag": previousLocal,
            "previousRemoteUfrag": previousRemote,
            "localUfrag": local,
            "remoteUfrag": remote,
            "localUfragChanged": previousLocal != local,
            "remoteUfragChanged": previousRemote != remote,
            "callState": callState.value,
            "observedAt": Self.captureTimestamp()
        ]
        if let startedAt = attempt["startedAt"] {
            change["iceRestartStartedAt"] = startedAt
        }

        recordIceRestartEvent(
            message: "ICE restart: media path captured after ICE ufrag change",
            context: change
        )
        var captureUserInfo: [AnyHashable: Any] = [:]
        for (key, value) in change {
            captureUserInfo[key] = value
        }
        NotificationCenter.default.post(
            name: Notification.Name("TelnyxMediaPathCaptureRecorded"),
            object: self,
            userInfo: captureUserInfo
        )

        guard debug && sendWebRTCStatsViaSocket,
              let statsReporter = statsReporter,
              let socket = socket,
              socket.isConnected else {
            return
        }

        let sendCapture: ([[String: Any]]) -> Void = { [weak self] rtpSamples in
            guard let self = self else { return }
            var capture = change
            capture["rtpSamples"] = rtpSamples
            let reportData: [String: Any] = [
                "event": WebRTCStatsEvent.iceUfragChange.rawValue,
                "tag": WebRTCStatsTag.mediaPath.rawValue,
                "connectionId": self.peer?.callLegID ?? "",
                "peerId": self.signalingCallId.uuidString.lowercased(),
                "data": ["iceUfragChange": change],
                MediaPathCaptureSchema.key: capture
            ]
            let message = DebugReportDataMessage(
                reportID: statsReporter.reportId.uuidString.lowercased(),
                reportData: reportData
            )
            guard let encoded = message.encode() else {
                Logger.log.e(message: "[ICE-RESTART] Call:: Media-path capture encoding failed")
                return
            }
            socket.sendMessage(message: encoded)
            Logger.log.i(message: "[ICE-RESTART] Call:: Media-path RTP capture queued for the debug report")
        }

        if let connection = peer?.connection {
            connection.statistics { report in
                sendCapture(Self.rtpMediaPathSamples(from: report))
            }
        } else {
            sendCapture([])
        }
    }

    /// Reduces peer connection statistics to the RTP and transport counters
    /// that describe the media path around an ICE ufrag change.
    private static func rtpMediaPathSamples(from report: RTCStatisticsReport) -> [[String: Any]] {
        var samples: [[String: Any]] = []
        for (_, statistics) in report.statistics {
            let type = statistics.type
            guard type.hasSuffix("-rtp") || type == "media-source" || type == "transport" else { continue }
            var sample: [String: Any] = [:]
            for (key, value) in statistics.values {
                sample[key] = value
            }
            sample["type"] = type
            sample["id"] = statistics.id
            sample["timestamp"] = statistics.timestamp_us / 1000.0
            samples.append(sample)
        }
        return samples.sorted { lhs, rhs in
            (lhs["id"] as? String ?? "") < (rhs["id"] as? String ?? "")
        }
    }
}
