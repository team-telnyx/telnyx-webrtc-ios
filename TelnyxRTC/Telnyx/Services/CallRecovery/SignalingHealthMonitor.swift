import Foundation
import TelnyxWebRTC

/// Decides whether a failed active call restarts ICE or uses reconnect/reattach.
///
/// The monitor owns recovery state and timers, while `Call` owns WebRTC
/// renegotiation and `TxClient` owns reconnect/reattach mechanics.
internal final class SignalingHealthMonitor {
    /// The recovery warnings the JS SDK raises (VSDK-393): media-only recovery is
    /// underway (signaling healthy, ICE restart requested) and socket-level recovery
    /// is being forced. Each carries its JS event fields (`reason`, `source`).
    enum RecoveryWarning {
        case mediaRecoveryRequired(reason: String)
        case signalingRecoveryRequired(reason: String, source: String)

        var reason: String {
            switch self {
            case .mediaRecoveryRequired(let reason): return reason
            case .signalingRecoveryRequired(let reason, _): return reason
            }
        }

        var source: String? {
            switch self {
            case .mediaRecoveryRequired: return nil
            case .signalingRecoveryRequired(_, let source): return source
            }
        }

        /// JS 2264df45 `onPeerFailure` evidence: `ice_failed` / `connection_failed`.
        /// The sustained-disconnection fallback is iOS-only and keeps its own word.
        static func peerFailureEvidence(_ trigger: String) -> String {
            switch trigger {
            case "peer_connection_failed": return "connection_failed"
            case "peer_connection_disconnected": return "connection_disconnected"
            default: return trigger
            }
        }

        /// JS `_triggerIceRestart(callId, mediaReason)` from `onPeerFailure`.
        static func mediaRecovery(trigger: String) -> RecoveryWarning {
            .mediaRecoveryRequired(reason: "Peer connection failure (\(peerFailureEvidence(trigger)))")
        }
    }

    /// Serializes recovery transitions and timer callbacks independently of the
    /// main queue, where CallKit and other UI-facing work may run.
    private let queue = DispatchQueue(label: "com.telnyx.SignalingHealthMonitor")

    private enum RecoveryMode: Equatable {
        case idle
        case probing
        case iceRestarting
        case verifyingMedia
        /// Signaling answered a probe after a cellular radio change; inbound RTP
        /// is watched briefly and ICE restarts only if media actually stalled.
        case watchingMedia
        case reattaching
    }

    private enum SignalingProbePurpose {
        /// Carries the held peer failure, like JS `_pendingMediaRecovery`, so the
        /// ICE restart that follows a healthy probe raises its 36004 warning.
        case mediaRecovery(trigger: String)
        case healthCheck
        case radioChange
    }

    private let iceRestartTimeout: TimeInterval
    private let signalingProbeTimeout: TimeInterval
    private let recentInboundActivityThreshold: TimeInterval
    private let confirmedOutboundActivityThreshold: TimeInterval
    private let staleInboundActivityThreshold: TimeInterval
    private let signalingHealthCheckInterval: TimeInterval
    private let postIceRestartMediaTimeout: TimeInterval
    private let peerDisconnectedRecoveryDelay: TimeInterval
    private let radioChangeMediaWatchWindow: TimeInterval
    private let radioChangeMediaStallThreshold: TimeInterval
    private let isSignalingAvailable: () -> Bool
    private let sendSignalingProbe: () -> String?
    private let startIceRestart: (Call) -> Void
    private let shouldForceRelayForRecovery: (Call, @escaping (Bool) -> Void) -> Void
    private let requestReattach: (Bool) -> Void
    private let onWarning: ((Call, RecoveryWarning) -> Void)?

