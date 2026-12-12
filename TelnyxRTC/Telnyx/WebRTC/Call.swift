//
//  Call.swift
//  TelnyxRTC
//
//  Created by Guillermo Battistel on 03/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import Foundation
import TelnyxWebRTC
import AVFoundation


/// Data class to hold detailed reasons for call termination.
public struct CallTerminationReason {
    /// General cause description (e.g., "CALL_REJECTED").
    public let cause: String?
    /// Numerical code for the cause (e.g., 21).
    public let causeCode: Int?
    /// SIP response code (e.g., 403).
    public let sipCode: Int?
    /// SIP reason phrase (e.g., "Dialed number is not included in whitelisted countries").
    public let sipReason: String?
    /// SIP Call-ID associated with the terminated call, when provided by the signaling server.
    public let sipCallId: String?
    
    public init(cause: String? = nil, causeCode: Int? = nil, sipCode: Int? = nil, sipReason: String? = nil, sipCallId: String? = nil) {
        self.cause = cause
        self.causeCode = causeCode
        self.sipCode = sipCode
        self.sipReason = sipReason
        self.sipCallId = sipCallId
    }
}

/// The microphone permission boundary behind the V2 `media_permission` record.
/// Tests inject both the probe and the request so the answer is deterministic.
internal enum CallMicrophonePermission {
    private static let lock = NSLock()
    private static var probeOverride: AVAudioSession.RecordPermission?
    private static var requestOverride: ((_ completion: @escaping (Bool) -> Void) -> Void)?

    static func probe() -> AVAudioSession.RecordPermission {
        lock.lock(); defer { lock.unlock() }
        return probeOverride ?? AVAudioSession.sharedInstance().recordPermission
    }