    private weak var recoveringCall: Call?
    private var recoveryMode: RecoveryMode = .idle
    private var iceRestartTimeoutWorkItem: DispatchWorkItem?
    private var signalingProbeTimeoutWorkItem: DispatchWorkItem?
    private var signalingHealthCheckTimer: DispatchSourceTimer?
    private var mediaVerificationTimeoutWorkItem: DispatchWorkItem?
    private var mediaWatchTimeoutWorkItem: DispatchWorkItem?
    private var peerDisconnectedRecoveryWorkItem: DispatchWorkItem?
    private var pendingSignalingProbeId: String?
    private var pendingSignalingProbePurpose: SignalingProbePurpose?
    /// A real peer/ICE failure that arrived while a signaling probe was pending.
    /// Starting recovery then would race the probe, so the failure is held and
    /// becomes an ICE restart once the probe proves signaling healthy; if the
    /// probe times out, reattach covers it. Mirrors the JS SDK's pending media
    /// recovery.
    private weak var pendingMediaRecoveryCall: Call?
    private var pendingMediaRecoveryTrigger: String?
    private var lastInboundSignalingActivity = Date()
    private var lastConfirmedOutboundActivity = Date()
    private weak var monitoredActiveCall: Call?
    private var shouldEvaluateRelayFallback = false
    private var lastInboundRtpPacketCount: Int?
    private var lastInboundRtpProgressAt: Date?
    private var iceRestartStartedAt: Date?
    private var mediaVerificationStartedAt: Date?

    init(
        iceRestartTimeout: TimeInterval = 15,
        signalingProbeTimeout: TimeInterval = 5,
        recentInboundActivityThreshold: TimeInterval = 3,
        confirmedOutboundActivityThreshold: TimeInterval = 45,
        staleInboundActivityThreshold: TimeInterval = 20,
        signalingHealthCheckInterval: TimeInterval = 3,
        postIceRestartMediaTimeout: TimeInterval = 5,
        peerDisconnectedRecoveryDelay: TimeInterval = 3,
        radioChangeMediaWatchWindow: TimeInterval = 10,
        radioChangeMediaStallThreshold: TimeInterval = 2,
        isSignalingAvailable: @escaping () -> Bool,
        sendSignalingProbe: @escaping () -> String?,
        startIceRestart: @escaping (Call) -> Void,
        shouldForceRelayForRecovery: @escaping (Call, @escaping (Bool) -> Void) -> Void = { _, completion in completion(false) },
        requestReattach: @escaping (Bool) -> Void,
        onWarning: ((Call, RecoveryWarning) -> Void)? = nil
    ) {
        self.iceRestartTimeout = iceRestartTimeout
        self.signalingProbeTimeout = signalingProbeTimeout
        self.recentInboundActivityThreshold = recentInboundActivityThreshold
        self.confirmedOutboundActivityThreshold = confirmedOutboundActivityThreshold
        self.staleInboundActivityThreshold = staleInboundActivityThreshold
        self.signalingHealthCheckInterval = signalingHealthCheckInterval
        self.postIceRestartMediaTimeout = postIceRestartMediaTimeout
        self.peerDisconnectedRecoveryDelay = peerDisconnectedRecoveryDelay
        self.radioChangeMediaWatchWindow = radioChangeMediaWatchWindow
        self.radioChangeMediaStallThreshold = radioChangeMediaStallThreshold
        self.isSignalingAvailable = isSignalingAvailable
        self.sendSignalingProbe = sendSignalingProbe
        self.startIceRestart = startIceRestart
        self.shouldForceRelayForRecovery = shouldForceRelayForRecovery
        self.requestReattach = requestReattach
        self.onWarning = onWarning
    }

    deinit {
        signalingHealthCheckTimer?.setEventHandler {}
        signalingHealthCheckTimer?.cancel()
        peerDisconnectedRecoveryWorkItem?.cancel()
    }

    func networkPathDidChange() {
        executeOnQueue { [weak self] in
            guard let self = self, self.recoveryMode != .reattaching else { return }
            Logger.log.i(message: "[CALL-RECOVERY] Network path changed; using required reconnect/reattach flow")
            self.cancelRecoveryTimeouts()
            self.clearPendingMediaRecovery()
            self.recoveringCall?.setCallReportMediaVerificationSamplingEnabled(false)
            self.recoveringCall = nil
            self.shouldEvaluateRelayFallback = false
            self.recoveryMode = .reattaching
        }
    }

    /// A cellular radio-technology change (e.g. LTE <-> 5G) is a low-confidence
    /// hint: the IP address, socket and media path often survive it. Signaling is
    /// probed first (no answer -> reattach). If it answers, inbound RTP is watched
    /// for a short window and ICE restarts only if media actually stalled.
    ///
    /// Like browser online/offline events in the JS SDK, this may accelerate a
    /// probe but never starts recovery on its own.
    func cellularRadioTechnologyDidChange(for call: Call) {
        executeOnQueue { [weak self] in
            guard let self = self else { return }
            guard call.callState == .ACTIVE || call.callState == .HELD else {
                Logger.log.i(message: "[CALL-RECOVERY] Ignoring cellular radio change; call is \(call.callState.value)")
                return
            }
            guard self.recoveryMode == .idle else {
                Logger.log.i(message: "[CALL-RECOVERY] Ignoring cellular radio change; recovery is already in progress")
                return
            }
            Logger.log.i(message: "[CALL-RECOVERY] Cellular radio changed; probing signaling")
            self.recoveringCall = call
            self.shouldEvaluateRelayFallback = false
            self.startSignalingProbe(for: call, purpose: .radioChange)
        }
    }

    func iceConnectionStateDidChange(_ call: Call, state: RTCIceConnectionState) {
        guard state == .failed else { return }
        executeOnQueue { [weak self] in
            self?.requestRecovery(for: call, trigger: "ice_failed")
        }
    }

    func peerConnectionStateDidChange(_ call: Call, state: RTCPeerConnectionState) {
        executeOnQueue { [weak self] in
            guard let self = self else { return }
            switch state {
            case .failed:
                self.cancelPeerDisconnectedRecovery()
                self.requestRecovery(for: call, trigger: "peer_connection_failed")
            case .disconnected:
                self.startPeerDisconnectedRecoveryDelay(for: call)
            case .connected:
                self.cancelPeerDisconnectedRecovery()
                self.clearDeferredDisconnectionRecovery(for: call)
            default:
                break
            }
        }
    }

    /// Records every inbound signaling frame. A probe is successful only when a
    /// result or error has the exact JSON-RPC id generated for that probe.
    func signalingMessageReceived(_ message: Message) {
        executeOnQueue { [weak self] in
            guard let self = self else { return }
            self.lastInboundSignalingActivity = Date()

            guard message.result != nil || message.serverError != nil else { return }
            self.lastConfirmedOutboundActivity = Date()
            guard self.recoveryMode == .probing,
                  self.pendingSignalingProbeId == message.id,
                  let purpose = self.pendingSignalingProbePurpose else { return }

            Logger.log.i(message: "[CALL-RECOVERY] Signaling health probe succeeded")
            self.cancelSignalingProbeTimeout()
            self.recoveryMode = .idle
            if let call = self.pendingMediaRecoveryCall, call.callState == .ACTIVE {
                let trigger = self.pendingMediaRecoveryTrigger ?? "media failure"
                self.clearPendingMediaRecovery()
                Logger.log.w(message: "[CALL-RECOVERY] Signaling healthy; starting ICE restart for \(trigger) received during the probe")
                self.cancelPeerDisconnectedRecovery()
                self.recoveringCall = call
                self.shouldEvaluateRelayFallback = true
                // JS `_resolveProbe` -> `_triggerIceRestart(pending.reason)`: 36004.
                self.startIceRestartRecovery(for: call, trigger: trigger)
                return
            }
            self.clearPendingMediaRecovery()
            switch purpose {
            case .mediaRecovery(let trigger):
                guard let call = self.recoveringCall else { return }
                // JS `_resolveProbe`: the pending media recovery becomes an ICE
                // restart with its original reason (36004).
                self.startIceRestartRecovery(for: call, trigger: trigger)
            case .healthCheck:
                self.recoveringCall = nil
            case .radioChange:
                guard let call = self.recoveringCall else { return }
                self.startRadioChangeMediaWatch(for: call)
            }
        }
    }