    /// Runs the system permission request (or the test override). Always schedules
    /// the completion exactly once.
    @discardableResult
    static func request(_ completion: @escaping (Bool) -> Void) -> Bool {
        lock.lock()
        let override = requestOverride
        lock.unlock()
        if let override { override(completion); return true }
        let work = {
            if #available(iOS 17.0, *) {
                AVAudioApplication.requestRecordPermission(completionHandler: completion)
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission(completion)
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
        return true
    }

    #if DEBUG
    /// Test-only probes: a nil probe restores the live AVAudioSession state.
    internal static func setTestingProbe(_ permission: AVAudioSession.RecordPermission?) {
        lock.lock(); defer { lock.unlock() }
        probeOverride = permission
    }

    internal static func setTestingRequest(_ block: ((_ completion: @escaping (Bool) -> Void) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        requestOverride = block
    }
    #endif
}

/// `CallState` represents the state of the call
public enum CallState: Equatable {
    /// New call has been created in the client.
    case NEW
    /// The outbound call is being sent to the server.
    case CONNECTING
    /// Call is pending to be answered. Someone is attempting to call you.
    case RINGING
    /// Call is active when two clients are fully connected.
    case ACTIVE
    /// Call has been held.
    case HELD
    /// Call has ended.
    case DONE(reason: CallTerminationReason? = nil)
    /// The active call is being recovered. Usually after a network switch or bad network
    case RECONNECTING(reason: Reason)
    /// The active call is dropped. Usually when the network is lost.
    case DROPPED(reason: Reason)

    /// Enum to represent reasons for reconnection or call drop.
    public enum Reason: String {
        case networkSwitch = "Network switched"
        case networkLost = "Network lost"
        case serverError = "Server error"
    }

    /// Helper function to get the reason for the state (if applicable).
    public func getReason() -> String? {
        switch self {
        case let .RECONNECTING(reason), let .DROPPED(reason):
            return reason.rawValue
        case let .DONE(terminationReason):
            return terminationReason?.cause
        default:
            return nil
        }
    }
    
    public static func == (lhs: CallState, rhs: CallState) -> Bool {
        switch (lhs, rhs) {
        case (.NEW, .NEW), (.CONNECTING, .CONNECTING), (.RINGING, .RINGING),
             (.ACTIVE, .ACTIVE), (.HELD, .HELD):
            return true
        case let (.DONE(lhsReason), .DONE(rhsReason)):
            // Consider DONE states equal regardless of reason for basic equality checks
            return true
        case let (.RECONNECTING(lhsReason), .RECONNECTING(rhsReason)):
            return lhsReason == rhsReason
        case let (.DROPPED(lhsReason), .DROPPED(rhsReason)):
            return lhsReason == rhsReason
        default:
            return false
        }
    }
}

public extension CallState {
    /// Returns true if the call is considered active (ACTIVE or HELD states)
    var isConsideredActive: Bool {
        switch self {
        case .ACTIVE, .HELD:
            return true
        default:
            return false
        }
    }
    
    /// Returns the string representation of the enum case.
    var value: String {
        switch self {
        case .NEW:
            return "NEW"
        case .CONNECTING:
            return "CONNECTING"
        case .RINGING:
            return "RINGING"
        case .ACTIVE:
            return "ACTIVE"
        case .HELD:
            return "HELD"
        case .DONE(_):
            return "DONE"
        case .RECONNECTING:
            return "RECONNECTING"
        case .DROPPED:
            return "DROPPED"
        }
    }
}

enum CallDirection : String {
    case INBOUND = "inbound"
    case OUTBOUND = "outbound"
    case ATTACH = "attach"
}

enum SoundFileType : String {
    case RINGTONE = "ringtone"
    case RINGBACK = "ringback"
}


protocol CallProtocol: AnyObject {
    func callStateUpdated(call: Call)
    func callIceConnectionStateUpdated(call: Call, state: RTCIceConnectionState)
    func callPeerConnectionStateUpdated(call: Call, state: RTCPeerConnectionState)
    func callIceRestartCompleted(call: Call)
    func callIceRestartFailed(call: Call, error: Error)
}

extension CallProtocol {
    func callIceConnectionStateUpdated(call: Call, state: RTCIceConnectionState) {}
    func callPeerConnectionStateUpdated(call: Call, state: RTCPeerConnectionState) {}
    func callIceRestartCompleted(call: Call) {}
    func callIceRestartFailed(call: Call, error: Error) {}
}


/// A Call represents an audio or video communication session between two endpoints: WebRTC Clients, SIP clients, or phone numbers.
/// The Call object manages the entire lifecycle of a call, from initiation to termination, handling both outbound and inbound calls.
///
/// A Call object is created in two scenarios:
/// 1. When you initiate a new outbound call using TxClient's newCall method
/// 2. When you receive an inbound call through the TxClientDelegate's onIncomingCall callback
///
/// ## Key Features
/// - Audio and video call support
/// - Call state management (NEW, CONNECTING, RINGING, ACTIVE, HELD, DONE)
/// - Mute/unmute functionality
/// - DTMF tone sending
/// - Custom headers support for both INVITE and ANSWER messages
/// - Call statistics reporting when debug mode is enabled
///
/// ## Examples
/// ### Creating an Outbound Call:
/// ```swift
///    // Initialize the client
///    self.telnyxClient = TxClient()
///    self.telnyxClient?.delegate = self
///
///    // Connect the client (see TxClient documentation for connection options)
///    self.telnyxClient?.connect(....)
///
///    // Create and initiate a call
///    self.currentCall = try self.telnyxClient?.newCall(
///        callerName: "John Doe",           // The name to display for the caller
///        callerNumber: "155531234567",     // The caller's phone number
///        destinationNumber: "18004377950", // The target phone number or SIP URI
///        callId: UUID.init(),              // Unique identifier for the call
///        clientState: nil,                 // Optional client state information
///        customHeaders: [:]                // Optional custom SIP headers
///    )
/// ```
///
/// ### Handling an Incoming Call:
/// ```swift
/// class CallHandler: TxClientDelegate {
///     var activeCall: Call?
///
///     func initTelnyxClient() {
///         let client = TxClient()
///         client.delegate = self
///         client.connect(....)
///     }
///
///     func onIncomingCall(call: Call) {
///         // Store the call reference
///         self.activeCall = call
///
///         // Option 1: Auto-answer the call
///         call.answer()
///
///         // Option 2: Answer with custom headers
///         call.answer(customHeaders: ["X-Custom-Header": "Value"])
///
///         // Option 3: Reject the call
///         // call.hangup()
///     }
/// }
internal enum CallRequestOrigin {
    /// A request made directly on the call through the public SDK API.
    case sdkApi
    /// A request forwarded from the CallKit bridge (already reported there).
    case callkitBridge
    /// A teardown hangup driven by connection lifecycle, not a requested action.
    case connectionTeardown
}

public class Call: ScopedSDKLogSource {
    internal func recordSDKLog(level: LogLevel, message: String) {
        callReportV2Call?.recordLog(level: level, message: message)
    }

    private let answerStateLock = NSLock()
    private var isAnswerInProgress = false

    var direction: CallDirection = .OUTBOUND
    var peer: Peer?
    private var callReportV2Call: CallReportV2Call?
    /// Internal, telemetry-only view of this call's existing V2 capture, used to
    /// attribute observations to the call they genuinely belong to. It exposes the
    /// reporter this call already owns; it never creates, selects, or mutates another
    /// call, and it is nil when the call has no live V2 capture.
    internal var nativePushCallTarget: CallReportV2Call? { callReportV2Call }
    /// Internal, telemetry-only view of this call's existing V2 capture for the
    /// signaling-recovery warnings the health monitor raises about this call.
    internal var recoveryWarningTarget: CallReportV2Call? { callReportV2Call }

    /// Records the outbound invite's JSON-RPC reply on this call's V2 capture
    /// (requesting -> trying). Called by TxClient once the reply's id matches `pendingInviteId`.
    internal func recordInviteReply() {
        // A reply that lands after the call ended must not move its report back to trying.
        guard !didTerminalize else { return }
        callReportV2Call?.inviteReply(peer: self.peer?.connection)
    }

    /// Test access to the per-call V2 capture so unit tests can assert that a push-pending
    /// call reaches the terminal flush exactly once.
    #if DEBUG
    internal var v2CallForTesting: CallReportV2Call? { callReportV2Call }
    #endif
    /// Pure classification for the sdk_api hangup verb: a pre-active hangup is a
    /// `decline` only when this call is INBOUND; an outbound early hangup is an
    /// `end` (cancel), never inferred from state alone.
    static func sdkApiHangupActionVerb(direction: CallDirection, callState: CallState) -> String {
        if direction == .INBOUND {
            switch callState {
            case .NEW, .RINGING, .CONNECTING:
                return "decline"
            default:
                return "end"
            }
        }
        return "end"
    }
    /// Emits the typed `call_action` for a request made directly on this call by the
    /// integration through the public SDK API (observation_source `sdk_entry`, the
    /// proto ObservationSource for SDK entry points; interaction_source `sdk_api`). It is
    /// attributed to this call's own V2 capture and never to another call, and the
    /// existing lease/stale-drop rules inside the owner apply unchanged.
    private func reportSdkApiCallAction(_ action: String) {
        guard let capture = nativePushCallTarget else { return }
        capture.nativePushEvent("call_action", payload: Call.sdkApiCallActionPayload(action))
    }
    /// The SDK-API `call_action` payload. An observation_source outside the proto enum
    /// (`sdk_api` is an interaction source, not an observation source) fails the typed
    /// encode and the proxy drops the record after it took a sequence number.
    static func sdkApiCallActionPayload(_ action: String) -> [String: Any] {
        NativeV2PushPayloads.callAction(action: action, observationSource: "sdk_entry", interactionSource: "sdk_api",
                                        observationId: NativeV2PushObservation.newObservationId())
    }
    weak var socket: Socket?
    weak var delegate: CallProtocol?
    var iceServers: [RTCIceServer]

    var remoteSdp: String?
    var callOptions: TxCallOptions?
    
    var statsReporter: WebRTCStatsReporter?
    var callReportCollector: TelnyxCallReportCollector?
    /// Records call-establishment milestones and adds the `[CallTimings]` block to the call report.
    private(set) var timingRecorder: TelnyxCallTimingRecorder?
    var onInboundRtpSample: ((Call, Int) -> Void)?
    
    /// Flag to track if we're currently performing ICE restart
    internal var iceRestartDiagnosticAttempt: IceRestartDiagnosticAttempt?
    internal var isIceRestarting: Bool = false
    
    /// Flag to track if we need to reset audio after ICE restart
    internal var shouldResetAudioAfterIceRestart: Bool = false
    
    /// Speaker state saved at the time of network change (before iOS can change audio route)
    private var speakerStateAtNetworkChange: Bool? = nil
    
    /// Previous ICE connection state for monitoring transitions
    private var previousIceConnectionState: RTCIceConnectionState = .new

    /// Previous overall peer connection state for recovery monitoring.
    private var previousPeerConnectionState: RTCPeerConnectionState = .new

    /// Previous connection state used only to mirror the Web SDK call-report log.
    private var previousPeerConnectionStateForCallReport = "new"

    /// Flag to track if ICE connection has been successfully established at least once
    private var hasBeenConnectedBefore: Bool = false

    /// RTT monitoring variables
    private var isRttMonitoringActive: Bool = false
    private var lastAudioResetTime: Date = Date.distantPast
    private var rttResetTimer: Timer?
    private var currentRttMs: Double = 0.0
    
    /// Callback for real-time call quality metrics
    /// This is triggered whenever new WebRTC statistics are available
    public var onCallQualityChange: ((CallQualityMetrics) -> Void)?

    /// Custom headers received from the WebRTC INVITE message.
    /// These headers are passed during call initiation and can contain application-specific information.
    /// Format should be ["X-Header-Name": "Value"] where header names must start with "X-".
    public internal(set) var inviteCustomHeaders: [String:String]?
    
    /// Custom headers received from the WebRTC ANSWER message.
    /// These headers are passed during call acceptance and can contain application-specific information.
    /// Format should be ["X-Header-Name": "Value"] where header names must start with "X-".
    public internal(set) var answerCustomHeaders: [String:String]?
    
    /// The unique session identifier for the current WebRTC connection.
    /// This ID is established during client connection and remains constant for the session duration.
    public internal(set) var sessionId: String?
    
    /// The unique Telnyx session identifier for this call.
    /// This ID can be used to track the call in Telnyx's systems and logs.
    public internal(set) var telnyxSessionId: UUID? {
        didSet { callReportV2Call?.bind(legId: nil, sessionId: telnyxSessionId?.uuidString.lowercased()) }
    }
    
    /// The unique Telnyx leg identifier for this call.
    /// A call can have multiple legs (e.g., in call transfers). This ID identifies this specific leg.
    public internal(set) var telnyxLegId: UUID? {
        didSet { callReportV2Call?.bind(legId: telnyxLegId?.uuidString.lowercased(), sessionId: nil) }
    }
    
    /// The unique Telnyx Call Control identifier for this call.
    /// This ID is used for outbound call flows (parked & bridged scenarios) and can be used
    /// to interact with the Telnyx Call Control API. The format is typically `"v3:<unique_id>"`.
    /// This field may be `nil` for older backend versions or certain call flows.
    public internal(set) var telnyxCallControlId: String?
    
    /// Enables WebRTC statistics reporting for debugging purposes.
    /// When true, the SDK will collect and send WebRTC statistics to Telnyx servers.
    /// This is useful for troubleshooting call quality issues.
    public internal(set) var debug: Bool = false
    
    /// Enables CallQuality Metrics for Call
    public internal(set) var enableQualityMetrics: Bool = false
    
    /// Controls whether the SDK should send WebRTC statistics via socket to Telnyx servers.
    /// When enabled, collected WebRTC stats will be sent to Telnyx servers for monitoring and debugging.
    /// This is independent of stats collection - stats can be collected without being sent via socket.
    public internal(set) var sendWebRTCStatsViaSocket: Bool = false
    
    /// Controls whether the SDK should use trickle ICE for WebRTC signaling.
    /// When enabled, ICE candidates are sent individually as they are discovered,
    /// rather than waiting for all candidates to be gathered before sending the offer/answer.
    public internal(set) var useTrickleIce: Bool = false
    
    /// Controls whether the SDK should force TURN relay for peer connections.
    /// When enabled, the SDK will only use TURN relay candidates for ICE gathering,
    /// which prevents the "local network access" permission popup from appearing.
    public internal(set) var forceRelayCandidate: Bool = false
    
    /// Enable automatic call quality reporting to voice-sdk-proxy.
    /// When enabled, WebRTC stats are collected periodically during calls
    /// and posted to the voice-sdk-proxy /call_report endpoint when the call ends.
    public internal(set) var enableCallReports: Bool = true
    
    /// Interval in seconds for collecting call statistics.
    /// Stats are aggregated over each interval and stored locally until call end.
    public internal(set) var callReportInterval: TimeInterval = 5.0
    
    /// Minimum log level to capture for call reports ("debug", "info", "warn", "error").
    public internal(set) var callReportLogLevel: String = "debug"
    
    /// Maximum number of log entries to buffer per call.
    public internal(set) var callReportMaxLogEntries: Int = 1000
    public internal(set) var enableMissedCallNotifications: Bool = false

    /// Opt-in flag for push-when-active multi-device flows. When `true` and a
    /// non-empty `pushDeviceToken` is configured, the SDK includes the token in
    /// the `telnyx_rtc.answer` payload as `answered_device_token`. The flag and
    /// token are propagated from `TxConfig` at construction time so the public
    /// `call.answer()` API stays unchanged.
    public internal(set) var pushWhenActive: Bool = false

    /// The PushKit VoIP token captured from `TxConfig(pushDeviceToken:)`. Used
    /// internally to populate `answered_device_token` on `telnyx_rtc.answer`
    /// when `pushWhenActive` is enabled. Never sent when nil or empty.
    public internal(set) var pushDeviceToken: String? = nil


    // MARK: - Properties
    /// Contains essential information about the current call including:
    /// - callId: Unique identifier for this call
    /// - callerName: Display name of the caller
    /// - callerNumber: Phone number or SIP URI of the caller
    /// See `TxCallInfo` for complete details.
    public var callInfo: TxCallInfo?

    /// The call ID used for signaling (verto messages over the socket).
    /// When a push notification arrives, the app-facing callId (from push metadata)
    /// may differ from the socket callID (from the INVITE). This property holds the
    /// socket callID so signaling messages use the correct value while the app sees
    /// the push callId via `callInfo.callId`.
    internal var signalingCallId: UUID

    /// Returns a `TxCallInfo` that uses `signalingCallId` instead of the app-facing callId.
    /// Used when building verto messages that must carry the socket callID.
    internal var signalingCallInfo: TxCallInfo {
        var info = TxCallInfo(callId: signalingCallId)
        info.callerName = callInfo?.callerName
        info.callerNumber = callInfo?.callerNumber
        return info
    }

    /// Prevents a locally ended call from being restored by a later ATTACH.
    internal var endedLocally: Bool = false

    /// Guards the terminalization so every end path finishes the V2 report exactly once.
    private var didTerminalize: Bool = false

    /// The id of the last outbound INVITE sent for this call. The server's JSON-RPC
    /// reply carries it and moves the report's call_state to trying (JS: invite reply
    /// while Requesting → Trying).
    internal var pendingInviteId: String? = nil

    /// The current state of the call. Possible values:
    /// - NEW: Call object created but not yet initiated
    /// - CONNECTING: Outbound call is being established
    /// - RINGING: Incoming call waiting to be answered
    /// - ACTIVE: Call is connected and media is flowing
    /// - HELD: Call is temporarily suspended
    /// - DONE: Call has ended
    ///
    /// The state changes are notified through the `CallProtocol` delegate.
    public var callState: CallState = .NEW
    
    /// Indicates whether the local audio is currently muted.
    /// - Returns: `true` if the call is muted (audio track disabled)
    /// - Returns: `false` if the call is not muted (audio track enabled)
    ///
    /// Use `muteAudio()` and `unmuteAudio()` to change the mute state.
    public var isMuted: Bool {
        return !(peer?.isAudioTrackEnabled ?? false)
    }
    
    /// The local media stream containing audio and/or video tracks being sent to the remote party.
    /// This stream represents the media captured from the local device (microphone, camera).
    /// Can be used for audio visualization, local video preview, or other media processing.
    ///
    /// ## Examples
    /// ```swift
    /// // Access local audio tracks for visualization
    /// if let localStream = call.localStream {
    ///     let audioTracks = localStream.audioTracks
    ///     // Use audio tracks for waveform visualization
    /// }
    /// ```
    public var localStream: RTCMediaStream? {
        return peer?.localStream
    }
    
    /// The remote media stream containing audio and/or video tracks received from the remote party.
    /// This stream represents the media being received from the other participant in the call.
    /// Can be used for audio visualization, remote video display, or other media processing.
    ///
    /// ## Examples
    /// ```swift
    /// // Access remote audio tracks for visualization
    /// if let remoteStream = call.remoteStream {
    ///     let audioTracks = remoteStream.audioTracks
    ///     // Use audio tracks for waveform visualization
    /// }
    /// ```
    public var remoteStream: RTCMediaStream? {
        return peer?.remoteStream
    }

    private var ringTonePlayer: AVAudioPlayer?
    private var ringbackPlayer: AVAudioPlayer?
    
    

    // MARK: - Initializers
    /// Constructor for incoming calls
    init(callId: UUID,
         signalingCallId: UUID? = nil,
         remoteSdp: String,
         sessionId: String,
         socket: Socket,
         delegate: CallProtocol,
         telnyxSessionId: UUID? = nil,
         telnyxLegId: UUID? = nil,
         ringtone: String? = nil,
         ringbackTone: String? = nil,
         iceServers: [RTCIceServer],
         isAttach: Bool = false,
         isOutbound: Bool = false,
         debug: Bool = false,
         forceRelayCandidate: Bool = false,
         enableQualityMetrics: Bool = false,
         sendWebRTCStatsViaSocket: Bool = false,
         useTrickleIce: Bool = false,
         enableMissedCallNotifications: Bool = false,
         enableCallReports: Bool = true,
         callReportInterval: TimeInterval = 5.0,
         callReportLogLevel: String = "debug",
         callReportMaxLogEntries: Int = 1000,
         pushWhenActive: Bool = false,
         pushDeviceToken: String? = nil,
         telemetryCallOptions: [String: Any]? = nil
    ) {
        if isAttach {
            self.direction = CallDirection.ATTACH
        } else if isOutbound {
            self.direction = CallDirection.OUTBOUND
        } else {
            self.direction = CallDirection.INBOUND
        }
        //Session obtained after login with the signaling socket
        self.sessionId = sessionId
        //this is the signaling server socket
        self.socket = socket

        self.telnyxSessionId = telnyxSessionId
        self.telnyxLegId = telnyxLegId

        self.remoteSdp = remoteSdp
        self.callInfo = TxCallInfo(callId: callId)
        self.signalingCallId = signalingCallId ?? callId
        self.callReportV2Call = socket.callReportV2?.begin(id: self.signalingCallId.uuidString.lowercased(),
            outbound: self.direction == .OUTBOUND, reattach: self.direction == .ATTACH, trickleIce: useTrickleIce,
            forceRelay: forceRelayCandidate, iceServerCount: iceServers.count,
            legId: self.telnyxLegId?.uuidString.lowercased(), sessionId: self.telnyxSessionId?.uuidString.lowercased(),
            telemetryCallOptions: telemetryCallOptions)
        self.delegate = delegate

        // Configure iceServers
        self.iceServers = iceServers

        if !isAttach {
            //Ringtone and ringbacktone
            self.ringTonePlayer = self.buildAudioPlayer(fileName: ringtone,fileType: .RINGTONE)
            self.ringbackPlayer = self.buildAudioPlayer(fileName: ringbackTone,fileType: .RINGBACK)

            self.playRingtone()
        }

        if !isAttach {
            updateCallState(callState: .NEW)
        }

        self.debug = debug
        self.forceRelayCandidate = forceRelayCandidate
        self.enableQualityMetrics = enableQualityMetrics
        self.sendWebRTCStatsViaSocket = sendWebRTCStatsViaSocket
        self.useTrickleIce = useTrickleIce
        self.enableMissedCallNotifications = enableMissedCallNotifications
        self.enableCallReports = enableCallReports
        self.callReportInterval = callReportInterval
        self.callReportLogLevel = callReportLogLevel
        self.callReportMaxLogEntries = callReportMaxLogEntries
        self.pushWhenActive = pushWhenActive
        self.pushDeviceToken = pushDeviceToken

        // Initialize call report collector
        self.configureCallReportCollector()

        // An inbound call starts when its INVITE arrives. Push placeholders have no SDP yet.
        if self.direction == .INBOUND && !remoteSdp.isEmpty {
            self.startCallTimings(direction: .inbound)
            self.timingRecorder?.record(.inviteReceived)
            self.timingRecorder?.record(.remoteSdpReceived)
        }
    }
    
    //Contructor for attachCalls
    init(callId: UUID,
         signalingCallId: UUID? = nil,
         remoteSdp: String,
         sessionId: String,
         socket: Socket,
         delegate: CallProtocol,
         telnyxSessionId: UUID? = nil,
         telnyxLegId: UUID? = nil,
         iceServers: [RTCIceServer],
         debug: Bool = false,
         forceRelayCandidate: Bool = false,
         sendWebRTCStatsViaSocket: Bool = false,
         useTrickleIce: Bool = false,
         enableMissedCallNotifications: Bool = false,
         enableCallReports: Bool = true,
         callReportInterval: TimeInterval = 5.0,
         callReportLogLevel: String = "debug",
         callReportMaxLogEntries: Int = 1000,
         pushWhenActive: Bool = false,
         pushDeviceToken: String? = nil,
         telemetryCallOptions: [String: Any]? = nil) {
        self.direction = CallDirection.ATTACH
        //Session obtained after login with the signaling socket
        self.sessionId = sessionId
        //this is the signaling server socket
        self.socket = socket

        self.telnyxSessionId = telnyxSessionId
        self.telnyxLegId = telnyxLegId

        self.remoteSdp = remoteSdp
        self.callInfo = TxCallInfo(callId: callId)
        self.signalingCallId = signalingCallId ?? callId
        self.callReportV2Call = socket.callReportV2?.begin(id: self.signalingCallId.uuidString.lowercased(),
            outbound: false, reattach: self.direction == .ATTACH, trickleIce: useTrickleIce,
            forceRelay: forceRelayCandidate, iceServerCount: iceServers.count,
            legId: self.telnyxLegId?.uuidString.lowercased(), sessionId: self.telnyxSessionId?.uuidString.lowercased(),
            telemetryCallOptions: telemetryCallOptions)
        self.delegate = delegate

        // Configure iceServers
        self.iceServers = iceServers

        self.debug = debug
        self.forceRelayCandidate = forceRelayCandidate
        self.sendWebRTCStatsViaSocket = sendWebRTCStatsViaSocket
        self.useTrickleIce = useTrickleIce
        self.enableMissedCallNotifications = enableMissedCallNotifications
        self.enableCallReports = enableCallReports
        self.callReportInterval = callReportInterval
        self.callReportLogLevel = callReportLogLevel
        self.callReportMaxLogEntries = callReportMaxLogEntries
        self.pushWhenActive = pushWhenActive
        self.pushDeviceToken = pushDeviceToken

        // Initialize call report collector
        self.configureCallReportCollector()
    }

    /// Constructor for outgoing calls
    init(callId: UUID,
         sessionId: String,
         socket: Socket,
         delegate: CallProtocol,
         ringtone: String? = nil,
         ringbackTone: String? = nil,
         iceServers: [RTCIceServer],
         debug: Bool = false,
         forceRelayCandidate: Bool = false,
         useTrickleIce: Bool = false,
         enableMissedCallNotifications: Bool = false,
         enableCallReports: Bool = true,
         callReportInterval: TimeInterval = 5.0,
         callReportLogLevel: String = "debug",
         callReportMaxLogEntries: Int = 1000,
         pushWhenActive: Bool = false,
         pushDeviceToken: String? = nil,
         telemetryCallOptions: [String: Any]? = nil) {
        //Session obtained after login with the signaling socket
        self.sessionId = sessionId
        //this is the signaling server socket
        self.socket = socket
        self.callInfo = TxCallInfo(callId: callId)
        self.signalingCallId = callId
        self.callReportV2Call = socket.callReportV2?.begin(id: callId.uuidString.lowercased(),
            outbound: true, reattach: false, trickleIce: useTrickleIce,
            forceRelay: forceRelayCandidate, iceServerCount: iceServers.count,
            legId: self.telnyxLegId?.uuidString.lowercased(), sessionId: self.telnyxSessionId?.uuidString.lowercased(),
            telemetryCallOptions: telemetryCallOptions)
        self.delegate = delegate

        // Configure iceServers
        self.iceServers = iceServers

        //Ringtone and ringbacktone
        self.ringTonePlayer = self.buildAudioPlayer(fileName: ringtone,fileType: .RINGTONE)
        self.ringbackPlayer = self.buildAudioPlayer(fileName: ringbackTone,fileType: .RINGBACK)

        self.updateCallState(callState: .NEW)
        self.debug = debug
        self.forceRelayCandidate = forceRelayCandidate
        self.useTrickleIce = useTrickleIce
        self.enableMissedCallNotifications = enableMissedCallNotifications
        self.enableCallReports = enableCallReports
        self.callReportInterval = callReportInterval
        self.callReportLogLevel = callReportLogLevel
        self.callReportMaxLogEntries = callReportMaxLogEntries
        self.pushWhenActive = pushWhenActive
        self.pushDeviceToken = pushDeviceToken

        // Initialize call report collector
        self.configureCallReportCollector()
    }

    // MARK: - Private functions
    /**
        Creates an offer to start the calling process
     */
    private func invite(callerName: String,
                        callerNumber: String,
                        destinationNumber: String,
                        clientState: String? = nil,
                        customHeaders: [String:String] = [:],
                        preferredCodecs: [TxCodecCapability]? = nil,
                        debug:Bool = false) {
        self.direction = .OUTBOUND
        self.startCallTimings(direction: .outbound)
        self.inviteCustomHeaders = customHeaders
        self.callInfo?.callerName = callerName
        self.callInfo?.callerNumber = callerNumber
        self.callOptions = TxCallOptions(destinationNumber: destinationNumber,
                                         clientState: clientState,
                                         preferredCodecs: preferredCodecs)

        self.enableQualityMetrics = debug
        // We need to:
        // - Create the reporter to send the startReporting message before creating the peer connection
        // - Start the reporter once the peer connection is created
        self.configureStatsReporter()
        guard observeV2MicrophonePermission() else { return }
        Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Creating Peer for outbound call with useTrickleIce = \(self.useTrickleIce)")
        self.peer = Peer(iceServers: self.iceServers, forceRelayCandidate: self.forceRelayCandidate, useTrickleIce: self.useTrickleIce, isAnswering: false, timingRecorder: self.timingRecorder, callReportV2Call: self.callReportV2Call)
        self.startStatsReporter()
        self.peer?.delegate = self
        self.peer?.socket = self.socket
        self.peer?.sessionId = self.sessionId
        // Set callId for trickle ICE messages - must match the callID sent in INVITE
        self.peer?.callId = self.signalingCallId.uuidString.lowercased()
        Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Peer callId set to \(self.signalingCallId.uuidString.lowercased()) for trickle ICE")
        self.setupPeerEventLogging()
        self.peer?.offer(preferredCodecs: preferredCodecs, completion: { (sdp, error)  in

            if let error = error {
                Logger.log.scoped(self).i(message: "Call:: Error creating the offer: \(error)")
                return
            }

            guard let sdp = sdp else {
                return
            }
            Logger.log.scoped(self).i(message: "Call:: Offer completed >> SDP: \(sdp)")
        })
    }

    /**
        This function should be called when the remote SDP is inside the  telnyx_rtc.answer message.
        It sets the incoming sdp as the remoteDecription.
        sdp: Is the remote SDP to configure in the current RTCPeerConnection
     */
    private func answered(sdp: String, custumHeaders:[String:String] = [:]) {
        // Start benchmarking for outbound calls when answer is received
        CallTimingBenchmark.start(isOutbound: true)
        CallTimingBenchmark.mark(CallBenchmarkMilestone.answerSdpReceived)
        
        let remoteDescription = RTCSessionDescription(type: .answer, sdp: sdp)
        self.peer?.connection?.setRemoteDescription(remoteDescription, completionHandler: { (error) in
            if let error = error  {
                Logger.log.scoped(self).e(message: "Call:: Error setting remote description: \(error)")
                return
            }
            
            CallTimingBenchmark.mark(CallBenchmarkMilestone.remoteDescriptionSet)
            self.timingRecorder?.record(.remoteSdpSet)
            
            self.answerCustomHeaders = custumHeaders
            self.updateCallState(callState: .ACTIVE)
            Logger.log.scoped(self).e(message: "Call:: connected")
        })
    }
    
    /**
        This function should be called when the remote SDP is inside the  telnyx_rtc.media message.
        It sets the incoming sdp as the remoteDecription.
        sdp: Is the remote SDP to configure in the current RTCPeerConnection
     */
    private func streamMedia(sdp: String) {
        let remoteDescription = RTCSessionDescription(type: .prAnswer, sdp: sdp)
        self.peer?.connection?.setRemoteDescription(remoteDescription, completionHandler: { (error) in
            if let error = error  {
                Logger.log.scoped(self).e(message: "Call:: Error setting remote description: \(error)")
                return
            }
            
            Logger.log.scoped(self).i(message: "Call:: Media Streaming")
        })
    }

    //TODO: We can move this inside the answer() function of the Peer class
    private func incomingOffer(sdp: String) {
        let remoteDescription = RTCSessionDescription(type: .offer, sdp: sdp)
        self.peer?.connection?.setRemoteDescription(remoteDescription, completionHandler: { (error) in
            guard let error = error else {
                self.timingRecorder?.record(.remoteSdpSet)
                return
            }
            Logger.log.scoped(self).e(message: "Call:: Error setting remote description: \(error)")
        })
    }

    /// Terminalizes the call. The V2 report is finished exactly once so a push-pending
    /// call cancelled before answer still produces a single `call_ended` (with
    /// `answered=false`), and the DONE state is reached through the normal path.
    /// No BYE is sent here: local ends use `hangup`, remote ends receive a BYE.
    /// `sdkInitiated` marks an SDK-initiated failure (e.g. a denied microphone), which
    /// classifies the report as `failed` regardless of the cause. `remoteBye` marks a
    /// server-initiated `telnyx_rtc.bye`, whose initiator the report carries.
    internal func endCall(terminationReason: CallTerminationReason? = nil, sdkInitiated: Bool = false, remoteBye: Bool = false,
                          initiator: String? = nil) {
        guard !didTerminalize else {
            Logger.log.scoped(self).i(message: "Call:: endCall ignored - call already terminalized")
            return
        }
        didTerminalize = true
        // Reset benchmarking when call ends
        CallTimingBenchmark.reset()

        // Build context dict, filtering out nil values
        var endCallContext: [String: AnyCodable] = [:]
        if let cause = terminationReason?.cause {
            endCallContext["cause"] = AnyCodable(cause)
        }
        if let causeCode = terminationReason?.causeCode {
            endCallContext["causeCode"] = AnyCodable(causeCode)
        }
        if let sipCode = terminationReason?.sipCode {
            endCallContext["sipCode"] = AnyCodable(sipCode)
        }
        if let sipReason = terminationReason?.sipReason {
            endCallContext["sipReason"] = AnyCodable(sipReason)
        }
        
        callReportCollector?.addLogEntry(
            level: "info",
            message: "Call ended",
            context: endCallContext.isEmpty ? nil : endCallContext
        )

        self.stopRingtone()
        self.stopRingbackTone()
        let endingPeer = self.peer
        let endingReporter = self.statsReporter
        let dispose = {
            endingReporter?.dispose()
            endingPeer?.dispose()
            if self.peer === endingPeer {
                self.updateCallState(callState: .DONE(reason: terminationReason))
            }
        }
        if let report = self.callReportV2Call {
            report.finish(peer: endingPeer?.connection, reason: terminationReason, local: self.endedLocally,
                          sdkInitiated: sdkInitiated, remoteBye: remoteBye, initiator: initiator, completion: dispose)
        } else { dispose() }
    }

    /// JS parity (`media_permission`): records the microphone permission answer once per
    /// call attempt (invite, answer, recovery reattach), before the requesting/answering
    /// transition, stamped with this call's call_id. A denial also records
    /// MEDIA_MICROPHONE_PERMISSION_DENIED (42001) on the call's report and ends the call
    /// cleanly (`failed`); the denial is never pushed to the app-facing error callback:
    /// the call is still being created at this point and apps treat a call-less error as
    /// a session failure (Android 9ec32be8 lesson).
    /// Returns false when the attempt must stop because the permission is known-denied.
    @discardableResult
    internal func observeV2MicrophonePermission(afterRecovery: Bool = false) -> Bool {
        guard callReportV2Call?.isEnabled == true else { return true }
        switch CallMicrophonePermission.probe() {
        case .granted:
            callReportV2Call?.mediaPermission(granted: true, afterRecovery: afterRecovery)
            return true
        case .denied:
            callReportV2Call?.mediaPermission(granted: false, afterRecovery: afterRecovery)
            endCallForMicrophoneDenial()
            return false
        default:
            // Undetermined: the answer is not yet known. The outbound invite is the first
            // moment the microphone is about to be engaged, so the SDK asks there (the
            // prompt the capture would have shown, slightly earlier). Inbound and reattach
            // flows stay promptless; their answer arrives at the capture boundary.
            guard !afterRecovery, direction == .OUTBOUND else { return true }
            CallMicrophonePermission.request { [weak self] granted in
                // The system completion runs on an arbitrary queue; call state lives on main.
                let handle = {
                    guard let self else { return }
                    // Prompt race: the call can end (local hangup, remote BYE, CallKit end)
                    // while the system prompt is up. That attempt is over and its report is
                    // final, so a late answer records nothing and never ends the call again.
                    guard !self.didTerminalize else { return }
                    self.callReportV2Call?.mediaPermission(granted: granted, afterRecovery: false)
                    // The invite is already on the wire here, so the server leg must be released.
                    guard granted else { self.endCallForMicrophoneDenial(inviteSent: true); return }
                }
                if Thread.isMainThread { handle() } else { DispatchQueue.main.async(execute: handle) }
            }
            return true
        }
    }

    /// Records the mic-permission denial on this call's report and ends the call with the
    /// coded error. A known denial stops before the invite (no BYE needed); a denial answered
    /// after the invite went out sends a BYE so the server does not keep a dangling leg.
    private func endCallForMicrophoneDenial(inviteSent: Bool = false) {
        guard !didTerminalize else { return }
        callReportV2Call?.error(NativeV2MediaPermissionDenied.errorInfo, isFatal: true)
        if inviteSent, let sessionId = self.sessionId {
            let bye = ByeMessage(sessionId: sessionId, callId: signalingCallId.uuidString, causeCode: .NORMAL_CLEARING)
            self.endedLocally = true
            self.socket?.sendMessage(message: bye.encode() ?? "")
        }
        endCall(terminationReason: NativeV2MediaPermissionDenied.terminationReason, sdkInitiated: true,
                initiator: NativeV2HangupInitiator.mediaError)
    }
    
    internal func endForAttachCall() {
        // The V2 report reads the peer's states and final stats before the close.
        self.callReportV2Call?.peerClosing(self.peer?.connection)
        self.statsReporter?.dispose()
        self.peer?.dispose()
    }

    // MARK: - Microphone permission (V2 media_permission)

    /// Checks whether the selected local ICE candidate is a non-relay VPN path.
    /// This is evaluated only after a peer failure and only affects the replacement
    /// call created by reconnect/reattach.
    internal func shouldForceRelayForRecovery(completion: @escaping (Bool) -> Void) {
        guard let connection = peer?.connection else {
            completion(false)
            return
        }

        connection.statistics { report in
            var statistics = [String: [String: Any]]()
            for stat in report.statistics.values {
                var values = stat.values
                values["type"] = stat.type as NSObject
                statistics[stat.id] = values.mapValues { $0 as Any }
            }
            completion(Self.selectedCandidateUsesDirectVPN(statistics))
        }
    }

    internal static func selectedCandidateUsesDirectVPN(_ statistics: [String: [String: Any]]) -> Bool {
        guard let transport = statistics.values.first(where: { $0["type"] as? String == "transport" }),
              let candidatePairId = transport["selectedCandidatePairId"] as? String,
              let candidatePair = statistics[candidatePairId],
              let localCandidateId = candidatePair["localCandidateId"] as? String,
              let localCandidate = statistics[localCandidateId],
              let networkType = localCandidate["networkType"] as? String,
              let candidateType = localCandidate["candidateType"] as? String else {
            return false
        }

        return networkType.lowercased() == "vpn" && candidateType.lowercased() != "relay"
    }

    internal func updateCallState(callState: CallState) {
        self.callReportV2Call?.state(callState, peer: self.peer?.connection)
        Logger.log.scoped(self).i(message: "Call state updated: \(callState)")
        self.callState = callState

        callReportCollector?.addLogEntry(
            level: "info",
            message: "Call state changed",
            context: [
                "state": callState.value,
                "reason": callState.getReason() ?? ""
            ]
        )
        
        // Notify the stats reporter about the call state change
        if let statsReporter = self.statsReporter, (debug || enableQualityMetrics) {
            statsReporter.handleCallStateChange(callState: callState)
        }
        
        // Setup or remove ICE connection state monitoring based on call state
        switch callState {
        case .ACTIVE:
            timingRecorder?.record(.callActive)
            setupIceConnectionStateMonitoring()
            setupPeerConnectionStateMonitoring()
            setupRttMonitoring()
            // Start call report collector when call becomes active
            startCallReportCollector()
        case .DONE, .DROPPED, .HELD:
            removeIceConnectionStateMonitoring()
            removePeerConnectionStateMonitoring()
            removeRttMonitoring()
        default:
            break
        }
        
        // Stop and post call report when call ends (any terminal state)
        switch callState {
        case .DONE, .DROPPED:
            stopAndPostCallReport()
        default:
            break
        }
        
        self.delegate?.callStateUpdated(call: self)
    }
} // End Call class

// MARK: - Call handling
extension Call {

    /// Creates a new oubound call
    internal func newCall(callerName: String,
                          callerNumber: String,
                          destinationNumber: String,
                          clientState: String? = nil,
                          customHeaders:[String:String] = [:],
                          preferredCodecs: [TxCodecCapability]? = nil,
                          debug: Bool = false) {
        if (destinationNumber.isEmpty) {
            Logger.log.scoped(self).e(message: "Call:: Please enter a destination number.")
            return
        }
        invite(callerName: callerName,
               callerNumber: callerNumber,
               destinationNumber: destinationNumber,
               clientState: clientState,
               customHeaders: customHeaders,
               preferredCodecs: preferredCodecs,
               debug: debug)
    }

    /// Hangup or reject an incoming call.
    /// ### Example:
    ///     call.hangup()
    public func hangup() {
        hangup(origin: .sdkApi)
    }

    /// Internal hangup entry point carrying the request origin, used only for
    /// telemetry attribution: `sdkApi` emits the typed `call_action`, while
    /// `callkitBridge` forwards (already reported at the bridge) and
    /// `connectionTeardown` hangups (connection lifecycle, not a requested action)
    /// emit nothing. Public signatures and behavior are otherwise identical.
    /// `initiator` overrides the recorded V2 hangup initiator (JS vocabulary), e.g.
    /// `app:client.disconnect` for the client retiring its live calls.
    internal func hangup(origin: CallRequestOrigin, initiator: String? = nil) {
        Logger.log.scoped(self).i(message: "Call:: hangup()")
        guard !didTerminalize else {
            // The call is already terminal (e.g. the server BYE arrived first): a second
            // BYE for a call the server has already ended only produces -32002 noise.
            Logger.log.scoped(self).i(message: "Call:: hangup ignored - call already terminalized")
            return
        }
        guard let sessionId = self.sessionId else { return }

        // Telemetry for the request itself: only a genuine sdk_api request is reported
        // here. A CallKit-bridged end was already reported at the bridge, and
        // connection-teardown hangups are connection lifecycle, not requested actions -
        // neither is re-counted inside this call.
        if origin == .sdkApi {
            reportSdkApiCallAction(Self.sdkApiHangupActionVerb(direction: direction, callState: callState))
        }
        
        // Create a termination reason for local hangup
        // Use USER_BUSY for incoming calls (NEW state) and outbound calls not yet connected (RINGING, CONNECTING)
        // Use NORMAL_CLEARING for active calls
        let causeCode: CauseCode

        switch callState {
        case .ACTIVE, .HELD:
            causeCode = .NORMAL_CLEARING
        case .NEW, .RINGING, .CONNECTING:
            causeCode = .USER_BUSY
        default:
            causeCode = .NORMAL_CLEARING
        }

        let terminationReason = CallTerminationReason(
            cause: ByeMessage.getCauseFromCode(causeCode: causeCode),
            causeCode: causeCode.rawValue
        )

        let byeMessage = ByeMessage(sessionId: sessionId, callId: signalingCallId.uuidString, causeCode: causeCode)
        let message = byeMessage.encode() ?? ""
        self.endedLocally = true
        self.socket?.sendMessage(message: message)
        self.endCall(terminationReason: terminationReason, initiator: initiator)
    }

    /// Starts the process to answer the incoming call.
    ///
    /// Use this method to accept an incoming call and establish the WebRTC connection.
    ///
    /// ### Examples:
    /// ```swift
    /// // Basic answer
    /// call.answer()
    ///
    /// // Answer with custom headers
    /// call.answer(customHeaders: ["X-Custom-Header": "Value"])
    ///
    /// // Answer with debug mode
    /// call.answer(debug: true)
    /// ```
    ///
    /// - Parameters:
    ///   - customHeaders: (optional) Custom Headers to be passed over webRTC Messages.
    ///     Headers should be in the format `X-key:Value` where `X-` prefix is required for custom headers.
    ///     When calling AI Agents, headers with the `X-` prefix will be mapped to dynamic variables
    ///     (e.g., `X-Account-Number` becomes `{{account_number}}`). Hyphens in header names are
    ///     converted to underscores in variable names.
    ///   - debug: (optional) Enable debug mode for call quality metrics and WebRTC statistics.
    ///     When enabled, real-time call quality metrics will be available through the `onCallQualityChange` callback.
    public func answer(customHeaders:[String:String] = [:],
                       debug:Bool = false,
                       completion: ((Bool) -> Void)? = nil) {
        answer(customHeaders: customHeaders,
               debug: debug,
               completion: completion,
               origin: .sdkApi)
    }

    /// Internal answer entry point carrying the request origin, used only for
    /// telemetry attribution: `sdkApi` emits the typed `call_action`, while
    /// `callkitBridge` forwards (already reported at the bridge) emit nothing.
    internal func answer(customHeaders:[String:String],
                         debug:Bool,
                         completion: ((Bool) -> Void)?,
                         origin: CallRequestOrigin) {
        guard claimAnswerAttempt() else {
            Logger.log.scoped(self).i(message: "Call:: Ignoring duplicate answer for callId: \(callInfo?.callId.uuidString ?? "unknown")")
            completion?(false)
            return
        }
        // The SDK-boundary request: only a genuine sdk_api request is reported here;
        // a CallKit-bridged answer was already reported at the bridge and is never
        // counted twice. A duplicate answer that fails to claim is not an acted-on
        // request and emits nothing.
        if origin == .sdkApi {
            reportSdkApiCallAction("answer")
        }

        // Start benchmarking for inbound calls when answer is called
        CallTimingBenchmark.start(isOutbound: false)
        CallTimingBenchmark.mark(CallBenchmarkMilestone.acceptCallStarted)
        self.timingRecorder?.record(.answerInitiated)
        
        self.stopRingtone()
        self.stopRingbackTone()
        //TODO: Create an error if there's no remote SDP
        guard let remoteSdp = self.remoteSdp else {
            clearAnswerInProgress()
            completion?(false)
            return
        }
        guard observeV2MicrophonePermission() else {
            clearAnswerInProgress()
            completion?(false)
            return
        }
        self.answerCustomHeaders = customHeaders
        // [VSUP-269] Establish the quality-metrics/debug state before `configureStatsReporter()`
        // so the inbound stats reporter is created when `answer(debug: true)` is requested.
        // Previously these assignments ran *after* `configureStatsReporter()`, leaving
        // `statsReporter` nil and `onCallQualityChange` never firing for inbound calls.
        self.debug = debug
        self.enableQualityMetrics = debug
        self.configureStatsReporter()
        Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Creating Peer for inbound call answer with useTrickleIce = \(self.useTrickleIce)")
        self.peer = Peer(iceServers: self.iceServers, forceRelayCandidate: self.forceRelayCandidate, useTrickleIce: self.useTrickleIce, isAnswering: true, timingRecorder: self.timingRecorder, callReportV2Call: self.callReportV2Call)
        self.startStatsReporter()
        self.peer?.delegate = self
        self.peer?.socket = self.socket
        self.peer?.sessionId = self.sessionId
        // Set callId for trickle ICE messages - must match the callID from the incoming INVITE
        self.peer?.callId = self.signalingCallId.uuidString.lowercased()
        Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Peer callId set to \(self.signalingCallId.uuidString.lowercased()) for trickle ICE")
        self.setupPeerEventLogging()
        self.incomingOffer(sdp: remoteSdp)
        self.peer?.answer(callLegId: self.telnyxLegId?.uuidString ?? "", completion: { (sdp, error)  in
            
            CallTimingBenchmark.mark(CallBenchmarkMilestone.answerSdpSent)

            if let error = error {
                Logger.log.scoped(self).e(message: "Call:: Error creating the answering: \(error)")
                self.clearAnswerInProgress()
                completion?(false)
                return
            }

            guard let sdp = sdp else {
                self.clearAnswerInProgress()
                completion?(false)
                return
            }
            Logger.log.scoped(self).i(message: "Call:: Answer completed >> SDP: \(sdp)")
            self.updateCallState(callState: .ACTIVE)
            completion?(true)
        })
    }

    private func clearAnswerInProgress() {
        answerStateLock.lock()
        isAnswerInProgress = false
        answerStateLock.unlock()
    }

    private func claimAnswerAttempt() -> Bool {
        answerStateLock.lock()
        defer { answerStateLock.unlock() }
        guard remoteSdp != nil, !isAnswerInProgress, callState != .ACTIVE else {
            return false
        }
        isAnswerInProgress = true
        return true
    }

#if DEBUG
    internal func claimAnswerAttemptForTesting() -> Bool {
        claimAnswerAttempt()
    }

    internal func releaseAnswerAttemptForTesting() {
        clearAnswerInProgress()
    }
#endif
    
    
    /// Starts the process to answer the incoming call.
    /// ### Example:
    ///     call.answer()
    ///  - Parameters:
    ///         - customHeaders: (optional) Custom Headers to be passed over webRTC Messages, should be in the
    ///     format `X-key:Value` `X` is required for headers to be passed.
    internal func acceptReAttach(peer: Peer?,
                                 customHeaders:[String:String] = [:],
                                 debug:Bool = false,
                                 completion: ((Bool) -> Void)? = nil) {
        //TODO: Create an error if there's no remote SDP
        guard let remoteSdp = self.remoteSdp else {
            completion?(false)
            return
        }
        // The reattach report re-states the call's own options (the caller
        // identity and the session/leg bindings this call already holds).
        // A call constructed from the ATTACH message already began its reattach
        // segment in init (with the attach's own options): beginning again here
        // would emit a second call_started for the same reattach and orphan the
        // first segment. JS emits one call_started per reattach.
        let attachSegmentBegun = self.direction == .ATTACH && (self.callReportV2Call?.isEnabled ?? false)
        if !attachSegmentBegun {
            var reattachCallOptions: [String: Any] = [:]
            if let callerName = self.callInfo?.callerName, !callerName.isEmpty { reattachCallOptions["callerName"] = callerName }
            if let callerNumber = self.callInfo?.callerNumber, !callerNumber.isEmpty { reattachCallOptions["callerNumber"] = callerNumber }
            if let telnyxSessionId = self.telnyxSessionId?.uuidString, !telnyxSessionId.isEmpty { reattachCallOptions["telnyxSessionId"] = telnyxSessionId }
            if let telnyxLegId = self.telnyxLegId?.uuidString, !telnyxLegId.isEmpty { reattachCallOptions["telnyxLegId"] = telnyxLegId }
            self.callReportV2Call = self.socket?.callReportV2?.begin(id: self.signalingCallId.uuidString.lowercased(),
                outbound: self.direction == .OUTBOUND, reattach: true, trickleIce: self.useTrickleIce,
                forceRelay: self.forceRelayCandidate, iceServerCount: self.iceServers.count,
                legId: self.telnyxLegId?.uuidString.lowercased(), sessionId: self.telnyxSessionId?.uuidString.lowercased(),
                telemetryCallOptions: reattachCallOptions)
        }
        guard observeV2MicrophonePermission(afterRecovery: true) else {
            completion?(false)
            return
        }
        peer?.dispose()
        let reportId = self.statsReporter?.reportId
        self.enableQualityMetrics = debug
        self.statsReporter?.dispose()
        self.answerCustomHeaders = customHeaders
        self.configureStatsReporter(reportID: reportId)
        Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Creating Peer for ATTACH with useTrickleIce = \(self.useTrickleIce)")
        self.peer = Peer(iceServers: self.iceServers,
                         isAttach: true,
                         forceRelayCandidate: self.forceRelayCandidate,
                         useTrickleIce: self.useTrickleIce,
                         isAnswering: false, callReportV2Call: self.callReportV2Call)
        self.startStatsReporter()
        self.peer?.delegate = self
        self.peer?.socket = self.socket
        self.peer?.sessionId = self.sessionId
        // Set callId for trickle ICE messages - must match the callID from ATTACH
        self.peer?.callId = self.signalingCallId.uuidString.lowercased()
        Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Peer callId set to \(self.signalingCallId.uuidString.lowercased()) for ATTACH")
        self.setupPeerEventLogging()
        self.incomingOffer(sdp: remoteSdp)
        self.peer?.answer(callLegId: self.telnyxLegId?.uuidString ?? "", completion: { (sdp, error)  in

            if let error = error {
                Logger.log.scoped(self).e(message: "Call:: Error creating the answering: \(error)")
                completion?(false)
                return
            }

            guard let sdp = sdp else {
                completion?(false)
                return
            }
            Logger.log.scoped(self).i(message: "Call:: Attach completed >> SDP: \(sdp)")
            completion?(true)
        })
    }
    
    private func configureStatsReporter(reportID: UUID? = nil) {
        if (debug || enableQualityMetrics),
           let socket = self.socket {
            self.statsReporter?.dispose()
            self.statsReporter = WebRTCStatsReporter(socket: socket,reportId: reportID)
        }
    }

    private func startStatsReporter() {
        self.callReportV2Call?.start(peer: self.peer?.connection)
        if (debug || enableQualityMetrics),
           let callId = self.callInfo?.callId {
            self.statsReporter?.startDebugReport(peerId: callId, call: self)
            
            // Only set callback if RTT monitoring is not active
            // RTT monitoring will handle the callback setup
            if !isRttMonitoringActive {
                self.statsReporter?.onStatsFrame = { metric in
                    self.onCallQualityChange?(metric)
                }
            }
        }
    }
    
    private func configureCallReportCollector() {
        guard enableCallReports else { return }
        
        let config = CallReportConfig(enabled: true, interval: callReportInterval)
        let logConfig = LogCollectorConfig(
            enabled: true,
            level: callReportLogLevel,
            maxEntries: callReportMaxLogEntries
        )
        
        let collector = TelnyxCallReportCollector(config: config, logCollectorConfig: logConfig)
        collector.onInboundRtpSample = { [weak self] packetsReceived in
            guard let self = self else { return }
            self.onInboundRtpSample?(self, packetsReceived)
        }
        self.callReportCollector = collector
    }

    /// Starts recording call-establishment milestones. Reattached calls are not timed.
    private func startCallTimings(direction: TelnyxCallTimingRecorder.Direction) {
        guard (enableCallReports || callReportV2Call?.isEnabled == true), timingRecorder == nil else { return }

        let recorder = TelnyxCallTimingRecorder(direction: direction, useTrickleIce: useTrickleIce)
        recorder.onMilestone = { [weak report = self.callReportV2Call] milestone, elapsed in
            report?.milestone(milestone, elapsed: elapsed)
        }
        recorder.onCallTimingsReady = { [weak self] lines in
            self?.callReportCollector?.addCallTimingsLogEntries(lines)
        }
        self.timingRecorder = recorder
    }

    func setCallReportMediaVerificationSamplingEnabled(_ enabled: Bool) {
        callReportCollector?.setMediaVerificationSamplingEnabled(enabled)
    }

    func recordCellularRadioObservation(_ context: [String: Any]) {
        callReportCollector?.addLogEntry(
            level: "info", message: "Cellular radio observed", context: context
        )
    }

    /// Sets up Peer callbacks that log signaling, ICE gathering, and ICE connection
    /// state changes into the call report collector. Called after peer creation.
    private func setupPeerEventLogging() {
        guard let peer = self.peer else { return }

        previousPeerConnectionStateForCallReport = "new"
        // Retain the lease association installed on this peer, never the mutable
        // current call handle: disposed peers can still deliver late callbacks.
        let reportV2 = self.callReportV2Call

        callReportCollector?.addLogEntry(
            level: "info",
            message: "RTC config",
            context: ["iceServers": callReportIceServersForLogs() as [Any]]
        )

        peer.onSignalingStateChangeForLog = { [weak self] state in
            self?.callReportCollector?.addLogEntry(
                level: "info",
                message: "Signaling state changed",
                context: ["state": state.telnyx_to_string()]
            )
        }

        peer.onIceGatheringStateChangeForLog = { [weak self] state in
            self?.callReportCollector?.addLogEntry(
                level: "info",
                message: Self.callReportTimestampedMessage("ICE Gathering State"),
                context: ["args": [state.telnyx_to_string()]]
            )
        }

        peer.onIceConnectionStateChangeForLog = { [weak self, weak reportV2] state, connectionState in
            reportV2?.iceState(state, peerConnectionState: connectionState)
            self?.callReportCollector?.addLogEntry(
                level: "info",
                message: Self.callReportTimestampedMessage("ICE Connection State"),
                context: ["args": [state.telnyx_to_string()]]
            )
        }

        peer.onPeerConnectionStateChangeForLog = { [weak self, weak reportV2] state, iceState in
            guard let self = self else { return }
            reportV2?.peerConnectionState(state, iceState: iceState)
            let currentState = state.telnyx_to_string()
            self.callReportCollector?.addLogEntry(
                level: "info",
                message: "Connection State changed: \(self.previousPeerConnectionStateForCallReport) -> \(currentState)"
            )
            self.previousPeerConnectionStateForCallReport = currentState
        }

        peer.onNegotiationNeededForLog = { [weak self] in
            self?.callReportCollector?.addLogEntry(
                level: "info",
                message: "Peer negotiation needed"
            )
        }

        peer.onIceCandidateForLog = { [weak self, weak reportV2] candidate in
            reportV2?.candidate(candidate)
            guard let self = self else { return }
            var context: [String: Any] = [
                "candidate": candidate.sdp,
                "sdpMLineIndex": Int(candidate.sdpMLineIndex)
            ]
            if let sdpMid = candidate.sdpMid {
                context["sdpMid"] = sdpMid
            }
            if let usernameFragment = candidate.telnyx_stats_extractUfrag() {
                context["usernameFragment"] = usernameFragment
            }
            self.callReportCollector?.addLogEntry(
                level: "info",
                message: "RTCPeer Candidate:",
                context: context
            )
        }

        peer.onIceCandidateErrorForLog = { [weak self] event in
            let address = event.address
            let port = Int(event.port)
            self?.callReportCollector?.addLogEntry(
                level: "warn",
                message: "ICE candidate error:",
                context: [
                    "address": address,
                    "port": port,
                    "errorCode": Int(event.errorCode),
                    "errorText": event.errorText,
                    "url": event.url,
                    "hostCandidate": "\(address):\(port)"
                ]
            )
        }
    }

    private static func callReportTimestampedMessage(_ message: String) -> String {
        "[\(ISO8601DateFormatter().string(from: Date()))] \(message)"
    }

    /// Records the ICE-server URLs used for gathering without uploading TURN
    /// authentication material. The presence flags retain diagnostics parity
    /// with the sanitized client summary.
    private func callReportIceServersForLogs() -> [[String: Any]] {
        iceServers.flatMap { server in
            server.urlStrings.map { url in
                [
                    "urls": url,
                    "hasUsername": !(server.username?.isEmpty ?? true),
                    "hasCredential": !(server.credential?.isEmpty ?? true)
                ]
            }
        }
    }

    /// Remote candidates arrive through signaling. Keep this supplemental log
    /// free of the peer address and SDP credentials; gathered local candidates
    /// above intentionally use the JS-compatible raw event consumed by the UI.
    private func sanitizedCandidateContext(
        _ candidate: String,
        sdpMid: String? = nil,
        sdpMLineIndex: Int? = nil
    ) -> [String: Any] {
        let fields = candidate
            .replacingOccurrences(of: "a=", with: "")
            .split(separator: " ")
            .map(String.init)
        let typeIndex = fields.firstIndex(of: "typ")
        var context: [String: Any] = [:]
        if fields.count > 2 { context["protocol"] = fields[2].lowercased() }
        if let typeIndex, fields.indices.contains(typeIndex + 1) {
            context["candidateType"] = fields[typeIndex + 1]
        }
        if let sdpMid { context["sdpMid"] = sdpMid }
        if let sdpMLineIndex { context["sdpMLineIndex"] = sdpMLineIndex }
        return context
    }

    private func startCallReportCollector() {
        guard enableCallReports,
              let collector = self.callReportCollector,
              let peerConnection = self.peer?.connection else {
            return
        }

        collector.onFlushNeeded = { [weak self] in
            self?.flushIntermediateReport()
        }

        collector.start(peerConnection: peerConnection)
        Logger.log.scoped(self).i(message: "Call:: Started call report collector")
    }
    
    private func stopAndPostCallReport() {
        guard enableCallReports,
              let collector = self.callReportCollector,
              let socket = self.socket,
              let callId = self.callInfo?.callId else {
            Logger.log.scoped(self).w(message: "TelnyxCallReportCollector: stopAndPostCallReport guard failed (enableCallReports: \(enableCallReports), collector: \(callReportCollector != nil), socket: \(self.socket != nil), callId: \(self.callInfo?.callId.uuidString ?? "nil"))")
            return
        }
        
        // Stop collection
        collector.stop()

        let iso8601 = ISO8601DateFormatter()
        iso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let startTimestamp = iso8601.string(from: collector.callStartTime)
        let endTimestamp = collector.callEndTime.map { iso8601.string(from: $0) }
        let durationSeconds = collector.callEndTime.map { $0.timeIntervalSince(collector.callStartTime) }

        // Build call summary
        let summary = CallReportSummary(
            callId: callId.uuidString.lowercased(),
            destinationNumber: self.callOptions?.destinationNumber,
            callerNumber: self.callInfo?.callerNumber,
            direction: self.direction.rawValue,
            state: self.callState.value.lowercased(),
            durationSeconds: durationSeconds,
            telnyxSessionId: self.telnyxSessionId?.uuidString.lowercased(),
            telnyxLegId: self.telnyxLegId?.uuidString.lowercased(),
            voiceSdkSessionId: self.sessionId,
            sdkVersion: Message.SDK_VERSION,
            startTimestamp: startTimestamp,
            endTimestamp: endTimestamp,
            clientSummary: callReportClientSummary()
        )
        
        // Get call_report_id and host
        guard let callReportId = socket.callReportId,
              let host = socket.signalingServer?.absoluteString else {
            Logger.log.scoped(self).w(message: "Call:: Cannot post call report: missing call_report_id or host")
            return
        }
        
        // Post report (async, doesn't block)
        collector.postReport(
            summary: summary,
            callReportId: callReportId,
            host: host,
            voiceSdkId: socket.voiceSdkId
        )
        
        Logger.log.scoped(self).i(message: "Call:: Posted call report")
    }

    private func flushIntermediateReport() {
        guard enableCallReports,
              let collector = self.callReportCollector,
              let socket = self.socket,
              let callId = self.callInfo?.callId,
              let callReportId = socket.callReportId,
              let host = socket.signalingServer?.absoluteString else {
            return
        }

        // Build an in-progress summary (no endTimestamp since call is active)
        let flushIso8601 = ISO8601DateFormatter()
        flushIso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let startTimestamp = flushIso8601.string(from: collector.callStartTime)
        let summary = CallReportSummary(
            callId: callId.uuidString.lowercased(),
            destinationNumber: self.callOptions?.destinationNumber,
            callerNumber: self.callInfo?.callerNumber,
            direction: self.direction.rawValue,
            state: self.callState.value.lowercased(),
            telnyxSessionId: self.telnyxSessionId?.uuidString.lowercased(),
            telnyxLegId: self.telnyxLegId?.uuidString.lowercased(),
            voiceSdkSessionId: self.sessionId,
            sdkVersion: Message.SDK_VERSION,
            startTimestamp: startTimestamp,
            clientSummary: callReportClientSummary()
        )

        guard let payload = collector.flush(summary: summary) else { return }

        // Fire-and-forget POST
        collector.sendPayload(
            payload,
            callReportId: callReportId,
            host: host,
            voiceSdkId: socket.voiceSdkId
        )

        Logger.log.scoped(self).i(message: "Call:: Flushed intermediate call report segment \(payload.segment ?? -1)")
    }

    /// Mirrors the JS SDK's call-report `clientSummary` while deliberately
    /// excluding ICE usernames and credentials.
    private func callReportClientSummary() -> CallReportClientSummary {
        let iceServerSummaries = iceServers.map {
            CallReportIceServerSummary(
                urls: $0.urlStrings,
                hasUsername: !($0.username?.isEmpty ?? true),
                hasCredential: !($0.credential?.isEmpty ?? true)
            )
        }

        return CallReportClientSummary(
            connection: CallReportConnectionSummary(
                host: socket?.signalingServer?.absoluteString
            ),
            media: CallReportMediaSummary(
                audio: callOptions?.audio ?? true,
                video: callOptions?.video ?? false,
                mutedMicOnStart: false,
                prefetchIceCandidates: false,
                forceRelayCandidate: forceRelayCandidate,
                trickleIce: useTrickleIce,
                iceServers: iceServerSummaries
            ),
            callReports: CallReportSettingsSummary(
                enabled: enableCallReports,
                intervalMs: Int((callReportInterval * 1000).rounded()),
                flushIntervalMs: 180_000,
                debugLogLevel: callReportLogLevel,
                debugLogMaxEntries: callReportMaxLogEntries
            )
        )
    }
}

// MARK: - DTMF
extension Call {

    /// Sends a DTMF (Dual-Tone Multi-Frequency) signal during an active call.
    /// DTMF signals are used to send digits and symbols over a phone line, typically
    /// for interacting with automated systems, voicemail, or IVR menus.
    ///
    /// - Parameter dtmf: A string containing a single DTMF character. Valid characters are:
    ///   - Digits: 0-9
    ///   - Special characters: * (asterisk), # (pound)
    ///   - Letters: A-D (less commonly used)
    ///
    /// ## Examples:
    /// ```swift
    /// // Navigate an IVR menu
    /// currentCall?.dtmf("1")    // Select option 1
    /// currentCall?.dtmf("0")    // Select option 0
    ///
    /// // Special characters
    /// currentCall?.dtmf("*")    // Send asterisk
    /// currentCall?.dtmf("#")    // Send pound/hash
    /// ```
    ///
    /// Note: The call must be in ACTIVE state for DTMF signals to be sent successfully.
    /// Each DTMF tone should be sent individually with appropriate timing between tones
    /// when sending multiple digits.
    public func dtmf(dtmf: String) {
        Logger.log.scoped(self).i(message: "Call:: dtmf() \(dtmf)")
        guard let sessionId = self.sessionId,
              let callInfo = self.callInfo,
              let callOptions = self.callOptions else { return }

        let dtmfMessage = InfoMessage(sessionId: sessionId,
                                      dtmf: dtmf,
                                      callInfo: signalingCallInfo,
                                      callOptions: callOptions)
        guard let message = dtmfMessage.encode(),
              let socket = self.socket else { return }
        socket.sendMessage(message: message)
        Logger.log.scoped(self).s(message: "Call:: dtmf() \(dtmf)")
    }
}
// MARK: - Audio handling
extension Call {
    
    /// Turns off audio output, i.e. makes it so other call participants cannot hear your audio.
    /// ### Example:
    ///     call.muteAudio()
    public func muteAudio() {
        Logger.log.scoped(self).i(message: "Call:: muteAudio()")
        callReportV2Call?.nativeFact("microphone_mute_set", fields: ["muted": true])
        self.peer?.muteUnmuteAudio(mute: true)
    }

    /// Turns on audio output, i.e. makes it so other call participants can hear your audio.
    /// ### Example:
    ///     call.unmuteAudio()
    public func unmuteAudio() {
        Logger.log.scoped(self).i(message: "Call:: unmuteAudio()")
        callReportV2Call?.nativeFact("microphone_mute_set", fields: ["muted": false])
        self.peer?.muteUnmuteAudio(mute: false)
    }
    
    /// Resets the audio device and clears accumulated buffers to resolve persistent audio delay issues.
    ///
    /// This method addresses iOS audio delay problems where:
    /// - AudioDeviceModule buffers stretch under poor network conditions
    /// - WebRTC audio pacing causes frame accumulation
    /// - iOS AudioUnit/AVAudioSession remains in large buffer state
    ///
    /// ### Example:
    ///     call.resetAudioDevice()
    public func resetAudioDevice() {
        Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: resetAudioDevice() - Manually resetting audio device to clear delay")
        self.peer?.resetAudioDeviceModule()
    }
    
    /// Resets the audio device module with preserved speaker state from network change
    /// This method uses the speaker state saved at the time of network change to prevent
    /// iOS from incorrectly changing the audio route during network switching
    internal func resetAudioDeviceWithNetworkState() {
        Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: resetAudioDeviceWithNetworkState() - Using saved speaker state from network change")
        if let savedSpeakerState = speakerStateAtNetworkChange {
            Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: Using saved speaker state: \(savedSpeakerState)")
            self.peer?.resetAudioDeviceModule(preserveSpeakerState: true, forceSpeakerState: savedSpeakerState)
            // Clear the saved state after use
            speakerStateAtNetworkChange = nil
        } else {
            Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: No saved speaker state, using current detection")
            self.peer?.resetAudioDeviceModule()
        }
    }
}

// MARK: - Hold / Unhold handling
extension Call {

    /// Holds the call.
    /// ### Example:
    ///     call.hold()
    public func hold() {
        Logger.log.scoped(self).i(message: "Call:: hold()")
        guard let sessionId = self.sessionId else { return }
        let hold = ModifyMessage(sessionId: sessionId, callId: signalingCallId.uuidString, action: .HOLD)
        let message = hold.encode() ?? ""
        self.socket?.sendMessage(message: message)
        self.updateCallState(callState: .HELD)
        self.callState = .HELD
        Logger.log.scoped(self).s(message: "Call:: hold()")
    }

    /// Removes hold from the call.
    /// ### Example:
    ///     call.unhold()
    public func unhold() {
        Logger.log.scoped(self).i(message: "Call:: unhold()")
        guard let sessionId = self.sessionId else { return }
        let unhold = ModifyMessage(sessionId: sessionId, callId: signalingCallId.uuidString, action: .UNHOLD)
        let message = unhold.encode() ?? ""
        self.socket?.sendMessage(message: message)
        self.updateCallState(callState: .ACTIVE)
        Logger.log.scoped(self).s(message: "Call:: unhold()")
    }

    /// Toggles between `active` and `held`  state of the call.
    /// ### Example:
    ///     call.toggleHold()
    public func toggleHold() {
        Logger.log.scoped(self).i(message: "Call:: toggleHold()")
        guard let sessionId = self.sessionId else { return }
        let toggleHold = ModifyMessage(sessionId: sessionId, callId: signalingCallId.uuidString, action: .TOGGLE_HOLD)
        let message = toggleHold.encode() ?? ""
        self.socket?.sendMessage(message: message)

        if (self.callState == .ACTIVE) {
            self.updateCallState(callState: .HELD)
        } else if (self.callState == .HELD) {
            self.updateCallState(callState: .ACTIVE)
        }
        Logger.log.scoped(self).s(message: "Call:: toggleHold()")
    }
}
// MARK: - PeerDelegate
/**
 Handle Peer events.
 */
extension Call : PeerDelegate {
    
    //If we received at least one ICE Candidate, then we can send the telnyx_rtc.invite message to start a call
    func onNegotiationEnded(sdp: RTCSessionDescription?) {
        
        guard let sdp = sdp,
              let sessionId = self.sessionId,
              let callInfo = self.callInfo,
              let callOptions = self.callOptions,
              let _ = self.callInfo?.callId else {
            Logger.log.scoped(self).e(message: "Call:: onNegotiationEnded missing arguments")
            return
        }
        
        if (self.direction == .OUTBOUND) {
            guard let _ = self.callOptions?.destinationNumber else {
                Logger.log.scoped(self).e(message: "Send invite error  >> NO DESTINATION NUMBER")
                return
            }
            
            //Build the telnyx_rtc.invite message and send it
            let inviteMessage = InviteMessage(sessionId: sessionId,
                                              sdp: sdp.sdp,
                                              callInfo: signalingCallInfo,
                                              callOptions: callOptions,
                                              customHeaders: self.inviteCustomHeaders ?? [:],
                                              trickle: self.useTrickleIce,
                                              enableMissedCallNotifications: self.enableMissedCallNotifications)
            
            let message = inviteMessage.encode() ?? ""
            self.socket?.sendMessage(message: message)
            self.pendingInviteId = inviteMessage.id
            self.timingRecorder?.record(.inviteSent)
            self.updateCallState(callState: .CONNECTING)
            Logger.log.scoped(self).s(message: "Send invite >> \(message)")
            self.playRingbackTone()
        }
        else if (self.direction == .ATTACH) {
            let attachCallOption = TxCallOptions(destinationNumber: callOptions.destinationNumber,attach: true,userVariables: callOptions.userVariables)

            
            let attachMessage = ReAttachMessage(sessionId: sessionId, sdp: sdp.sdp, callInfo: signalingCallInfo, callOptions: attachCallOption,
                                              customHeaders: self.answerCustomHeaders ?? [:]
            )
            let message = attachMessage.encode() ?? ""
            self.socket?.sendMessage(message: message)
            self.updateCallState(callState: .ACTIVE)
            Logger.log.scoped(self).s(message:"Send attach >> \(attachMessage)")
        } else {
            //Build the telnyx_rtc.answer message and send it

            let answerMessage = AnswerMessage(sessionId: sessionId, sdp: sdp.sdp, callInfo: signalingCallInfo, callOptions: callOptions,
                                              customHeaders: self.answerCustomHeaders ?? [:],
                                              trickle: self.useTrickleIce,
                                              pushWhenActive: self.pushWhenActive,
                                              pushDeviceToken: self.pushDeviceToken
            )
            let message = answerMessage.encode() ?? ""
            self.socket?.sendMessage(message: message)
            self.timingRecorder?.record(.answerSent)
            Logger.log.scoped(self).s(message:"Send answer >> \(answerMessage)")

            // Flush queued ICE candidates after sending ANSWER (for trickle ICE on answering side)
            self.peer?.flushQueuedCandidatesAfterAnswer()
        }
    }
}

// MARK: - Hanlde Verto Messages
/**
 Handle verto messages
 */
extension Call {

    internal func handleVertoMessage(message: Message,dataMessage: String,txClient:TxClient) {

        // Handle ICE restart response (updateMedia action) - this comes as result, not method
        if let result = message.result,
           let action = result["action"] as? String,
           action == "updateMedia" {
            self.handleIceRestartResponse(message: message, dataMessage: dataMessage, txClient: txClient)
            // ICE restart response already handles speaker preservation through ACM reset mechanism
            // No need for additional speaker restoration logic at the end of this method
            return
        }

        switch message.method {
        case .BYE:
            // Extract termination reason details from the message if available
            var terminationReason: CallTerminationReason? = nil
            
            if let params = message.params {
                let cause = params["cause"] as? String
                let causeCode = params["causeCode"] as? Int
                let sipCode = params["sipCode"] as? Int
                let sipReason = params["sipReason"] as? String
                let sipCallId = params["sip_call_id"] as? String
                
                // Only create a termination reason if we have at least one field
                if cause != nil || causeCode != nil || sipCode != nil || sipReason != nil || sipCallId != nil {
                    terminationReason = CallTerminationReason(
                        cause: cause,
                        causeCode: causeCode,
                        sipCode: sipCode,
                        sipReason: sipReason,
                        sipCallId: sipCallId
                    )
                }
            }
            
            // Close call with termination reason
            self.endCall(terminationReason: terminationReason, remoteBye: true)
            
            if(txClient.sendFileLogs){
                FileLogger.shared.log("Call:: BYE \(message)")
                FileLogger.shared.sendLogFile()
                txClient.sendFileLogs = false
            }
            break
        case .MEDIA:
            self.timingRecorder?.record(.earlyMedia)
            self.stopRingtone()
            self.stopRingbackTone()
            //Whenever we place a call from a client and the "Generate ring back tone" is enabled in the portal,
            //the Telnyx Cloud sends the telnyx_rtc.media Verto signaling message with an SDP.
            //The incoming SDP must be set in the caller client as the remote SDP to start listening a ringback tone
            //that is sent from the Telnyx cloud.
            if let params = message.params {
                guard let remoteSdp = params["sdp"] as? String else {
                    Logger.log.scoped(self).w(message: "Call:: .MEDIA missing SDP")
                    return
                }
                // An ANSWER that follows early media may carry no SDP, so this is when it arrives.
                self.timingRecorder?.record(.remoteSdpReceived)
                self.remoteSdp = remoteSdp
                self.streamMedia(sdp: remoteSdp)
            }
            //TODO: handle error when there's no SDP
            break

        case .ANSWER:
            self.timingRecorder?.record(.callAnsweredByRemote)
            self.stopRingtone()
            self.stopRingbackTone()
            //When the remote peer answers the call
            //Set the remote SDP into the current RTCPConnection and the call should start!
            if let params = message.params {
                if let remoteSdp = params["sdp"] as? String {
                    self.timingRecorder?.record(.remoteSdpReceived)
                    self.remoteSdp = remoteSdp
                } else {
                    Logger.log.scoped(self).w(message: "Call:: .ANSWER missing SDP")
                }
                
                // Parse Telnyx identifiers from ANSWER message
                if let telnyxSessionId = params["telnyx_session_id"] as? String,
                   let telnyxSessionUUID = UUID(uuidString: telnyxSessionId) {
                    self.telnyxSessionId = telnyxSessionUUID
                }
                
                if let telnyxLegId = params["telnyx_leg_id"] as? String,
                   let telnyxLegIdUUID = UUID(uuidString: telnyxLegId) {
                    self.telnyxLegId = telnyxLegIdUUID
                }
                
                // Parse telnyx_call_control_id (optional, for outbound call flows)
                if let telnyxCallControlId = params["telnyx_call_control_id"] as? String,
                   !telnyxCallControlId.isEmpty {
                    self.telnyxCallControlId = telnyxCallControlId
                    Logger.log.scoped(self).i(message: "Call:: Received telnyx_call_control_id in ANSWER: \(telnyxCallControlId)")
                }
                
                var customHeaders = [String:String]()
                if params["dialogParams"] is [String:Any] {
                    do {
                        
                        let dataDecoded = try JSONDecoder().decode(CustomHeaderData.self, from: dataMessage.data(using: .utf8)!)
                        dataDecoded.params.dialogParams.custom_headers.forEach { xHeader in
                            customHeaders[xHeader.name] = xHeader.value
                        }
                        print("Data Decode : \(dataDecoded)")
                    } catch {
                        print("decoding error: \(error)")
                    }
                }
                //retrieve the remote SDP from the ANSWER verto message and set it to the current RTCPconnection
                self.answered(sdp: self.remoteSdp ?? "",custumHeaders: customHeaders)
            }
            //TODO: handle error when there's no sdp
            break;

        case .RINGING:
            self.timingRecorder?.record(.remoteRinging)

            if let params = message.params {
                if let telnyxSessionId = params["telnyx_session_id"] as? String,
                   let telnyxSessionUUID = UUID(uuidString: telnyxSessionId) {
                    self.telnyxSessionId = telnyxSessionUUID
                } else {
                    Logger.log.scoped(self).w(message: "Call:: Telnyx Session ID unavailable on RINGING message")
                }

                if let telnyxLegId = params["telnyx_leg_id"] as? String,
                   let telnyxLegIdUUID = UUID(uuidString: telnyxLegId) {
                    self.telnyxLegId = telnyxLegIdUUID

                    // Preserve the backend leg identifier for call correlation.
                    self.peer?.callLegID = telnyxLegIdUUID.uuidString
                    Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Updated peer.callLegID with telnyxLegId")
                } else {
                    Logger.log.scoped(self).w(message: "Call:: Telnyx Leg ID unavailable on RINGING message")
                }
            }
            self.updateCallState(callState: .RINGING)
            break
            
        case .MODIFY:
            // Handle other MODIFY actions (hold/unhold, etc.)
            // ICE restart is handled at the beginning of the method
            break

        case .CANDIDATE:
            // Handle incoming remote ICE candidate for trickle ICE
            if let params = message.params {
                guard let candidateString = params["candidate"] as? String else {
                    Logger.log.scoped(self).w(message: "[TRICKLE-ICE] Call:: CANDIDATE message missing candidate string")
                    return
                }

                let sdpMid = params["sdpMid"] as? String
                let sdpMLineIndex = params["sdpMLineIndex"] as? Int32 ?? 0

                Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Received remote candidate - forwarding to peer")
                callReportCollector?.addLogEntry(
                    level: "info",
                    message: "Remote ICE candidate received",
                    context: sanitizedCandidateContext(
                        candidateString,
                        sdpMid: sdpMid,
                        sdpMLineIndex: Int(sdpMLineIndex)
                    )
                )
                self.peer?.handleRemoteCandidate(candidateString: candidateString, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)
            }
            break

        case .END_OF_CANDIDATES:
            // Handle end of remote candidates signal for trickle ICE
            Logger.log.scoped(self).i(message: "[TRICKLE-ICE] Call:: Received END_OF_CANDIDATES - forwarding to peer")
            callReportCollector?.addLogEntry(level: "info", message: "Remote ICE gathering complete")
            self.peer?.handleEndOfRemoteCandidates()
            break

        default:
            Logger.log.scoped(self).w(message: "TxClient:: SocketDelegate Default method")
            break
        }

        // Restore speaker state after audio session is fully configured
        // Use verification and retry logic to ensure speaker is actually restored
        if txClient.isSpeakerEnabled {
            Logger.log.scoped(self).w(message: "Speaker Enabled - will restore after audio session configuration")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak txClient] in
                guard let txClient = txClient else { return }
                Logger.log.scoped(self).i(message: "[ACM_RESET] Restoring speaker after attach/reconnect with verification")
                txClient.restoreSpeakerAfterReconnect()
            }
        }
    }
}

// MARK: - Ringtone and Ringback tone handling
extension Call {

    private func playRingtone() {
        Logger.log.scoped(self).i(message: "Call:: playRingtone()")
        guard let ringtonePlayer = self.ringTonePlayer else { return  }

        ringtonePlayer.numberOfLoops = -1 // infinite
        ringtonePlayer.play()
    }

    private func stopRingtone() {
        Logger.log.scoped(self).i(message: "Call:: stopRingtone()")
        self.ringTonePlayer?.stop()
    }

    private func playRingbackTone() {
        Logger.log.scoped(self).i(message: "Call:: playRingbackTone()")
        guard let ringbackPlayer = self.ringbackPlayer else { return  }

        ringbackPlayer.numberOfLoops = -1 // infinite
        ringbackPlayer.play()
    }

    private func stopRingbackTone() {
        Logger.log.scoped(self).i(message: "Call:: stopRingbackTone()")
        self.ringbackPlayer?.stop()
    }

    private func buildAudioPlayer(fileName: String?,fileType:SoundFileType) -> AVAudioPlayer? {
        guard let file = fileName,
              let path = Bundle.main.path(forResource: file, ofType: nil ) else {
            Logger.log.scoped(self).w(message: "Call:: buildAudioPlayer() file not found: \(fileName ?? "Unknown").")
            return nil
        }
        let url = URL(fileURLWithPath: path)
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            do {
                try AVAudioSession.sharedInstance().setCategory(AVAudioSession.Category.ambient)
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                // The host (CallKit) owns the audio session while an unanswered push
                // call is ringing, so activation may legitimately fail there. This is
                // expected noise, not a call failure: it is logged locally only and
                // never becomes a V2 error event.
                Logger.log.i(message: "Call:: buildAudioPlayer() \(fileType.rawValue) audio session activation skipped: \(error)")
            }
            return audioPlayer
        } catch{
            Logger.log.scoped(self).e(message: "Call:: buildAudioPlayer() \(fileType.rawValue) error: \(error)")
        }
        return nil
    }
}