    func iceRestartDidComplete(for call: Call) {
        executeOnQueue { [weak self] in
            guard let self = self, self.recoveryMode == .iceRestarting, self.recoveringCall === call else { return }
            Logger.log.i(message: "[CALL-RECOVERY] ICE restart answer applied")
            self.cancelIceRestartTimeout()

            // An SDP response only proves signaling succeeded. Discard the
            // old transport's RTP baseline so recovery requires packet growth
            // sampled after the answer is applied.
            self.lastInboundRtpPacketCount = nil
            self.lastInboundRtpProgressAt = nil
            self.recoveryMode = .verifyingMedia
            self.mediaVerificationStartedAt = Date()
            call.setCallReportMediaVerificationSamplingEnabled(true)
            self.startMediaVerificationTimeout(for: call)
        }
    }

    func iceRestartRequestDidFail(for call: Call, error: Error) {
        executeOnQueue { [weak self] in
            guard let self = self, self.recoveryMode == .iceRestarting, self.recoveringCall === call else { return }
            Logger.log.e(message: "[CALL-RECOVERY] ICE restart failed: \(error.localizedDescription)")
            self.beginReattach(.signalingRecoveryRequired(
                reason: "ICE restart failed for call \(call.signalingCallId.uuidString.lowercased())",
                source: "peer_failure"))
        }
    }

    func callStateDidChange(_ call: Call) {
        executeOnQueue { [weak self] in
            guard let self = self else { return }

            switch call.callState {
            case .ACTIVE:
                if self.recoveryMode == .reattaching {
                    Logger.log.i(message: "[CALL-RECOVERY] Reattached call is active")
                    self.finishRecovery()
                }
                self.monitoredActiveCall = call
                self.startSignalingHealthChecks()
                self.resetInboundRtpTracking()
            case .HELD:
                if self.monitoredActiveCall === call {
                    self.resetInboundRtpTracking()
                }
            case .DONE, .DROPPED:
                self.cancelPeerDisconnectedRecovery()
                call.setCallReportMediaVerificationSamplingEnabled(false)
                if self.monitoredActiveCall === call {
                    self.stopSignalingHealthChecks()
                    self.monitoredActiveCall = nil
                }
                if self.recoveringCall === call {
                    self.finishRecovery()
                }
            default:
                break
            }
        }
    }

    private func requestRecovery(for call: Call, trigger: String) {
        cancelPeerDisconnectedRecovery()
        guard call.callState == .ACTIVE else {
            Logger.log.i(message: "[CALL-RECOVERY] Ignoring \(trigger); call is \(call.callState.value)")
            return
        }
        if recoveryMode == .probing {
            Logger.log.w(message: "[CALL-RECOVERY] \(trigger) while a signaling probe is pending; recovering once it resolves")
            // A later disconnection must not replace a held failure: reconnecting
            // undoes only a disconnection.
            if pendingMediaRecoveryCall !== call || trigger != Self.peerDisconnectedTrigger {
                pendingMediaRecoveryCall = call
                pendingMediaRecoveryTrigger = trigger
            }
            return
        }
        guard canStartRecovery else {
            Logger.log.i(message: "[CALL-RECOVERY] Ignoring \(trigger); recovery is already in progress")
            return
        }
        // A real peer/ICE failure while watching media after a radio change
        // escalates now instead of waiting for the watch window to end.
        cancelMediaWatchTimeout()

        recoveringCall = call
        shouldEvaluateRelayFallback = true
        if !isSignalingAvailable() {
            Logger.log.w(message: "[CALL-RECOVERY] \(trigger) with signaling unavailable; starting reconnect/reattach")
            let evidence = RecoveryWarning.peerFailureEvidence(trigger)
            beginReattach(.signalingRecoveryRequired(
                reason: "Peer failure detected (\(evidence)) while signaling is unhealthy",
                source: "peer_failure"))
        } else if hasRecentSignalingActivity() {
            Logger.log.w(message: "[CALL-RECOVERY] \(trigger) with signaling available; starting ICE restart")
            startIceRestartRecovery(for: call, trigger: trigger)
        } else {
            Logger.log.w(message: "[CALL-RECOVERY] \(trigger) with stale signaling; probing before ICE restart")
            startSignalingProbe(for: call, purpose: .mediaRecovery(trigger: trigger))
        }
    }