// MARK: - ICE Connection State Monitoring
extension Call {
    
    /// Sets up automatic ICE connection state monitoring for the active call
    private func setupIceConnectionStateMonitoring() {
        Logger.log.scoped(self).i(message: "Call:: Setting up ICE connection state monitoring")
        
        // Set up callback to monitor ICE connection state changes
        self.peer?.onIceConnectionStateChange = { [weak self] newState in
            self?.callReportCollector?.addLogEntry(
                level: "info",
                message: "ICE connection state changed",
                context: [
                    "state": newState.telnyx_to_string(),
                    "previousState": self?.previousIceConnectionState.telnyx_to_string() ?? "unknown"
                ]
            )
            self?.handleIceConnectionStateTransition(from: self?.previousIceConnectionState ?? .new, to: newState)
            self?.previousIceConnectionState = newState
            if let self = self {
                self.delegate?.callIceConnectionStateUpdated(call: self, state: newState)
            }
        }
    }
    
    /// Removes automatic ICE connection state monitoring
    private func removeIceConnectionStateMonitoring() {
        Logger.log.scoped(self).i(message: "Call:: Removing ICE connection state monitoring")
        
        // Clear the callback
        self.peer?.onIceConnectionStateChange = nil
    }

    private func setupPeerConnectionStateMonitoring() {
        Logger.log.scoped(self).i(message: "Call:: Setting up peer connection state monitoring")

        self.peer?.onPeerConnectionStateChange = { [weak self] newState in
            guard let self = self else { return }

            self.callReportCollector?.addLogEntry(
                level: "info",
                message: "Peer connection state changed",
                context: [
                    "state": newState.telnyx_to_string(),
                    "previousState": self.previousPeerConnectionState.telnyx_to_string()
                ]
            )
            self.previousPeerConnectionState = newState
            self.delegate?.callPeerConnectionStateUpdated(call: self, state: newState)
        }
    }

    private func removePeerConnectionStateMonitoring() {
        Logger.log.scoped(self).i(message: "Call:: Removing peer connection state monitoring")
        self.peer?.onPeerConnectionStateChange = nil
    }
    
    /// Handles ICE connection state transitions for automatic recovery
    /// - Parameters:
    ///   - from: Previous ICE connection state
    ///   - to: New ICE connection state
    private func handleIceConnectionStateTransition(from previousState: RTCIceConnectionState, to newState: RTCIceConnectionState) {
        Logger.log.scoped(self).i(message: "Call:: ICE state transition: \(previousState.telnyx_to_string()) -> \(newState.telnyx_to_string())")
        
        // Track first successful connection
        if newState == .connected && !hasBeenConnectedBefore {
            hasBeenConnectedBefore = true
            Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: First ICE connection established - ACM reset disabled for initial connection")
        }

        // Case 2: connected -> disconnected: Reset audio buffers (only on reconnection)
        if previousState == .connected && newState == .disconnected && hasBeenConnectedBefore {
            Logger.log.scoped(self).w(message: "[ACM_RESET] Call:: ICE connection disconnected during active call - resetting audio buffers")
            
            // Save current speaker state immediately before iOS can change audio route due to network change
            let currentRoute = AVAudioSession.sharedInstance().currentRoute
            speakerStateAtNetworkChange = currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
            Logger.log.scoped(self).i(message: "Call:: Saved speaker state at network disconnect: \(speakerStateAtNetworkChange ?? false)")

            // Reset audio device module to clear accumulated buffers
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: Triggering resetAudioDeviceModule from ICE disconnect")
                self?.resetAudioDeviceWithNetworkState()
            }
        }