    /// Watching media after a radio change is not recovery in progress: a real
    /// failure must still be able to start recovery.
    private var canStartRecovery: Bool {
        recoveryMode == .idle || recoveryMode == .watchingMedia
    }

    private func startRadioChangeMediaWatch(for call: Call) {
        guard call.callState == .ACTIVE, monitoredActiveCall === call else {
            Logger.log.i(message: "[CALL-RECOVERY] Signaling healthy after cellular radio change; no active media to watch")
            finishRecovery()
            return
        }
        Logger.log.i(message: "[CALL-RECOVERY] Signaling healthy after cellular radio change; watching inbound RTP for \(radioChangeMediaWatchWindow)s")
        recoveryMode = .watchingMedia
        // Require samples taken after the change; the pre-change count says nothing.
        lastInboundRtpPacketCount = nil
        lastInboundRtpProgressAt = nil
        call.setCallReportMediaVerificationSamplingEnabled(true)
        startMediaWatchTimeout(for: call)
    }

    private func evaluateRadioChangeMediaStall(for call: Call, now: Date) {
        guard recoveryMode == .watchingMedia,
              recoveringCall === call,
              let lastProgress = lastInboundRtpProgressAt else { return }
        let stalledFor = now.timeIntervalSince(lastProgress)
        guard stalledFor >= radioChangeMediaStallThreshold else { return }
        Logger.log.w(message: "[CALL-RECOVERY] Inbound RTP stalled for \(String(format: "%.1f", stalledFor))s after cellular radio change; starting ICE restart")
        cancelMediaWatchTimeout()
        // The probe just proved signaling healthy, so restart ICE directly.
        shouldEvaluateRelayFallback = true
        // Closest JS path: `onNoRtp('inbound')` with healthy signaling (36004).
        emit(call, .mediaRecoveryRequired(reason: "No RTP inbound while media should be active"))
        startIceRestartRecovery(for: call)
    }

    private func startMediaWatchTimeout(for call: Call) {
        cancelMediaWatchTimeout()
        let workItem = DispatchWorkItem { [weak self, weak call] in
            guard let self = self,
                  let call = call,
                  self.recoveryMode == .watchingMedia,
                  self.recoveringCall === call else { return }
            // Also reached when no RTP samples arrived (call reports disabled):
            // without evidence of a stall, do nothing.
            Logger.log.i(message: "[CALL-RECOVERY] No inbound RTP stall within \(self.radioChangeMediaWatchWindow)s of cellular radio change; no recovery needed")
            self.finishRecovery()
        }
        mediaWatchTimeoutWorkItem = workItem
        queue.asyncAfter(deadline: .now() + radioChangeMediaWatchWindow, execute: workItem)
    }

    private func cancelMediaWatchTimeout() {
        mediaWatchTimeoutWorkItem?.cancel()
        mediaWatchTimeoutWorkItem = nil
    }

    private func hasRecentSignalingActivity() -> Bool {
        let now = Date()
        return now.timeIntervalSince(lastInboundSignalingActivity) <= recentInboundActivityThreshold
            && now.timeIntervalSince(lastConfirmedOutboundActivity) <= confirmedOutboundActivityThreshold
    }