        // Case 3: disconnected -> connected: Reset audio buffers (only on reconnection)
        if previousState == .disconnected && newState == .connected && hasBeenConnectedBefore {
            Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: ICE connection restored after disconnect - resetting audio buffers")

            // Reset audio device module to clear accumulated buffers
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                Logger.log.scoped(self).i(message: "[ACM_RESET] Call:: Triggering resetAudioDeviceModule from ICE reconnection")
                self?.resetAudioDeviceWithNetworkState()
            }
        }
    }
    
}

// MARK: - RTT Monitoring
extension Call {
    
    /// Sets up RTT monitoring for automatic audio reset when RTT is high
    private func setupRttMonitoring() {
        Logger.log.scoped(self).i(message: "[RTT] Call:: Setting up RTT monitoring - Call state: \(callState)")

        isRttMonitoringActive = true
        lastAudioResetTime = Date.distantPast
        currentRttMs = 0.0
        
        // Set up callback to monitor RTT metrics from WebRTCStatsReporter
        self.statsReporter?.onStatsFrame = { [weak self] metrics in
            // Forward to user callback if set
            self?.onCallQualityChange?(metrics)
            // Handle RTT monitoring
            self?.handleRttMetrics(metrics: metrics)
        }
    }
    
    /// Removes RTT monitoring
    private func removeRttMonitoring() {
        Logger.log.scoped(self).i(message: "[RTT] Call:: Removing RTT monitoring")
        
        isRttMonitoringActive = false
        stopRttResetTimer()
        currentRttMs = 0.0
        
        // Restore original callback behavior (only forward to user callback)
        self.statsReporter?.onStatsFrame = { [weak self] metrics in
            self?.onCallQualityChange?(metrics)
        }
    }
    
    /// Handles RTT metrics and triggers audio reset when needed
    /// - Parameter metrics: Call quality metrics containing RTT information
    private func handleRttMetrics(metrics: CallQualityMetrics) {
        guard isRttMonitoringActive else { return }

        // Validate RTT value - ignore if invalid (inf, nan, or negative)
        guard metrics.rtt.isFinite && metrics.rtt >= 0 else {
            Logger.log.scoped(self).i(message: "[RTT] Call:: Ignoring invalid RTT value: \(metrics.rtt)")
            return
        }

        currentRttMs = metrics.rtt * 1000 // Convert to milliseconds and store

        Logger.log.scoped(self).i(message: "[RTT] Call:: Current RTT: \(String(format: "%.1f", currentRttMs))ms")

        // Case 1: RTT >= 500ms - Start timer if not already running
        if currentRttMs >= 500 {
            if rttResetTimer == nil {
                Logger.log.scoped(self).w(message: "[RTT] Call:: HIGH RTT detected: \(String(format: "%.1f", currentRttMs))ms - Starting timer")
                startRttResetTimer()
            }
        }
        // Case 2: RTT < 500ms - Stop timer
        else {
            if rttResetTimer != nil {
                Logger.log.scoped(self).i(message: "[RTT] Call:: RTT normalized: \(String(format: "%.1f", currentRttMs))ms - Stopping timer")
                stopRttResetTimer()
            }
        }
    }
    