    private func startIceRestartRecovery(for call: Call, trigger: String? = nil) {
        recoveryMode = .iceRestarting
        iceRestartStartedAt = Date()
        startIceRestartTimeout(for: call)
        // JS parity (VSDK-393): media-only recovery underway (signaling healthy,
        // ICE restart requested), whether signaling was fresh or a probe proved it.
        if let trigger = trigger {
            emit(call, .mediaRecovery(trigger: trigger))
        }
        startIceRestart(call)
    }

    private func startSignalingProbe(for call: Call, purpose: SignalingProbePurpose) {
        guard let probeId = sendSignalingProbe() else {
            Logger.log.e(message: "[CALL-RECOVERY] Unable to send signaling health probe")
            beginReattach(.signalingRecoveryRequired(
                reason: "Signaling health probe could not be sent", source: "probe"))
            return
        }

        cancelSignalingProbeTimeout()
        recoveryMode = .probing
        pendingSignalingProbeId = probeId
        pendingSignalingProbePurpose = purpose
        let workItem = DispatchWorkItem { [weak self, weak call] in
            guard let self = self,
                  let call = call,
                  self.recoveryMode == .probing,
                  self.recoveringCall === call else { return }
            Logger.log.e(message: "[CALL-RECOVERY] Signaling health probe timed out after \(self.signalingProbeTimeout)s")
            self.beginReattach(self.probeTimeoutWarning())
        }
        signalingProbeTimeoutWorkItem = workItem
        queue.asyncAfter(deadline: .now() + signalingProbeTimeout, execute: workItem)
    }

    private func startSignalingHealthChecks() {
        guard signalingHealthCheckTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + signalingHealthCheckInterval, repeating: signalingHealthCheckInterval)
        timer.setEventHandler { [weak self] in
            self?.checkSignalingHealth()
        }
        signalingHealthCheckTimer = timer
        timer.resume()
    }

    private func stopSignalingHealthChecks() {
        signalingHealthCheckTimer?.setEventHandler {}
        signalingHealthCheckTimer?.cancel()
        signalingHealthCheckTimer = nil
    }

    private func startPeerDisconnectedRecoveryDelay(for call: Call) {
        // Armed while a probe is pending too: when it fires, requestRecovery
        // holds the failure until the probe resolves.
        guard canStartRecovery || recoveryMode == .probing else { return }
        cancelPeerDisconnectedRecovery()
        let workItem = DispatchWorkItem { [weak self, weak call] in
            guard let self = self,
                  let call = call,
                  self.canStartRecovery || self.recoveryMode == .probing,
                  call.callState == .ACTIVE else { return }
            Logger.log.w(message: "[CALL-RECOVERY] Peer remained disconnected for \(self.peerDisconnectedRecoveryDelay)s; starting recovery")
            self.requestRecovery(for: call, trigger: Self.peerDisconnectedTrigger)
        }
        peerDisconnectedRecoveryWorkItem = workItem
        queue.asyncAfter(deadline: .now() + peerDisconnectedRecoveryDelay, execute: workItem)
    }

    private func cancelPeerDisconnectedRecovery() {
        peerDisconnectedRecoveryWorkItem?.cancel()
        peerDisconnectedRecoveryWorkItem = nil
    }

    private func resetInboundRtpTracking() {
        lastInboundRtpPacketCount = nil
        lastInboundRtpProgressAt = Date()
        iceRestartStartedAt = nil
        mediaVerificationStartedAt = nil
    }

    /// Receives the inbound packet counter from the call-report collector's
    /// existing WebRTC sample. This intentionally does not request a second
    /// full stats report solely for media health.
    func inboundRtpSampleReceived(_ packetsReceived: Int, for call: Call) {
        executeOnQueue { [weak self] in
            self?.recordInboundRtpPackets(packetsReceived, for: call)
        }
    }

    private func recordInboundRtpPackets(_ packetsReceived: Int, for call: Call) {
        guard monitoredActiveCall === call, call.callState == .ACTIVE else { return }

        let now = Date()
        let previousPacketCount = lastInboundRtpPacketCount
        lastInboundRtpPacketCount = packetsReceived

        guard let previousPacketCount = previousPacketCount else {
            lastInboundRtpProgressAt = now
            return
        }

        guard packetsReceived > previousPacketCount else {
            evaluateRadioChangeMediaStall(for: call, now: now)
            return
        }

        lastInboundRtpProgressAt = now
        if recoveryMode == .verifyingMedia,
           let verificationStartedAt = mediaVerificationStartedAt,
           now >= verificationStartedAt {
            Logger.log.i(message: "[CALL-RECOVERY] Inbound RTP resumed after ICE restart")
            finishRecovery()
        }
    }

    private func checkSignalingHealth() {
        guard recoveryMode == .idle,
              let call = monitoredActiveCall,
              call.callState == .ACTIVE else { return }

        guard isSignalingAvailable() else {
            Logger.log.w(message: "[CALL-RECOVERY] Signaling socket is unavailable during an active call")
            recoveringCall = call
            shouldEvaluateRelayFallback = false
            // JS `_check()` returns while the socket is down and raises no
            // warning; the socket's own close/reconnect path reports it.
            beginReattach(nil)
            return
        }

        let now = Date()
        let inboundIsStale = now.timeIntervalSince(lastInboundSignalingActivity) >= staleInboundActivityThreshold
        let outboundIsStale = now.timeIntervalSince(lastConfirmedOutboundActivity) >= confirmedOutboundActivityThreshold
        guard inboundIsStale || outboundIsStale else { return }

        Logger.log.w(message: "[CALL-RECOVERY] Signaling activity is stale during an active call; probing")
        recoveringCall = call
        shouldEvaluateRelayFallback = false
        startSignalingProbe(for: call, purpose: .healthCheck)
    }

    /// Reports a recovery warning for the given call, when a hook is wired. Telemetry
    /// never blocks or throws; the callback receives the call it belongs to.
    private func emit(_ call: Call?, _ warning: RecoveryWarning) {
        guard let call = call else { return }
        onWarning?(call, warning)
    }

    private func startIceRestartTimeout(for call: Call) {
        cancelIceRestartTimeout()
        let workItem = DispatchWorkItem { [weak self, weak call] in
            guard let self = self,
                  let call = call,
                  self.recoveryMode == .iceRestarting,
                  self.recoveringCall === call else { return }
            Logger.log.e(message: "[CALL-RECOVERY] ICE restart timed out after \(self.iceRestartTimeout)s")
            // JS: the ICE restart modify times out as a critical request.
            let timeoutMs = Int((self.iceRestartTimeout * 1000).rounded())
            self.beginReattach(.signalingRecoveryRequired(
                reason: "Critical signaling request timed out (method=telnyx_rtc.modify, timeout=\(timeoutMs)ms)",
                source: "request"))
        }
        iceRestartTimeoutWorkItem = workItem
        queue.asyncAfter(deadline: .now() + iceRestartTimeout, execute: workItem)
    }

    private func startMediaVerificationTimeout(for call: Call) {
        cancelMediaVerificationTimeout()
        let workItem = DispatchWorkItem { [weak self, weak call] in
            guard let self = self,
                  let call = call,
                  self.recoveryMode == .verifyingMedia,
                  self.recoveringCall === call else { return }
            Logger.log.e(message: "[CALL-RECOVERY] ICE restart did not restore inbound RTP after \(self.postIceRestartMediaTimeout)s; reattaching")
            let timeoutMs = Int((self.postIceRestartMediaTimeout * 1000).rounded())
            self.beginReattach(.signalingRecoveryRequired(
                reason: "No RTP inbound \(timeoutMs)ms after ICE restart", source: "no_rtp"))
        }
        mediaVerificationTimeoutWorkItem = workItem
        queue.asyncAfter(deadline: .now() + postIceRestartMediaTimeout, execute: workItem)
    }

    /// JS `_check()` probe-timeout reasons: which direction went stale.
    private func probeTimeoutWarning() -> RecoveryWarning {
        let inboundIsStale = Date().timeIntervalSince(lastInboundSignalingActivity) >= staleInboundActivityThreshold
        return .signalingRecoveryRequired(
            reason: inboundIsStale
                ? "Signaling health probe timed out: no inbound WS activity after probe"
                : "Signaling health probe timed out: inbound WS activity is flowing but no outbound request is being answered",
            source: "probe")
    }

    /// JS parity (VSDK-393, `_triggerSignalingRecovery`): signaling is unhealthy and
    /// socket-level recovery is being forced. `warning` carries the JS reason text and
    /// source (`probe`, `request`, `peer_failure`, `no_rtp`); nil raises none.
    private func beginReattach(_ warning: RecoveryWarning?) {
        if let warning = warning {
            emit(recoveringCall, warning)
        }
        recoveringCall?.setCallReportMediaVerificationSamplingEnabled(false)
        cancelRecoveryTimeouts()
        // Reattach replaces the media path, superseding any held failure.
        clearPendingMediaRecovery()
        recoveryMode = .reattaching
        guard shouldEvaluateRelayFallback, let call = recoveringCall else {
            requestReattach(false)
            return
        }

        shouldEvaluateRelayFallback = false
        shouldForceRelayForRecovery(call) { [weak self] shouldForceRelay in
            self?.executeOnQueue { [weak self] in
                guard let self = self, self.recoveryMode == .reattaching else { return }
                if shouldForceRelay {
                    Logger.log.w(message: "[CALL-RECOVERY] Failed VPN direct path; forcing relay for replacement call")
                }
                self.requestReattach(shouldForceRelay)
            }
        }
    }

    private func clearPendingMediaRecovery() {
        pendingMediaRecoveryCall = nil
        pendingMediaRecoveryTrigger = nil
    }

    private static let peerDisconnectedTrigger = "peer_connection_disconnected"

    /// The disconnection fallback can fire while a probe is pending, which holds
    /// it as a pending recovery. If the peer then reconnects, that recovery is
    /// moot: restarting ICE would only disrupt a healed call. A held peer/ICE
    /// failure is kept.
    private func clearDeferredDisconnectionRecovery(for call: Call) {
        guard pendingMediaRecoveryCall === call,
              pendingMediaRecoveryTrigger == Self.peerDisconnectedTrigger else { return }
        Logger.log.i(message: "[CALL-RECOVERY] Peer reconnected before the signaling probe resolved; dropping deferred disconnection recovery")
        clearPendingMediaRecovery()
    }

    private func finishRecovery() {
        recoveringCall?.setCallReportMediaVerificationSamplingEnabled(false)
        cancelRecoveryTimeouts()
        clearPendingMediaRecovery()
        recoveringCall = nil
        shouldEvaluateRelayFallback = false
        recoveryMode = .idle
        iceRestartStartedAt = nil
        mediaVerificationStartedAt = nil
    }

    private func cancelRecoveryTimeouts() {
        cancelIceRestartTimeout()
        cancelSignalingProbeTimeout()
        cancelMediaVerificationTimeout()
        cancelMediaWatchTimeout()
    }

    private func cancelIceRestartTimeout() {
        iceRestartTimeoutWorkItem?.cancel()
        iceRestartTimeoutWorkItem = nil
    }

    private func cancelSignalingProbeTimeout() {
        signalingProbeTimeoutWorkItem?.cancel()
        signalingProbeTimeoutWorkItem = nil
        pendingSignalingProbeId = nil
        pendingSignalingProbePurpose = nil
    }

    private func cancelMediaVerificationTimeout() {
        mediaVerificationTimeoutWorkItem?.cancel()
        mediaVerificationTimeoutWorkItem = nil
    }

    private func executeOnQueue(_ block: @escaping () -> Void) {
        queue.async(execute: block)
    }
}