    /// Starts a timer to reset audio in 5 seconds if RTT is still high
    private func startRttResetTimer() {
        Logger.log.scoped(self).i(message: "[RTT] Call:: Starting 5-second reset timer")

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            self.rttResetTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
                guard let self = self, self.isRttMonitoringActive else {
                    return
                }

                Logger.log.scoped(self).i(message: "[RTT] Timer fired - Current RTT: \(String(format: "%.1f", self.currentRttMs))ms")

                // Clear timer first
                self.rttResetTimer = nil

                // Only reset if RTT is still >= 1000ms
                if self.currentRttMs >= 1000 {
                    Logger.log.scoped(self).w(message: "[RTT] AUDIO RESET triggered - RTT: \(String(format: "%.1f", self.currentRttMs))ms")
                    self.resetAudioForHighRtt()

                    // Start new timer for next reset (will be handled by next RTT metric)
                    Logger.log.scoped(self).i(message: "[RTT] Timer completed, next timer will start on next high RTT metric")
                } else {
                    Logger.log.scoped(self).i(message: "[RTT] RTT normalized, timer stopped")
                }
            }
        }
    }

    /// Stops the RTT reset timer
    private func stopRttResetTimer() {
        rttResetTimer?.invalidate()
        rttResetTimer = nil
    }
    
    /// Resets audio device module due to high RTT
    private func resetAudioForHighRtt() {
        Logger.log.scoped(self).w(message: "[RTT] EXECUTING AUDIO RESET")

        // Reset audio device module
        self.peer?.resetAudioDeviceModule()

        // Update last reset time for tracking purposes
        lastAudioResetTime = Date()
    }
}
