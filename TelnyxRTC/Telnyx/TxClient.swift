//
//  TxClient.swift
//  TelnyxRTC
//
//  Created by Guillermo Battistel on 01/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import Foundation
import AVFoundation
import TelnyxWebRTC
import CallKit

// MARK: - Notification Names
public extension Notification.Name {
    static let telnyxWebSocketMessageReceived = Notification.Name("TelnyxWebSocketMessageReceived")

    /// Posted on the main queue after the SDK finishes resetting a call's audio device.
    ///
    /// The SDK resets the audio device after a network change, an ICE reconnection, sustained
    /// high round-trip time, or a call to `Call.resetAudioDevice()`, to clear audio that has
    /// built up in buffers. In `TxConfig.AudioSessionManagementMode.sdkManaged` mode the reset
    /// also reconfigures and re-activates the audio session. In `.appManaged` mode it does not,
    /// so observe this notification if you want to reset your own session's buffers.
    ///
    /// ```swift
    /// NotificationCenter.default.addObserver(forName: .telnyxAudioDeviceReset,
    ///                                        object: nil,
    ///                                        queue: .main) { _ in
    ///     try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.01)
    /// }
    /// ```
    static let telnyxAudioDeviceReset = Notification.Name("TelnyxAudioDeviceReset")
}

/// The `TelnyxRTC` client connects your application to the Telnyx backend,
/// enabling you to make outgoing calls and handle incoming calls.
///
/// ## Examples
/// ### Connect and login:
///
/// ```
/// // Initialize the client
/// let telnyxClient = TxClient()
///
/// // Register to get SDK events
/// telnyxClient.delegate = self
///
/// // Setup yor connection parameters.
///
/// // Set the login credentials and the ringtone/ringback configurations if required.
/// // Ringtone / ringback tone files are not mandatory.
/// // You can user your sipUser and password
/// let txConfigUserAndPassowrd = TxConfig(sipUser: sipUser,
///                                        password: password,
///                                        ringtone: "incoming_call.mp3",
///                                        ringBackTone: "ringback_tone.mp3",
///                                        //You can choose the appropriate verbosity level of the SDK.
///                                        //Logs are disabled by default
///                                        logLevel: .all)
///
/// // Use a JWT Telnyx Token to authenticate (recommended)
/// let txConfigToken = TxConfig(token: "MY_JWT_TELNYX_TOKEN",
///                              ringtone: "incoming_call.mp3",
///                              ringBackTone: "ringback_tone.mp3",
///                              //You can choose the appropriate verbosity level of the SDK. Logs are disabled by default
///                              logLevel: .all)
///
/// do {
///    // Connect and login
///    // Use `txConfigUserAndPassowrd` or `txConfigToken`
///    try telnyxClient.connect(txConfig: txConfigToken)
/// } catch let error {
///    print("ViewController:: connect Error \(error)")
/// }
///
/// // You can call client.disconnect() when you're done.
/// Note: you need to relese the delegate manually when you are done.
///
/// // Disconnecting and Removing listeners.
/// telnyxClient.disconnect();
///
/// // Release the delegate
/// telnyxClient.delegate = nil
///
/// ```
///
/// ### Listen TxClient delegate events.
///
/// ```
/// extension ViewController: TxClientDelegate {
///
///     func onRemoteCallEnded(callId: UUID) {
///         // Call has been removed internally.
///     }
///
///     func onSocketConnected() {
///        // When the client has successfully connected to the Telnyx Backend.
///     }
///
///     func onSocketDisconnected() {
///        // When the client from the Telnyx backend
///     }
///
///     func onClientError(error: Error)  {
///         // Something went wrong.
///     }
///
///     func onClientReady()  {
///        // You can start receiving incoming calls or
///        // start making calls once the client was fully initialized.
///     }
///
///     func onSessionUpdated(sessionId: String)  {
///        // This function will be executed when a sessionId is received.
///     }
///
///     func onIncomingCall(call: Call)  {
///        // Someone is calling you.
///     }
///
///     // You can update your UI from here base on the call states.
///     // Check that the callId is the same as your current call.
///     func onCallStateUpdated(callState: CallState, callId: UUID) {
///         DispatchQueue.main.async {
///             switch (callState) {
///             case .CONNECTING:
///                 break
///             case .RINGING:
///                 break
///             case .NEW:
///                 break
///             case .ACTIVE:
///                 break
///             case .DONE:
///                 break
///             case .HELD:
///                 break
///             }
///         }
///     }
/// }
/// ```
public class TxClient {
    /// Tracks the internal VoIP push handoff before a real incoming `Call` may exist.
    ///
    /// This state is intentionally separate from `CallState`: it coordinates socket/login/INVITE
    /// ordering for CallKit push flows, not the lifecycle of an established call object.
    /// - `loginSent` prevents `answerFromCallkit` from sending a duplicate login after the
    ///   socket-connected push path has already logged in.
    /// - `inviteReceived` prevents the post-answer INVITE timeout from firing when INVITE has
    ///   arrived but downstream call creation is still pending or delayed.
    private enum PushCallState {
        case idle
        case loginSent
        case inviteReceived
    }

    /// A CallKit answer can arrive before its VoIP push or INVITE. Keep that
    /// intent scoped to the CallKit UUID so it cannot be consumed by another
    /// call while signaling catches up.
    private struct PendingCallKitAnswer {
        let action: CXAnswerCallAction
        let headers: [String: String]
        let debug: Bool
    }

    private struct LocalHangup {
        let causeCode: CauseCode
        var byePending: Bool
    }

    // MARK: - Properties
    private static let DEFAULT_REGISTER_INTERVAL = 3.0 // In seconds
    private static let MAX_REGISTER_RETRY = 3 // Number of retry
    private static let LOCAL_HANGUPS_LIMIT = 16
    //re_connect buffer in secondds
    private static let RECONNECT_BUFFER = 1.0
    /// Keeps track of all the created calls by theirs UUIDs
    public internal(set) var calls: [UUID: Call] = [UUID: Call]()
    /// Subscribe to TxClient delegate to receive Telnyx SDK events
    public weak var delegate: TxClientDelegate?
    private var socket : Socket?

    private var pendingCallKitAnswers: [UUID: PendingCallKitAnswer] = [:]
    private let pendingCallKitAnswersLock = NSLock()
    private var endCallAction: CXEndCallAction? = nil
    private var sessionId : String?
    internal var txConfig: TxConfig?
    internal var serverConfiguration: TxServerConfiguration
    private var voiceSdkId: String? = nil
    private var voiceSdkIdRegion: Region?
    private var hasAuthenticatedSession = false
    private var isReconnectingSession = false
    internal var makeSocket: () -> Socket = { Socket() }
    private var connectionGeneration: UInt = 0
    private var disconnectTerminations: [(callId: UUID, reason: CallTerminationReason?)]?

    private func installSocket() {
        connectionGeneration &+= 1
        socket?.delegate = nil
        socket?.disconnect(reconnect: false)
        socket = makeSocket()
        socket?.delegate = self
    }

    private var loginSessionId: String? {
        isReconnectingSession && hasAuthenticatedSession ? sessionId : nil
    }

    private var registerRetryCount: Int = MAX_REGISTER_RETRY
    private var registerTimer: Timer = Timer()
    private var gatewayState: GatewayStates = .NOREG
    private var isCallFromPush: Bool = false
    private var currentCallId: UUID = UUID()
    internal var sendFileLogs: Bool = false
    private var attachCallId: String?
    internal var pendingAttachCallIdForTesting: String? { attachCallId }
    #if DEBUG
    internal func injectSignalingForTesting(socket: Socket?, sessionId: String?) {
        self.socket = socket
        self.sessionId = sessionId
    }
    #endif
    private var pushMetaData: [String:Any]?
    internal var pushTokenRegistrationStore: PushTokenRegistrationStoring = KeychainPushTokenRegistrationStore()
    /// `true` only after the app calls `connect()`. Push and anonymous logins can carry a
    /// cached token or an earlier user's config, so they must not trigger cleanup.
    internal var cleansUpStalePushToken = false
    /// Only touched from socket delegate callbacks, which all run on the main queue.
    private var pendingPushCleanup: (messageId: String, current: StoredPushTokenRegistration)?
    private let AUTH_ERROR_CODE = "-32001"
    private var reconnectTimeoutTimer: DispatchSourceTimer?
    private let reconnectQueue = DispatchQueue(label: "TelnyxClient.ReconnectQueue")
    /// Owned per client: a shared monitor let one client replace another's callback,
    /// and a cancelled `NWPathMonitor` cannot be restarted.
    let networkMonitor = NetworkMonitor()
    private var _isSpeakerEnabled: Bool = false
    private var enableQualityMetrics: Bool = false
    private var isACMResetInProgress: Bool = false
    private var pendingAnonymousLoginMessage: AnonymousLoginMessage?
    private var forceRelayForNextRecoveredCall = false
    private let forceRelayForNextRecoveredCallLock = NSLock()
    /// Local hangups are retained by signaling ID so a stale ATTACH cannot
    /// restore a call whose BYE was lost during a disconnect.
    private var localHangups: [UUID: LocalHangup] = [:]
    private var localHangupOrder: [UUID] = []

    /// AI Assistant Manager for handling AI-related functionality
    public let aiAssistantManager = AIAssistantManager()

    /// Decides whether an active call should restart ICE or use the existing
    /// reconnect/reattach path. It is intentionally client-owned because
    /// signaling health and reattach are client responsibilities.
    private lazy var signalingHealthMonitor: SignalingHealthMonitor = {
        SignalingHealthMonitor(
            isSignalingAvailable: { [weak self] in
                self?.socket?.isConnected == true
            },
            sendSignalingProbe: { [weak self] in
                guard let self = self else { return nil }
                guard self.socket?.isConnected == true else { return nil }
                let ping = Message([:], method: .PING)
                ping.jsonMessage["voice_sdk_id"] = self.voiceSdkId
                guard let encodedPing = ping.encode() else { return nil }
                self.socket?.sendMessage(message: encodedPing)
                return ping.id
            },
            startIceRestart: { [weak self] call in
                DispatchQueue.main.async {
                    call.iceRestart { success, error in
                        guard !success else { return }
                        self?.signalingHealthMonitor.iceRestartRequestDidFail(
                            for: call,
                            error: error ?? NSError(
                                domain: "SignalingHealthMonitor",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "ICE restart request failed"]
                            )
                        )
                    }
                }
            },
            shouldForceRelayForRecovery: { call, completion in
                call.shouldForceRelayForRecovery(completion: completion)
            },
            requestReattach: { [weak self] forceRelay in
                DispatchQueue.main.async {
                    self?.reconnectClient(forceRelayCandidateForRecovery: forceRelay)
                }
            }
        )
    }()

    
    // New properties for improved push flow
    private var storedTxConfig: TxConfig?
    private var storedServerConfiguration: TxServerConfiguration?
    private var pendingCallDecline: Bool = false
    private var isReconnectPendingForCallKitDecline: Bool = false
    
    // Timeout mechanism for VoIP push calls
    private var inviteTimeoutTimer: Timer?
    private var isWaitingForInviteAfterPush: Bool = false
    private var pushCallState: PushCallState = .idle
    /// Maps socket callID -> app-facing callID for push-originated calls
    /// where the two UUIDs differ.
    private var socketToAppCallId: [UUID: UUID] = [:]
    private static let INVITE_TIMEOUT_SECONDS: TimeInterval = 10.0
    internal var inviteTimeoutInterval: TimeInterval = TxClient.INVITE_TIMEOUT_SECONDS
    
    public private(set) var isSpeakerEnabled: Bool {
        get {
            return _isSpeakerEnabled
        }
        set {
            _isSpeakerEnabled = newValue
        }
    }

    /// Controls the audio device state when using CallKit integration.
    /// This property manages the WebRTC audio session activation and deactivation.
    ///
    /// When implementing CallKit, you must manually handle the audio session state:
    /// - Set to `true` in `provider(_:didActivate:)` to enable audio
    /// - Set to `false` in `provider(_:didDeactivate:)` to disable audio
    ///
    /// This helper is app-invoked and forwards activation state to WebRTC's audio unit in
    /// both audio session management modes; it never configures the audio session itself.
    /// With `TxConfig.AudioSessionManagementMode.appManaged`, setting it to `true` behaves
    /// like `enableAudioSession(audioSession:)` and setting it to `false` behaves like
    /// `disableAudioSession(audioSession:)`.
    ///
    /// Example usage with CallKit:
    /// ```swift
    /// extension CallKitProvider: CXProviderDelegate {
    ///     func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    ///         telnyxClient.isAudioDeviceEnabled = true
    ///     }
    ///
    ///     func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    ///         telnyxClient.isAudioDeviceEnabled = false
    ///     }
    /// }
    /// ```
    public var isAudioDeviceEnabled : Bool {
        get {
            return RTCAudioSession.sharedInstance().isAudioEnabled
        }
        set {
            if (self.audioSessionManagement == .appManaged) {
                if newValue {
                    forwardAppManagedAudioActivation(AVAudioSession.sharedInstance())
                } else {
                    forwardAppManagedAudioDeactivation(AVAudioSession.sharedInstance())
                }
                return
            }
            if newValue {
                RTCAudioSession.sharedInstance().audioSessionDidActivate(AVAudioSession.sharedInstance())
            } else {
                RTCAudioSession.sharedInstance().audioSessionDidDeactivate(AVAudioSession.sharedInstance())
            }
            RTCAudioSession.sharedInstance().isAudioEnabled = newValue
        }
    }

    /// The audio session ownership mode in effect for this client, derived from the
    /// configuration used to connect (or from the stored push configuration).
    /// Defaults to `TxConfig.AudioSessionManagementMode.sdkManaged` while no
    /// configuration has been provided.
    internal var audioSessionManagement: TxConfig.AudioSessionManagementMode {
        self.txConfig?.audioSessionManagement ?? self.storedTxConfig?.audioSessionManagement ?? .sdkManaged
    }
    
    /// Enables and configures the audio session for a call.
    /// This method sets up the appropriate audio configuration and activates the session.
    ///
    /// - Parameter audioSession: The AVAudioSession instance to configure
    /// - Important: This method MUST be called from the CXProviderDelegate's `provider(_:didActivate:)` callback
    ///             to properly handle audio routing when using CallKit integration.
    /// - Note: When the client is configured with `TxConfig.AudioSessionManagementMode.appManaged`,
    ///         this method does not configure or activate the session. It copies the app's
    ///         current category, mode, options and I/O buffer duration into WebRTC's audio
    ///         configuration, tells WebRTC the session is active and enables its audio unit.
    ///         In that mode WebRTC audio does not start until this method (or
    ///         `isAudioDeviceEnabled = true`) is called, so call it once your session is
    ///         configured and active.
    ///
    /// Example usage:
    /// ```swift
    /// func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    ///     print("provider:didActivateAudioSession:")
    ///     self.telnyxClient.enableAudioSession(audioSession: audioSession)
    /// }
    /// ```
    public func enableAudioSession(audioSession: AVAudioSession) {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let wasAudioEnabled = rtcAudioSession.isAudioEnabled
        if (self.audioSessionManagement == .appManaged) {
            forwardAppManagedAudioActivation(audioSession)
            return
        }
        Logger.log.i(message: "TxClient:: enabling CallKit audio session; currentlyEnabled=\(rtcAudioSession.isAudioEnabled)")
        AudioSessionOwnership.restoreSDKAudioConfigurationIfNeeded()
        setupCorrectAudioConfiguration()
        let activationSucceeded = setAudioSessionActive(true)
        if activationSucceeded && !wasAudioEnabled {
            rtcAudioSession.audioSessionDidActivate(audioSession)
        }
        Logger.log.i(message: "TxClient:: CallKit audio session enable completed; isAudioEnabled=\(rtcAudioSession.isAudioEnabled)")
    }

    /// Disables and resets the audio session.
    /// This method cleans up the audio configuration and deactivates the session.
    ///
    /// - Parameter audioSession: The AVAudioSession instance to reset
    /// - Important: This method MUST be called from the CXProviderDelegate's `provider(_:didDeactivate:)` callback
    ///             to properly clean up audio resources when using CallKit integration.
    /// - Note: When the client is configured with `TxConfig.AudioSessionManagementMode.appManaged`,
    ///         this method only tells WebRTC the session was deactivated and disables its audio
    ///         unit. It does not change the session's category or deactivate it.
    ///
    /// Example usage:
    /// ```swift
    /// func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    ///     print("provider:didDeactivateAudioSession:")
    ///     self.telnyxClient.disableAudioSession(audioSession: audioSession)
    /// }
    /// ```
    public func disableAudioSession(audioSession: AVAudioSession) {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let wasAudioEnabled = rtcAudioSession.isAudioEnabled
        if (self.audioSessionManagement == .appManaged) {
            forwardAppManagedAudioDeactivation(audioSession)
            return
        }
        Logger.log.i(message: "TxClient:: disabling CallKit audio session; currentlyEnabled=\(rtcAudioSession.isAudioEnabled)")
        if wasAudioEnabled {
            rtcAudioSession.audioSessionDidDeactivate(audioSession)
        }
        resetAudioConfiguration()
        _ = setAudioSessionActive(false)
        Logger.log.i(message: "TxClient:: CallKit audio session disable completed; isAudioEnabled=\(rtcAudioSession.isAudioEnabled)")
    }
    
    /// The current audio route configuration.
    /// This provides information about the active input and output ports.
    let currentRoute = AVAudioSession.sharedInstance().currentRoute
    
    /// Client must be registered in order to receive or place calls.
    public var isRegistered: Bool {
        get {
            return gatewayState == .REGED
        }
    }

    // MARK: - Initializers
    /// TxClient has to be instantiated.
    public init() {
        self.serverConfiguration = TxServerConfiguration()
        self.configure()
        sessionId = UUID().uuidString.lowercased()
        TxClient.setDefaultCallAudioConfiguration()
        // Start monitoring audio route changes
        setupAudioRouteChangeMonitoring()

        networkMonitor.cellularRadioMonitor.onObservation = { [weak self] context in
            Logger.log.i(message: "[CELLULAR-RADIO] \(context)")
            guard let self = self else { return }
            let radioGeneration = self.networkMonitor.cellularRadioMonitor.recoveryGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                for call in self.calls.values {
                    call.recordCellularRadioObservation(context)
                }
                guard self.networkMonitor.cellularRadioMonitor.canRecover(generation: radioGeneration) else { return }
                switch context["kind"] as? String {
                case "dataServiceChanged":
                    // Switching the data line (dual SIM) changes the IP address, so the
                    // socket cannot survive it: reconnect/reattach like a path change.
                    guard self.calls.values.contains(where: { $0.callState == .ACTIVE || $0.callState == .HELD }),
                          !self.calls.values.contains(where: {
                              if case .RECONNECTING = $0.callState { return true }
                              return false
                          }) else { return }
                    self.signalingHealthMonitor.networkPathDidChange()
                    self.reconnectClient()
                case "radioTechnologyChanged":
                    // Often keeps the IP address and media path (e.g. LTE <-> 5G NSA).
                    // The health monitor probes signaling and restarts ICE or
                    // reattaches only on evidence that the call is broken.
                    guard let call = self.calls.values.first(where: { $0.callState == .ACTIVE })
                            ?? self.calls.values.first(where: { $0.callState == .HELD }) else { return }
                    self.signalingHealthMonitor.cellularRadioTechnologyDidChange(for: call)
                default:
                    return
                }
            }
        }

        // Set up a closure to handle network state changes
        networkMonitor.onNetworkStateChange = { [weak self] state in
            guard let self = self else { return }

            DispatchQueue.main.async {
                switch state {
                case .wifi:
                    Logger.log.i(message: "Connected to Wi-Fi")
                    if self.isCallsActive {
                        self.signalingHealthMonitor.networkPathDidChange()
                    }
                    self.reconnectClient()
                case .cellular, .vpn:
                    Logger.log.i(message: "Connected to Cellular")
                    if self.isCallsActive {
                        self.signalingHealthMonitor.networkPathDidChange()
                    }
                    self.reconnectClient()
                case .noConnection:
                    let generation = self.connectionGeneration
                    if !self.isCallsActive {
                        self.delegate?.onSocketDisconnected()
                        guard self.connectionGeneration == generation else { return }
                    }
                    Logger.log.e(message: "No network connection")
                    self.socket?.isConnected = false
                    self.updateActiveCallsState(callState: CallState.DROPPED(reason: .networkLost))
                    guard self.connectionGeneration == generation else { return }
                    // Only start reconnect timeout if there are active calls
                    if self.isCallsActive {
                        self.startReconnectTimeout()
                    }
                }
            }
        }

        networkMonitor.startMonitoring()
    }

    /// Deinitializer to ensure proper cleanup of resources
    deinit {
        failAllPendingCallKitAnswers()

        // Cancel reconnect timeout timer if it exists
        reconnectTimeoutTimer?.cancel()
        reconnectTimeoutTimer = nil
        
        // Stop network monitoring
        networkMonitor.stopMonitoring()
        
        // Remove audio route change observer
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        
        // Remove ACM reset observers
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name(InternalConfig.NotificationNames.acmResetStarted), object: nil)
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted), object: nil)
        
        Logger.log.i(message: "TxClient deinitialized")
    }
    
    /// Sets up monitoring for audio route changes (e.g., headphones connected/disconnected, 
    /// Bluetooth device connected/disconnected).
    ///
    /// This method registers for AVAudioSession route change notifications to:
    /// - Track when audio devices are connected or disconnected
    /// - Monitor changes in the active audio output
    /// - Update the speaker state accordingly
    private func setupAudioRouteChangeMonitoring() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil)
        
        // Add observer for ACM reset start to ignore audio route changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleACMResetStarted),
            name: NSNotification.Name(InternalConfig.NotificationNames.acmResetStarted),
            object: nil)

        // Add observer for ACM reset completion to restore speakerphone state
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleACMResetCompleted),
            name: NSNotification.Name(InternalConfig.NotificationNames.acmResetCompleted),
            object: nil)
    }
    
    /// Handles audio route change notifications from the system.
    ///
    /// This method processes audio route changes and:
    /// - Updates the internal speaker state
    /// - Notifies observers about audio route changes
    /// - Manages audio routing between available outputs
    ///
    /// The method posts an AudioRouteChanged notification with:
    /// - isSpeakerEnabled: Whether the built-in speaker is active
    /// - outputPortType: The type of the current audio output port
    ///
    /// Common route change reasons handled:
    /// - .categoryChange: Audio session category was changed
    /// - .override: Route was overridden by the system or user
    /// - .routeConfigurationChange: Available routes were changed
    ///
    /// @objc attribute is required for NotificationCenter selector
    @objc private func handleAudioRouteChange(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }

        let session = AVAudioSession.sharedInstance()
        let currentRoute = session.currentRoute

        // Ensure we have at least one output port
        guard let output = currentRoute.outputs.first else {
            return
        }

        Logger.log.i(message: "[ACM_RESET] TxClient:: Audio route changed: \(output.portType), reason: \(reason), isACMResetInProgress: \(isACMResetInProgress)")

        // Ignore audio route changes during ACM reset to prevent state desynchronization
        if isACMResetInProgress {
            Logger.log.i(message: "[ACM_RESET] TxClient:: Ignoring audio route change during ACM reset")
            return
        }

        switch reason {
            case .categoryChange, .override, .routeConfigurationChange:
                // Update internal speaker state based on current output
                let isSpeaker = output.portType == .builtInSpeaker
                _isSpeakerEnabled = isSpeaker

                // Notify observers about the route change
                NotificationCenter.default.post(
                    name: NSNotification.Name(InternalConfig.NotificationNames.audioRouteChanged),
                    object: nil,
                    userInfo: [
                        "isSpeakerEnabled": isSpeaker,
                        "outputPortType": output.portType
                    ]
                )
            default:
                break
        }
    }
    
    /// Handles ACM reset started notification to prevent audio route change interference.
    ///
    /// This method sets a flag to ignore audio route changes during the ACM reset process
    /// to prevent the internal speaker state from being incorrectly updated.
    ///
    /// - Parameter notification: The notification indicating ACM reset has started
    @objc private func handleACMResetStarted(_ notification: Notification) {
        Logger.log.i(message: "[ACM_RESET] TxClient:: ACM reset started - will ignore audio route changes")
        isACMResetInProgress = true
    }

    /// Handles ACM reset completion notifications and restores speakerphone state if needed.
    ///
    /// This method is called when the AudioDeviceModule reset is completed and the speakerphone
    /// state needs to be restored to prevent the ACM reset from disabling speakerphone mode.
    ///
    /// - Parameter notification: The notification containing restoration information
    @objc private func handleACMResetCompleted(_ notification: Notification) {
        Logger.log.i(message: "[ACM_RESET] TxClient:: Received ACM reset completion notification")

        guard let userInfo = notification.userInfo,
              let restoreSpeakerphone = userInfo["restoreSpeakerphone"] as? Bool else {
            Logger.log.w(message: "[ACM_RESET] TxClient:: Notification missing userInfo or restoreSpeakerphone flag")
            // Re-enable audio route monitoring even if notification is malformed
            isACMResetInProgress = false
            return
        }

        Logger.log.i(message: "[ACM_RESET] TxClient:: Should restore speaker: \(restoreSpeakerphone)")

        // Re-enable audio route change monitoring first
        isACMResetInProgress = false
        Logger.log.i(message: "[ACM_RESET] TxClient:: Audio route change monitoring re-enabled")

        // Restore speaker if it was active before the reset
        if restoreSpeakerphone {
            Logger.log.i(message: "[ACM_RESET] TxClient:: Starting speaker restoration with verification")
            restoreSpeakerWithVerification(maxAttempts: 5)
        } else {
            Logger.log.i(message: "[ACM_RESET] TxClient:: Speaker was not active before reset, no restoration needed")
        }
    }

    /// Restores speaker with verification and retry logic
    /// This ensures the speaker is actually active after ACM reset, even if iOS tries to revert it
    /// - Parameter maxAttempts: Maximum number of attempts to restore speaker (default: 5)
    /// - Parameter attempt: Current attempt number (used internally for recursion)
    private func restoreSpeakerWithVerification(maxAttempts: Int = 5, attempt: Int = 1) {
        Logger.log.i(message: "[ACM_RESET] TxClient:: Speaker restoration attempt \(attempt)/\(maxAttempts)")

        // Call setSpeaker to activate speaker
        setSpeaker()

        // Wait a bit for iOS to process the change
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self else { return }

            // Verify if speaker is actually active
            let currentRoute = AVAudioSession.sharedInstance().currentRoute
            let isSpeakerActive = currentRoute.outputs.contains { $0.portType == .builtInSpeaker }

            if isSpeakerActive {
                Logger.log.i(message: "[ACM_RESET] TxClient:: Speaker successfully restored and verified on attempt \(attempt)")
            } else if attempt < maxAttempts {
                Logger.log.w(message: "[ACM_RESET] TxClient:: Speaker not active after attempt \(attempt), retrying...")
                // Retry with next attempt
                self.restoreSpeakerWithVerification(maxAttempts: maxAttempts, attempt: attempt + 1)
            } else {
                Logger.log.e(message: "[ACM_RESET] TxClient:: Failed to restore speaker after \(maxAttempts) attempts")
            }
        }
    }

    /// Public method to restore speaker after reconnection with verification and retry
    /// This is called from Call.swift after attach/reconnect to ensure speaker state is preserved
    internal func restoreSpeakerAfterReconnect() {
        Logger.log.i(message: "[ACM_RESET] TxClient:: restoreSpeakerAfterReconnect() - Starting speaker restoration")
        restoreSpeakerWithVerification(maxAttempts: 5)
    }

    // MARK: - Connection handling
    /// Connects to the iOS cloglient to the Telnyx signaling server using the desired login credentials.
    /// - Parameters:
    ///   - txConfig: The desired login credentials. See TxConfig docummentation for more information.
    ///   - serverConfiguration: (Optional) To define a custom `signaling server` and `TURN/ STUN servers`. As default we use the internal Telnyx Production servers.
    /// - Throws: TxConfig parameters errors
    public func connect(txConfig: TxConfig,
                        serverConfiguration: TxServerConfiguration = TxServerConfiguration()) throws {
        try txConfig.validateParams()
        cleansUpStalePushToken = true
        resetPushVariables()
        try startConnection(txConfig: txConfig, serverConfiguration: serverConfiguration)
    }

    private func startConnection(txConfig: TxConfig,
                                 serverConfiguration: TxServerConfiguration,
                                 reconnecting: Bool = false) throws {
        Logger.log.i(message: "TxClient:: connect()")
        //Check connetion parameters
        try txConfig.validateParams()
        self.registerRetryCount = TxClient.MAX_REGISTER_RETRY
        self.gatewayState = .NOREG
        self.txConfig = txConfig

        self.serverConfiguration = serverConfigurationForConnection(serverConfiguration, reconnecting: reconnecting)
        installSocket()
        self.aiAssistantManager.setSocket(self.socket)
        self.socket?.connect(signalingServer: self.serverConfiguration.signalingServer)
    }
    
    
    private func connectFromPush(txConfig: TxConfig,
                                 serverConfiguration: TxServerConfiguration = TxServerConfiguration()) throws {
        Logger.log.i(message: "TxClient:: connect from_push")
        //Check connetion parameters
        try txConfig.validateParams()
        self.registerRetryCount = TxClient.MAX_REGISTER_RETRY
        self.gatewayState = .NOREG
        self.txConfig = txConfig


        var pushConfiguration = serverConfiguration
        pushConfiguration.pushMetaData = self.pushMetaData
        self.serverConfiguration = serverConfigurationForConnection(pushConfiguration)

        Logger.log.i(message: "TxClient:: serverConfiguration server: [\(self.serverConfiguration.signalingServer)] ICE Servers [\(self.serverConfiguration.webRTCIceServers)]")
        installSocket()
        self.aiAssistantManager.setSocket(self.socket)
        self.socket?.connect(signalingServer: self.serverConfiguration.signalingServer)
    }

    /// Only a genuine reconnect can reuse a server-issued session identity.
    /// A new push is authoritative, including when its call lives in another region.
    internal func serverConfigurationForConnection(
        _ configuration: TxServerConfiguration,
        reconnecting: Bool = false
    ) -> TxServerConfiguration {
        let regionUnchanged = voiceSdkIdRegion == configuration.region
        let environmentUnchanged = serverConfiguration.environment == configuration.environment
        let canResume = reconnecting && hasAuthenticatedSession && regionUnchanged && environmentUnchanged
        isReconnectingSession = canResume

        if canResume {
            // Once authenticated, resume the server-confirmed routing identity,
            // not the original push hint if the server selected a different target.
            return configuration.replacingVoiceSdkId(voiceSdkId)
        }

        if let pushedVoiceSdkId = configuration.pushMetaData?["voice_sdk_id"] as? String,
           !pushedVoiceSdkId.isEmpty {
            // Pending-push routing is not an existing session resume.
            sessionId = nil
            hasAuthenticatedSession = false
            voiceSdkId = pushedVoiceSdkId
            voiceSdkIdRegion = configuration.region
            return configuration.replacingVoiceSdkId(pushedVoiceSdkId)
        }

        voiceSdkId = nil
        voiceSdkIdRegion = nil
        sessionId = nil
        hasAuthenticatedSession = false
        return configuration.replacingVoiceSdkId(nil, clearPushMetadata: true)
    }
    
    /// Connects only the socket without performing login - used for improved push flow
    private func connectSocketOnly(serverConfiguration: TxServerConfiguration) throws {
        Logger.log.i(message: "TxClient:: connectSocketOnly - connecting socket without login")
        self.registerRetryCount = TxClient.MAX_REGISTER_RETRY
        self.gatewayState = .NOREG
        if self.txConfig == nil {
            self.txConfig = storedTxConfig
        }
        self.serverConfiguration = serverConfigurationForConnection(serverConfiguration)

        Logger.log.i(message: "TxClient:: serverConfiguration server: [\(self.serverConfiguration.signalingServer)] ICE Servers [\(self.serverConfiguration.webRTCIceServers)]")
        cleansUpStalePushToken = false
        installSocket()
        self.socket?.connect(signalingServer: self.serverConfiguration.signalingServer)
    }
    
    /// Performs login with stored configuration and optional decline_push parameter
    private func performLogin(declinePush: Bool = false) {
        guard let storedConfig = storedTxConfig else {
            Logger.log.e(message: "TxClient:: performLogin - No stored config available")
            if declinePush {
                cleanupPendingCallKitDecline(reason: "missing stored config during decline_push login")
            }
            return
        }
        
        // Set the stored config as current config
        self.txConfig = storedConfig
        
        // Get push token and push provider if available
        let pushToken = storedConfig.pushNotificationConfig?.pushDeviceToken
        let pushProvider = storedConfig.pushNotificationConfig?.pushNotificationProvider

        //Login into the signaling server
        if let token = storedConfig.token {
            Logger.log.i(message: "TxClient:: performLogin with Token, declinePush: \(declinePush)")
            let vertoLogin = LoginMessage(token: token,
                                        pushDeviceToken: pushToken,
                                        pushNotificationProvider: pushProvider,
                                        startFromPush: self.isCallFromPush,
                                        pushEnvironment: storedConfig.pushEnvironment,
                                        sessionId: self.loginSessionId,
                                        declinePush: declinePush,
                                        enableMissedCallNotifications: storedConfig.enableMissedCallNotifications,
                                        pushWhenActive: storedConfig.pushWhenActive)
            self.socket?.sendMessage(message: vertoLogin.encode())
        } else {
            Logger.log.i(message: "TxClient:: performLogin with SIP User and Password, declinePush: \(declinePush)")
            guard let sipUser = storedConfig.sipUser else {
                if declinePush {
                    cleanupPendingCallKitDecline(reason: "missing SIP user during decline_push login")
                }
                return
            }
            guard let password = storedConfig.password else {
                if declinePush {
                    cleanupPendingCallKitDecline(reason: "missing SIP password during decline_push login")
                }
                return
            }
            let vertoLogin = LoginMessage(user: sipUser,
                                        password: password,
                                        pushDeviceToken: pushToken,
                                        pushNotificationProvider: pushProvider,
                                        startFromPush: self.isCallFromPush,
                                        pushEnvironment: storedConfig.pushEnvironment,
                                        sessionId: self.loginSessionId,
                                        declinePush: declinePush,
                                        enableMissedCallNotifications: storedConfig.enableMissedCallNotifications,
                                        pushWhenActive: storedConfig.pushWhenActive)
            self.socket?.sendMessage(message: vertoLogin.encode())
        }
        
        if declinePush {
            // Create a termination reason for local hangup
            // Use USER_BUSY
            let terminationReason = CallTerminationReason(
                cause: ByeMessage.getCauseFromCode(causeCode: CauseCode.USER_BUSY),
                causeCode: CauseCode.USER_BUSY.rawValue
            )
            
            let decliningSocket = self.socket
            let declineGeneration = connectionGeneration
            let decliningCallId = currentCallId
            retirePushPlaceholder(callId: decliningCallId, reason: terminationReason)
            self.delegate?.onCallStateUpdated(callState: .DONE(reason: terminationReason), callId: decliningCallId)

            // The delegate can start another push before this callback returns.
            guard connectionGeneration == declineGeneration, currentCallId == decliningCallId else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self, weak decliningSocket] in
                guard let self, let decliningSocket, self.socket === decliningSocket,
                      self.connectionGeneration == declineGeneration,
                      self.currentCallId == decliningCallId else { return }
                Logger.log.i(message: "TxClient:: performLogin - Disconnecting socket after decline_push login")
                // Reset push variables after decline_push login is complete
                self.resetPushVariables()
                self.disconnect()
            }
        }
    }

    /// Disconnects the TxClient from the Telnyx signaling server.
    public func disconnect() {
        Logger.log.i(message: "TxClient:: disconnect()")
        connectionGeneration &+= 1
        let disconnectGeneration = connectionGeneration
        self.registerRetryCount = TxClient.MAX_REGISTER_RETRY
        self.gatewayState = .NOREG

        // Retire every call on the old transport before publishing terminal callbacks.
        // Hangup removes calls from the live dictionary.
        let disconnectingCalls = Array(self.calls.values)
        disconnectTerminations = []
        for call in disconnectingCalls {
            call.hangup()
        }
        let terminations = disconnectTerminations ?? []
        disconnectTerminations = nil
        self.calls.removeAll()
        self.socketToAppCallId.removeAll()
        self.stopReconnectTimeout()
        self.stopInviteTimeout()

        // NOTE: The AVAudioSession.routeChangeNotification observer registered in
        // `setupAudioRouteChangeMonitoring()` is intentionally NOT removed here.
        // Disconnect/reconnect cycles re-use the same TxClient instance and need
        // audio-route tracking to remain wired across calls to `connect()` (which
        // does not re-register the observer). Removing the observer in `disconnect()`
        // caused the speaker / audio-route state to stop tracking route changes
        // after every disconnect (see IOS-C26 / VSDK-337). Observer cleanup is
        // exclusively handled in `deinit`.
        resetPushVariables()
        voiceSdkId = nil
        voiceSdkIdRegion = nil
        hasAuthenticatedSession = false
        isReconnectingSession = false
        sessionId = nil
        // Prevent an old transport's asynchronous close from clearing a newer push.
        socket?.delegate = nil
        socket?.disconnect(reconnect: false)
        socket = nil
        if !terminations.isEmpty {
            self._isSpeakerEnabled = false
        }
        self.aiAssistantManager.clearAllData()

        for (callId, reason) in terminations {
            delegate?.onCallStateUpdated(callState: .DONE(reason: reason), callId: callId)
            delegate?.onRemoteCallEnded(callId: callId, reason: reason)
        }
        guard connectionGeneration == disconnectGeneration else { return }
        delegate?.onSocketDisconnected()
    }

    private var isCallsActive: Bool {
        !self.calls.filter { 
            if case .DONE = $0.value.callState {
                return false
            }
            return $0.value.callState != .NEW
        }.isEmpty
    }

    /// To check if TxClient is connected to Telnyx server.
    /// - Returns: `true` if TxClient socket is connected, `false` otherwise.
    public func isConnected() -> Bool {
        guard let isConnected = socket?.isConnected else { return false }
        return isConnected
    }
    
    /// Answers an incoming call from CallKit and manages the active call flow.
    ///
    /// This method should be called from the CXProviderDelegate's `provider(_:perform:)` method
    /// when handling a `CXAnswerCallAction`. It properly integrates with CallKit to answer incoming calls.
    ///
    /// ### Examples:
    /// ```swift
    /// extension CallKitProvider: CXProviderDelegate {
    ///     func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    ///         // Basic answer
    ///         telnyxClient.answerFromCallkit(answerAction: action)
    ///
    ///         // Answer with custom headers and debug mode
    ///         telnyxClient.answerFromCallkit(
    ///             answerAction: action,
    ///             customHeaders: ["X-Custom-Header": "Value"],
    ///             debug: true
    ///         )
    ///     }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - answerAction: The `CXAnswerCallAction` provided by CallKit's provider delegate.
    ///   - customHeaders: (optional) Custom Headers to be passed over webRTC Messages.
    ///     Headers should be in the format `X-key:Value` where `X-` prefix is required for custom headers.
    ///     When calling AI Agents, headers with the `X-` prefix will be mapped to dynamic variables
    ///     (e.g., `X-Account-Number` becomes `{{account_number}}`). Hyphens in header names are
    ///     converted to underscores in variable names.
    ///   - debug: (optional) Enable debug mode for call quality metrics and WebRTC statistics.
    ///     When enabled, real-time call quality metrics will be available through the call's `onCallQualityChange` callback.
    public func answerFromCallkit(answerAction: CXAnswerCallAction,
                                  customHeaders: [String:String] = [:],
                                  debug: Bool = false) {
        Logger.log.i(message: "TxClient:: answerFromCallkit - started for callId: \(String(describing: answerAction.callUUID))")

        // A push placeholder can exist in `calls` before its real INVITE. Keep
        // push handling ahead of the normal-call lookup so we do not attempt to
        // answer that placeholder's empty SDP.
        if isCallFromPush {
            storePendingCallKitAnswer(
                PendingCallKitAnswer(action: answerAction,
                                     headers: customHeaders,
                                     debug: debug)
            )

            // An action for another UUID must not log in or mutate the current
            // push. It remains isolated until its own signaling arrives or
            // CallKit completes it.
            guard answerAction.callUUID == currentCallId else {
                Logger.log.i(message: "TxClient:: answerFromCallkit - Stored answer for unrelated call \(answerAction.callUUID)")
                return
            }

            Logger.log.i(message: "TxClient:: answerFromCallkit - Call initiated by push notification")
            self.enableQualityMetrics = debug

            if isConnected() {
                if pushCallState == .loginSent {
                    Logger.log.i(message: "TxClient:: answerFromCallkit - Push login already sent, waiting for INVITE")
                } else {
                    Logger.log.i(message: "TxClient:: answerFromCallkit - Socket connected, performing login with decline_push: false")
                    performLogin(declinePush: false)
                    pushCallState = .loginSent
                }
            } else {
                Logger.log.i(message: "TxClient:: answerFromCallkit - Socket not connected, connecting first")
                guard let storedServerConfiguration else {
                    Logger.log.e(message: "TxClient:: answerFromCallkit missing stored server configuration")
                    failPendingCallKitAnswer(for: answerAction.callUUID)
                    return
                }
                do {
                    try connectSocketOnly(serverConfiguration: storedServerConfiguration)
                    // Login will happen in onSocketConnected.
                } catch let error {
                    Logger.log.e(message: "TxClient:: answerFromCallkit connect error \(error.localizedDescription)")
                    failPendingCallKitAnswer(for: answerAction.callUUID)
                }
            }
            return
        }

        // If already connected and there's a pending INVITE, immediately accept the call
        if let currentCall = self.calls[answerAction.callUUID] {
            let generation = connectionGeneration
            failPendingCallKitAnswer(for: answerAction.callUUID)
            guard connectionGeneration == generation, calls[answerAction.callUUID] === currentCall else {
                answerAction.fail()
                return
            }
            currentCall.answer(customHeaders: customHeaders,
                               debug: debug) { [weak self] answered in
                guard let self else { return }
                if answered {
                    answerAction.fulfill()
                    Logger.log.i(message: "answered from callkit")
                } else {
                    answerAction.fail()
                }
                // A newer push may have started while SDP was generated. Only
                // reset transport state when this is still the current call.
                if self.connectionGeneration == generation && self.currentCallId == answerAction.callUUID {
                    self.resetPushVariables()
                }
            }
            return
        }

        storePendingCallKitAnswer(
            PendingCallKitAnswer(action: answerAction,
                                 headers: customHeaders,
                                 debug: debug)
        )
        Logger.log.i(message: "TxClient:: answerFromCallkit - Stored early answer for \(answerAction.callUUID)")
    }

    private func storePendingCallKitAnswer(_ pendingAnswer: PendingCallKitAnswer) {
        pruneCompletedOrExpiredPendingCallKitAnswers()

        pendingCallKitAnswersLock.lock()
        let replaced = pendingCallKitAnswers.updateValue(
            pendingAnswer,
            forKey: pendingAnswer.action.callUUID
        )
        pendingCallKitAnswersLock.unlock()

        if let replaced,
           replaced.action !== pendingAnswer.action,
           !replaced.action.isComplete {
            replaced.action.fail()
        }
    }

    private func pendingCallKitAnswer(for callId: UUID) -> PendingCallKitAnswer? {
        pruneCompletedOrExpiredPendingCallKitAnswers()
        pendingCallKitAnswersLock.lock()
        defer { pendingCallKitAnswersLock.unlock() }
        return pendingCallKitAnswers[callId]
    }

    private func takePendingCallKitAnswer(for callId: UUID) -> PendingCallKitAnswer? {
        pruneCompletedOrExpiredPendingCallKitAnswers()
        return removePendingCallKitAnswer(for: callId)
    }

    private func removePendingCallKitAnswer(for callId: UUID) -> PendingCallKitAnswer? {
        pendingCallKitAnswersLock.lock()
        defer { pendingCallKitAnswersLock.unlock() }
        return pendingCallKitAnswers.removeValue(forKey: callId)
    }

    private func failPendingCallKitAnswer(for callId: UUID) {
        if let pendingAnswer = removePendingCallKitAnswer(for: callId), !pendingAnswer.action.isComplete {
            pendingAnswer.action.fail()
        }
    }

    private func pruneCompletedOrExpiredPendingCallKitAnswers(now: Date = Date()) {
        pendingCallKitAnswersLock.lock()
        let staleCallIds = pendingCallKitAnswers.compactMap { callId, pendingAnswer in
            pendingAnswer.action.isComplete || pendingAnswer.action.timeoutDate <= now
                ? callId
                : nil
        }
        let staleAnswers = staleCallIds.compactMap {
            pendingCallKitAnswers.removeValue(forKey: $0)
        }
        pendingCallKitAnswersLock.unlock()

        for pendingAnswer in staleAnswers where !pendingAnswer.action.isComplete {
            pendingAnswer.action.fail()
        }
    }

    private func failAllPendingCallKitAnswers() {
        pendingCallKitAnswersLock.lock()
        let pendingAnswers = Array(pendingCallKitAnswers.values)
        pendingCallKitAnswers.removeAll()
        pendingCallKitAnswersLock.unlock()

        for pendingAnswer in pendingAnswers where !pendingAnswer.action.isComplete {
            pendingAnswer.action.fail()
        }
    }

#if DEBUG
    internal var currentCallIdForTesting: UUID {
        currentCallId
    }

    internal var hasPendingAnswerActionForTesting: Bool {
        pruneCompletedOrExpiredPendingCallKitAnswers()
        pendingCallKitAnswersLock.lock()
        defer { pendingCallKitAnswersLock.unlock() }
        return !pendingCallKitAnswers.isEmpty
    }

    internal func hasPendingAnswerActionForTesting(callId: UUID) -> Bool {
        pendingCallKitAnswer(for: callId) != nil
    }

    internal func prunePendingAnswerActionsForTesting(now: Date) {
        pruneCompletedOrExpiredPendingCallKitAnswers(now: now)
    }
#endif

    private func clearPushRoutingMetadata() {
        pushMetaData = nil
        serverConfiguration = serverConfiguration.replacingVoiceSdkId(nil, clearPushMetadata: true)
        storedServerConfiguration = nil
    }

    private func resetPushVariables() {
        clearPushRoutingMetadata()
        attachCallId = nil
        endCallAction = nil
        storedTxConfig = nil
        storedServerConfiguration = nil
        pendingCallDecline = false
        isReconnectPendingForCallKitDecline = false
        isCallFromPush = false
        pushCallState = .idle
        stopInviteTimeout()
        isWaitingForInviteAfterPush = false
    }

    private func cleanupPendingCallKitDecline(reason: String) {
        guard pendingCallDecline || endCallAction != nil else { return }
        Logger.log.i(message: "TxClient:: cleanupPendingCallKitDecline - \(reason)")
        resetPushVariables()
    }

    private func failEndCallAction(_ endAction: CXEndCallAction) {
        resetPushVariables()
        endAction.fail()
    }
    
    /// Starts the INVITE timeout timer for VoIP push calls
    private func startInviteTimeout() {
        if pushCallState == .inviteReceived {
            Logger.log.i(message: "TxClient:: Skipping INVITE timeout - INVITE already received for VoIP push call")
            return
        }

        stopInviteTimeout() // Ensure any existing timer is stopped
        
        Logger.log.i(message: "TxClient:: Starting INVITE timeout timer (\(inviteTimeoutInterval) seconds)")
        isWaitingForInviteAfterPush = true
        
        // VSUP-308: snapshot the call this timer belongs to. A delayed expiry must not
        // terminate a newer call that already replaced this one (e.g. the next push
        // arriving before the stale timer fires).
        let timedOutCallId = currentCallId
        let inviteGeneration = connectionGeneration
        inviteTimeoutTimer = Timer.scheduledTimer(withTimeInterval: inviteTimeoutInterval, repeats: false) { [weak self] _ in
            guard let self, self.connectionGeneration == inviteGeneration else { return }
            self.handleInviteTimeout(timedOutCallId: timedOutCallId)
        }
    }
    
    /// Stops the INVITE timeout timer
    private func stopInviteTimeout() {
        inviteTimeoutTimer?.invalidate()
        inviteTimeoutTimer = nil
        isWaitingForInviteAfterPush = false
    }
    
    /// Handles the timeout when no INVITE is received after accepting a VoIP push call
    private func handleInviteTimeout(timedOutCallId capturedCallId: UUID? = nil) {
        // VSUP-308: ignore a timer that was armed for a call that is no longer the
        // current one, so a delayed expiry cannot terminate a newer call's state.
        if let capturedCallId = capturedCallId, capturedCallId != currentCallId {
            Logger.log.i(message: "TxClient:: INVITE timeout ignored - timer was started for call \(capturedCallId), current call is \(currentCallId)")
            return
        }
        Logger.log.w(message: "TxClient:: INVITE timeout - No INVITE received within \(inviteTimeoutInterval) seconds after attachCalls")
        let timedOutCallId = capturedCallId ?? currentCallId
        
        // Create the termination reason as specified in the ticket
        let terminationReason = CallTerminationReason(
            cause: "ORIGINATOR_CANCEL",
            causeCode: 487,
            sipCode: 487,
            sipReason: "Request Terminated"
        )
        
        finishFailedPush(callId: timedOutCallId, reason: terminationReason)
    }

    private func finishFailedPush(callId: UUID?, reason: CallTerminationReason) {
        let generation = connectionGeneration
        let pushCallId = currentCallId
        attachCallId = nil
        stopInviteTimeout()

        // Capture only the old CallKit action. A delegate may register a new
        // action, including for the same UUID, while handling termination.
        if let callId {
            retirePushPlaceholder(callId: callId, reason: reason)
        }
        let pendingAnswer = callId.flatMap { removePendingCallKitAnswer(for: $0) }
        defer {
            if let pendingAnswer, !pendingAnswer.action.isComplete {
                pendingAnswer.action.fail()
            }
            if connectionGeneration == generation && currentCallId == pushCallId {
                resetPushVariables()
            }
        }

        guard let callId, connectionGeneration == generation, currentCallId == pushCallId else { return }
        delegate?.onRemoteCallEnded(callId: callId, reason: reason)
        guard connectionGeneration == generation, currentCallId == pushCallId else { return }
        delegate?.onCallStateUpdated(callState: .DONE(reason: reason), callId: callId)
    }

    private func retirePushPlaceholder(callId: UUID, reason: CallTerminationReason) {
        // Remove the unanswered placeholder before app code can disconnect
        // and hang it up again. A live call is handled by its own lifecycle.
        guard let placeholder = calls[callId], placeholder.direction == .ATTACH,
              placeholder.remoteSdp == "" else { return }
        calls.removeValue(forKey: callId)
        placeholder.delegate = nil
        placeholder.endCall(terminationReason: reason)
    }

    /// To end and control callKit active and conn
    public func endCallFromCallkit(endAction: CXEndCallAction,
                                   callId: UUID? = nil) {
        Logger.log.i(message: "TxClient:: endCallFromCallkit - started for callID \(String(describing: endAction.callUUID))")

        failPendingCallKitAnswer(for: endAction.callUUID)
        self.endCallAction = endAction
        
        // Check if the call was initiated by a push notification
        if isCallFromPush {
            Logger.log.i(message: "TxClient:: endCallFromCallkit - Call initiated by push notification, sending decline_push")
            self.pendingCallDecline = true
            self.currentCallId = callId ?? endAction.callUUID

            // Send a login message with decline_push: true to silently reject the call
            if isConnected() {
                Logger.log.i(message: "TxClient:: endCallFromCallkit - Socket connected, performing login with decline_push: true")
                let generation = connectionGeneration
                let decliningCallId = currentCallId
                performLogin(declinePush: true)
                guard connectionGeneration == generation, currentCallId == decliningCallId,
                      self.endCallAction === endAction else {
                    endAction.fulfill()
                    return
                }
            } else {
                Logger.log.i(message: "TxClient:: endCallFromCallkit - Socket not connected, connecting first")
                guard let storedServerConfiguration = storedServerConfiguration else {
                    Logger.log.e(message: "TxClient:: endCallFromCallkit missing stored server configuration")
                    failEndCallAction(endAction)
                    return
                }

                do {
                    try connectSocketOnly(serverConfiguration: storedServerConfiguration)
                    // Login with decline_push will happen in onSocketConnected
                    // Note: resetPushVariables() will be called after decline_push login is sent
                } catch let error {
                    Logger.log.e(message: "TxClient:: endCallFromCallkit connect error \(error.localizedDescription)")
                    failEndCallAction(endAction)
                    return
                }
            }
            
            // Remove pending call from internal list
            if let callUUID = endAction.callUUID as UUID?,
               let call = self.calls[callUUID] {
                // Clean up reverse mapping if signaling ID differs
                if call.signalingCallId != callUUID {
                    socketToAppCallId.removeValue(forKey: call.signalingCallId)
                }
                self.calls.removeValue(forKey: callUUID)
            }
            
            // Only reset push variables if socket is already connected
            // If not connected, reset will happen after decline_push login is sent
            if isConnected() {
                self.resetPushVariables()
            }
            self.stopReconnectTimeout()
            endAction.fulfill()
            return
        }
        
        // If the call was not initiated by push and there's an active call (currentCall exists)
        // Perform a standard call rejection
        if let call = self.calls[endAction.callUUID] {
            Logger.log.i(message: "EndClient:: Ended Call with Id \(endAction.callUUID)")
            let generation = connectionGeneration
            let endingCallId = currentCallId
            call.hangup()
            if connectionGeneration == generation && currentCallId == endingCallId {
                resetPushVariables()
                stopReconnectTimeout()
            }
            endAction.fulfill()
        } else {
            Logger.log.e(message: "TxClient:: endCallFromCallkit failed - no call found for \(endAction.callUUID)")
            failEndCallAction(endAction)
        }
    }
    
    
    /// To disable push notifications for the current user
    public func disablePushNotifications() {
        Logger.log.i(message: "TxClient:: disablePush()")
        guard let config = self.txConfig,
              let message = disablePushMessage(config: config,
                                               token: config.pushNotificationConfig?.pushDeviceToken,
                                               provider: config.pushNotificationConfig?.pushNotificationProvider,
                                               environment: config.pushEnvironment) else {
            return
        }
        self.socket?.sendMessage(message: message.encode() ?? "")
    }

    private func disablePushMessage(
        config: TxConfig,
        token: String?,
        provider: String?,
        environment: PushEnvironment?
    ) -> DisablePushMessage? {
        if let sipUser = config.sipUser {
            return DisablePushMessage(user: sipUser,
                                      pushDeviceToken: token,
                                      pushNotificationProvider: provider,
                                      pushEnvironment: environment)
        }
        return config.token.map {
            DisablePushMessage(loginToken: $0,
                               pushDeviceToken: token,
                               pushNotificationProvider: provider,
                               pushEnvironment: environment)
        }
    }

    /// Disables the registration this device last logged in with, if its token has changed.
    ///
    /// This is best effort. A missed cleanup only leaves a duplicate push, while disabling the
    /// wrong registration would stop the phone ringing. So it sends at most one request per
    /// connection, and sends nothing unless the token has rotated for the same user and server.
    private func cleanUpStalePushTokenIfNeeded() {
        guard cleansUpStalePushToken,
              pendingPushCleanup == nil,
              let config = txConfig,
              let current = StoredPushTokenRegistration(
                config: config,
                signalingServer: serverConfiguration.signalingServer
              ) else {
            return
        }

        let previous = pushTokenRegistrationStore.load()
        guard previous != current else { return }

        guard let previous,
              previous.accountKey == current.accountKey,
              previous.server == current.server,
              previous.token != current.token,
              let environment = PushEnvironment(rawValue: previous.environment),
              let message = disablePushMessage(
                config: config,
                token: previous.token,
                provider: previous.provider,
                environment: environment
              ),
              let encodedMessage = message.encode() else {
            pushTokenRegistrationStore.save(current)
            return
        }

        Logger.log.i(message: "TxClient:: Disabling the previous push registration after login")
        pendingPushCleanup = (message.id, current)
        socket?.sendMessage(message: encodedMessage)
    }

    /// Consumes the response to an SDK-owned cleanup, so it isn't reported as an app-requested
    /// `disablePushNotifications()`. Any response ends the cleanup, including an error, so a
    /// registration the server can't remove isn't resent on every login. If the connection
    /// drops first, nothing was saved and the next login tries again.
    private func handleStalePushCleanupResponse(_ message: Message) -> Bool {
        guard let pending = pendingPushCleanup, pending.messageId == message.id else {
            return false
        }
        pendingPushCleanup = nil

        if let error = message.serverError {
            Logger.log.w(message: "TxClient:: Previous push registration was not disabled: \(error["message"] ?? "Unknown error")")
        }
        pushTokenRegistrationStore.save(pending.current)
        return true
    }

    /// Get the current session ID after logging into Telnyx Backend.
    /// - Returns: The current sessionId. If this value is empty, that means that the client is not connected to Telnyx server.
    public func getSessionId() -> String {
        return sessionId ?? ""
    }
    
    /// Performs an anonymous login to the Telnyx backend for AI assistant connections.
    /// This method allows connecting to AI assistants without traditional authentication.
    /// 
    /// If the socket is already connected, the anonymous login message is sent immediately.
    /// If not connected, the socket connection process is started, and the anonymous login 
    /// message is sent once the connection is established.
    /// 
    /// - Parameters:
    ///   - targetId: The target ID for the AI assistant
    ///   - targetType: The target type (defaults to "ai_assistant")
    ///   - targetVersionId: Optional target version ID
    ///   - userVariables: Optional user variables to include in the login
    ///   - reconnection: Whether this is a reconnection attempt (defaults to false)
    ///   - serverConfiguration: Server configuration to use for connection (defaults to TxServerConfiguration())
    public func anonymousLogin(
        targetId: String, 
        targetType: String = "ai_assistant", 
        targetVersionId: String? = nil,
        userVariables: [String: Any] = [:],
        reconnection: Bool = false,
        serverConfiguration: TxServerConfiguration = TxServerConfiguration()
    ) {
        Logger.log.i(message: "TxClient:: anonymousLogin() targetId: \(targetId), targetType: \(targetType)")
        cleansUpStalePushToken = false
        resetPushVariables()
        if self.socket?.isConnected != true {
            // Select routing before creating the anonymous protocol's initial session ID.
            self.serverConfiguration = serverConfigurationForConnection(serverConfiguration, reconnecting: reconnection)
        }

        // Generate session ID if not available
        if self.sessionId == nil {
            self.sessionId = UUID().uuidString
        }
        
        guard let sessionId = self.sessionId else {
            Logger.log.e(message: "TxClient:: anonymousLogin() failed to generate sessionId")
            self.delegate?.onClientError(error: TxError.callFailed(reason: .sessionIdIsRequired))
            return
        }
        
        let anonymousLoginMessage = AnonymousLoginMessage(
            targetType: targetType,
            targetId: targetId,
            targetVersionId: targetVersionId,
            sessionId: sessionId,
            userVariables: userVariables,
            reconnection: reconnection
        )
        
        if let socket = self.socket, socket.isConnected {
            // Socket is already connected, send the message immediately
            Logger.log.i(message: "TxClient:: anonymousLogin() socket connected, sending message immediately")
            socket.sendMessage(message: anonymousLoginMessage.encode())
            
            // Update AI Assistant Manager state
            self.aiAssistantManager.updateConnectionState(
                connected: true,
                targetId: targetId,
                targetType: targetType,
                targetVersionId: targetVersionId
            )
        } else {
            // Socket is not connected, store the message and start connection
            Logger.log.i(message: "TxClient:: anonymousLogin() socket not connected, starting connection process")
            self.pendingAnonymousLoginMessage = anonymousLoginMessage

            Logger.log.i(message: "TxClient:: anonymousLogin() serverConfiguration server: [\(self.serverConfiguration.signalingServer)] ICE Servers [\(self.serverConfiguration.webRTCIceServers)]")
            
            // Initialize socket and start connection
            installSocket()
            self.aiAssistantManager.setSocket(self.socket)
            self.socket?.connect(signalingServer: self.serverConfiguration.signalingServer)
        }
    }
    
    /// Send a ringing acknowledgment message for a specific call
    /// - Parameter callId: The call ID to acknowledge
    public func sendRingingAck(callId: String) {
        guard let socket = self.socket, socket.isConnected else {
            Logger.log.e(message: "TxClient:: sendRingingAck() socket not connected")
            return
        }
        
        guard let sessionId = self.sessionId else {
            Logger.log.e(message: "TxClient:: sendRingingAck() sessionId not available")
            return
        }
        
        Logger.log.i(message: "TxClient:: sendRingingAck() callId: \(callId)")
        
        let ringingAckMessage = RingingAckMessage(callId: callId, sessionId: sessionId)
        socket.sendMessage(message: ringingAckMessage.encode())
    }
    
    /// Send a text message to AI Assistant during active call (mixed-mode communication)
    /// - Parameter message: The text message to send to AI assistant
    /// - Returns: True if message was sent successfully, false otherwise
    @discardableResult
    public func sendAIAssistantMessage(_ message: String) -> Bool {
        Logger.log.i(message: "TxClient:: sendAIAssistantMessage() message: '\(message)'")
        return aiAssistantManager.sendAIAssistantMessage(message)
    }

    /// Send a text message with multiple Base64 encoded images to AI Assistant during active call
    /// - Parameters:
    ///   - message: The text message to send to AI assistant
    ///   - base64Images: Optional array of Base64 encoded image data (without data URL prefix)
    ///   - imageFormat: Image format (jpeg, png, etc.). Defaults to "jpeg"
    /// - Returns: True if message was sent successfully, false otherwise
    @discardableResult
    public func sendAIAssistantMessage(_ message: String, base64Images: [String]?, imageFormat: String = "jpeg") -> Bool {
        let imageCount = base64Images?.count ?? 0
        let logMessage = imageCount > 0 ? "text message with \(imageCount) image(s)" : "text message"
        Logger.log.i(message: "TxClient:: sendAIAssistantMessage() \(logMessage): '\(message)'")
        return aiAssistantManager.sendAIAssistantMessage(message, base64Images: base64Images, imageFormat: imageFormat)
    }

    /// This function check the gateway status updates to determine if the current user has been successfully
    /// registered and can start receiving and/or making calls.
    /// - Parameter newState: The new gateway state received from B2BUA
    private func updateGatewayState(newState: GatewayStates) {
        Logger.log.i(message: "TxClient:: updateGatewayState() newState [\(newState)] gatewayState [\(self.gatewayState)]")

        if self.gatewayState == .REGED {
            // If the client is already registered, we don't need to do anything else.
            return
        }
        // Keep the new state.
        self.gatewayState = newState
        switch newState {
            case .REGED:
                // If the client is now registered:
                // - Stop the timer
                // - Propagate the client state to the app.
                self.registerTimer.invalidate()
                
                // Handle decline_push case - disconnect immediately after successful login
                if pendingCallDecline {
                    Logger.log.i(message: "TxClient:: updateGatewayState() decline_push completed, disconnecting")
                    pendingCallDecline = false
                    self.disconnect()
                    return
                }

                resendPendingByes()
                
                let readyGeneration = connectionGeneration
                let readyCallId = currentCallId
                self.delegate?.onClientReady()
                guard connectionGeneration == readyGeneration, currentCallId == readyCallId else { return }
                //Check if isCallFromPush and sendAttachCall Message
                if (self.isCallFromPush == true){
                    self.sendAttachCall()
                    
                    // Every push-originated ringing call needs a terminal path. Start the watchdog
                    // after registration + attachCalls even when the user has not pressed Answer;
                    // otherwise a secondary device can remain in CallKit until its system timeout
                    // when the backend never replays INVITE or terminal cleanup.
                    if !pendingCallDecline && pushCallState != .inviteReceived {
                        Logger.log.i(message: "TxClient:: updateGatewayState() Starting post-attach INVITE timeout for VoIP push call")
                        startInviteTimeout()
                    }
                }

                // disable_push is scoped to the logged-in member, so this has to wait for
                // REGED. It runs last to keep it out of the way of the call flows above.
                cleanUpStalePushTokenIfNeeded()
                break
            default:
                // The gateway state can transition through multiple states before changing to REGED (Registered).
                self.registerTimer.invalidate()
                DispatchQueue.main.async {
                    self.registerTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(TxClient.DEFAULT_REGISTER_INTERVAL), repeats: false) { [weak self] _ in

                        if self?.gatewayState == .REGED {
                            self?.delegate?.onClientReady()
                        } else {
                            self?.registerRetryCount -= 1
                            if self?.registerRetryCount ?? 0 > 0 {
                                self?.requestGatewayState()
                            } else {
                                let notRegisteredError = TxError.serverError(reason: .gatewayNotRegistered)
                                self?.delegate?.onClientError(error: notRegisteredError)
                                Logger.log.e(message: "TxClient:: updateGatewayState() client not registered")
                            }
                        }
                    }
                }
                break
        }
    }

    private func requestGatewayState() {
        let gatewayMessage = GatewayMessage()
        let message = gatewayMessage.encode() ?? ""
        // Request gateway state
        self.socket?.sendMessage(message: message)
    }

    private func resendPendingByes() {
        let pendingCallIds = localHangupOrder.filter {
            localHangups[$0]?.byePending == true
        }

        for callId in pendingCallIds {
            sendByeForLocalHangup(callId: callId)
        }
    }

    private func sendByeForLocalHangup(callId: UUID) {
        guard let socket = socket, socket.isConnected,
              let sessionId = sessionId,
              var hangup = localHangups[callId] else { return }

        Logger.log.i(message: "TxClient:: Sending BYE for locally ended call [\(callId)]")
        let byeMessage = ByeMessage(sessionId: sessionId,
                                    callId: callId.uuidString,
                                    causeCode: hangup.causeCode)
        socket.sendMessage(message: byeMessage.encode())
        hangup.byePending = false
        localHangups[callId] = hangup
    }
}

// MARK: - SDK Initializations
extension TxClient {

    /// This function is called when the TxClient is instantiated. This funciton is intended to be used to initialize any
    /// required tool.
    private func configure() {}
} //END SDK initializations

// MARK: - Call handling
extension TxClient {

    /// This function can be used to access any active call tracked by the SDK.
    ///  A call will be accessible until has ended (transitioned to the DONE state).
    /// - Parameter callId: The unique identifier of a call.
    /// - Returns: The` Call` object that matches the  requested `callId`. Returns `nil` if no call was found.
    public func getCall(callId: UUID) -> Call? {
        return call(forSocketCallId: callId)
    }

    /// Looks up a Call by socket callID. First checks direct lookup (for non-push calls
    /// where socket callID == app-facing callID). If not found, checks the reverse mapping
    /// for push calls where they differ.
    private func call(forSocketCallId socketCallId: UUID) -> Call? {
        if let call = calls[socketCallId] { return call }
        if let appId = socketToAppCallId[socketCallId] { return calls[appId] }
        return nil
    }

    /// Creates a new Call and starts the call sequence, negotiate the ICE Candidates and sends the invite.
    ///
    /// This method initiates an outbound call to the specified destination. The call will go through
    /// WebRTC negotiation, ICE candidate gathering, and SIP signaling to establish the connection.
    ///
    /// ### Examples:
    /// ```swift
    /// // Basic call
    /// let call = try telnyxClient.newCall(
    ///     callerName: "John Doe",
    ///     callerNumber: "1234567890",
    ///     destinationNumber: "18004377950",
    ///     callId: UUID()
    /// )
    ///
    /// // Call with preferred audio codecs
    /// let preferredCodecs = [
    ///     TxCodecCapability(mimeType: "audio/opus", clockRate: 48000, channels: 2),
    ///     TxCodecCapability(mimeType: "audio/PCMU", clockRate: 8000, channels: 1)
    /// ]
    /// let call = try telnyxClient.newCall(
    ///     callerName: "John Doe",
    ///     callerNumber: "1234567890",
    ///     destinationNumber: "18004377950",
    ///     callId: UUID(),
    ///     preferredCodecs: preferredCodecs
    /// )
    ///
    /// // Call with codecs and debug mode enabled
    /// let call = try telnyxClient.newCall(
    ///     callerName: "John Doe",
    ///     callerNumber: "1234567890",
    ///     destinationNumber: "18004377950",
    ///     callId: UUID(),
    ///     customHeaders: ["X-Custom-Header": "Value"],
    ///     preferredCodecs: preferredCodecs,
    ///     debug: true
    /// )
    /// ```
    ///
    /// - Parameters:
    ///   - callerName: The caller name. This will be displayed as the caller name in the remote's client.
    ///   - callerNumber: The caller Number. The phone number of the current user.
    ///   - destinationNumber: The destination `SIP user address` (sip:YourSipUser@sip.telnyx.com) or `phone number`.
    ///   - callId: The current call UUID.
    ///   - clientState: (optional) Custom state in string format encoded in base64
    ///   - customHeaders: (optional) Custom Headers to be passed over webRTC Messages.
    ///     Headers should be in the format `X-key:Value` where `X-` prefix is required for custom headers.
    ///     When calling AI Agents, headers with the `X-` prefix will be mapped to dynamic variables
    ///     (e.g., `X-Account-Number` becomes `{{account_number}}`). Hyphens in header names are
    ///     converted to underscores in variable names.
    ///   - preferredCodecs: (optional) Array of preferred audio codecs in priority order.
    ///     The SDK will attempt to use these codecs in the specified order during negotiation.
    ///     If none of the preferred codecs are available, WebRTC will fall back to its default codec selection.
    ///     Use `getSupportedAudioCodecs()` to retrieve available codecs before setting preferences.
    ///     See the [Preferred Audio Codecs Guide](https://github.com/team-telnyx/telnyx-webrtc-ios#preferred-audio-codecs) for more information.
    ///   - debug: (optional) Enable debug mode for call quality metrics and WebRTC statistics.
    ///     When enabled, real-time call quality metrics will be available through the call's `onCallQualityChange` callback.
    /// - Throws:
    ///   - sessionId is required if user is not logged in
    ///   - socket connection error if socket is not connected
    ///   - destination number is required to start a call.
    /// - Returns: The call that has been created
    public func newCall(callerName: String,
                        callerNumber: String,
                        destinationNumber: String,
                        callId: UUID,
                        clientState: String? = nil,
                        customHeaders:[String:String] = [:],
                        preferredCodecs: [TxCodecCapability]? = nil,
                        debug:Bool = false) throws -> Call {
        //User needs to be logged in to get a sessionId
        guard let sessionId = self.sessionId else {
            throw TxError.callFailed(reason: .sessionIdIsRequired)
        }
        //A socket connection is required
        guard let socket = self.socket,
              socket.isConnected else {
            throw TxError.socketConnectionFailed(reason: .socketNotConnected)
        }

        //A destination number or sip address is required to start a call
        if destinationNumber.isEmpty {
            throw TxError.callFailed(reason: .destinationNumberIsRequired)
        }

        let call = Call(callId: callId,
                        remoteSdp: "",
                        sessionId: sessionId,
                        socket: socket,
                        delegate: self,
                        ringtone: self.txConfig?.ringtone,
                        ringbackTone: self.txConfig?.ringBackTone,
                        iceServers: self.serverConfiguration.webRTCIceServers,
                        debug: self.txConfig?.debug ?? false,
                        forceRelayCandidate: self.txConfig?.forceRelayCandidate ?? false,
                        sendWebRTCStatsViaSocket: self.txConfig?.sendWebRTCStatsViaSocket ?? false,
                        useTrickleIce: self.txConfig?.useTrickleIce ?? false,
                        enableMissedCallNotifications: self.txConfig?.enableMissedCallNotifications ?? false,
                        enableCallReports: self.txConfig?.enableCallReports ?? true,
                        callReportInterval: self.txConfig?.callReportInterval ?? 5.0,
                        callReportLogLevel: self.txConfig?.callReportLogLevel ?? "debug",
                        callReportMaxLogEntries: self.txConfig?.callReportMaxLogEntries ?? 1000,
                        pushWhenActive: self.txConfig?.pushWhenActive ?? false,
                        pushDeviceToken: self.txConfig?.pushNotificationConfig?.pushDeviceToken,
                        audioSessionManagement: self.txConfig?.audioSessionManagement ?? .sdkManaged)
        call.newCall(callerName: callerName,
                     callerNumber: callerNumber,
                     destinationNumber: destinationNumber,
                     clientState: clientState,
                     customHeaders: customHeaders,
                     preferredCodecs: preferredCodecs,
                     debug: debug)

        currentCallId = callId
        self.calls[callId] = call
        return call
    }
    
    /// Returns the list of supported audio codecs available for use in calls
    /// - Returns: Array of TxCodecCapability objects representing available audio codecs
    ///
    /// This method reuses the shared RTCPeerConnectionFactory instance for efficiency.
    /// The codec list is queried from WebRTC's native capabilities and remains consistent
    /// throughout the application lifecycle.
    ///
    /// ### Example:
    /// ```swift
    /// let supportedCodecs = telnyxClient.getSupportedAudioCodecs()
    /// for codec in supportedCodecs {
    ///     print("Codec: \(codec.mimeType), Clock Rate: \(codec.clockRate)")
    /// }
    /// ```
    public func getSupportedAudioCodecs() -> [TxCodecCapability] {
        // Reuse the shared Peer factory instance instead of creating a new one each time
        let capabilities = Peer.factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindAudio)
        let codecs = capabilities.codecs

        guard !codecs.isEmpty else {
            Logger.log.w(message: "TxClient:: No audio codecs found")
            return []
        }

        return codecs.map { TxCodecCapability(from: $0) }
    }

    /// Creates a call object when an invite is received.
    /// - Parameters:
    ///   - callerName: The name of the caller
    ///   - callerNumber: The caller phone number
    ///   - callId: The UUID of the incoming call
    ///   - remoteSdp: The SDP of the remote peer
    ///   - telnyxSessionId: The incoming call Telnyx Session ID
    ///   - telnyxLegId: The incoming call Leg ID
    private func createIncomingCall(callerName: String,
                                    callerNumber: String,
                                    callId: UUID,
                                    remoteSdp: String,
                                    telnyxSessionId: String,
                                    telnyxLegId: String,
                                    customHeaders:[String:String] = [:],
                                    isAttach:Bool = false
    ) {

        guard let sessionId = self.sessionId, let socket = self.socket else {
            if isAttach {
                resetPushVariables()
            }
            return
        }

        let incomingGeneration = connectionGeneration
        // Determine app-facing vs signaling call IDs
        let appFacingCallId: UUID
        let signalingCallId: UUID

        if isCallFromPush && currentCallId != callId {
            // Push flow: currentCallId is the push call_id, callId is the socket callID
            appFacingCallId = currentCallId
            signalingCallId = callId
            Logger.log.i(message: "TxClient:: Push call ID mapping: app=\(appFacingCallId) -> signaling=\(signalingCallId)")
        } else if let appId = socketToAppCallId[callId], appId != callId {
            // Existing alias mapping learned from the push flow still wins for later socket events.
            appFacingCallId = appId
            signalingCallId = callId
            Logger.log.i(message: "TxClient:: Push-when-active call ID mapping: app=\(appFacingCallId) -> signaling=\(signalingCallId)")
        } else {
            // Normal flow: no mismatch
            appFacingCallId = callId
            signalingCallId = callId
        }

        // Remove placeholder call if it exists from processVoIPNotification
        if appFacingCallId != signalingCallId {
            self.calls.removeValue(forKey: appFacingCallId)
            socketToAppCallId[signalingCallId] = appFacingCallId
        }

        let forceRelayCandidate = (self.txConfig?.forceRelayCandidate ?? false)
            || (isAttach && takeForceRelayForNextRecoveredCall())

        let call = Call(callId: appFacingCallId,
                        signalingCallId: signalingCallId,
                        remoteSdp: remoteSdp,
                        sessionId: sessionId,
                        socket: socket,
                        delegate: self,
                        telnyxSessionId: UUID(uuidString: telnyxSessionId),
                        telnyxLegId: UUID(uuidString: telnyxLegId),
                        ringtone: self.txConfig?.ringtone,
                        ringbackTone: self.txConfig?.ringBackTone,
                        iceServers: self.serverConfiguration.webRTCIceServers,
                        isAttach: isAttach,
                        debug: self.txConfig?.debug ?? false,
                        forceRelayCandidate: forceRelayCandidate,
                        sendWebRTCStatsViaSocket: self.txConfig?.sendWebRTCStatsViaSocket ?? false,
                        useTrickleIce: self.txConfig?.useTrickleIce ?? false,
                        enableMissedCallNotifications: self.txConfig?.enableMissedCallNotifications ?? false,
                        enableCallReports: self.txConfig?.enableCallReports ?? true,
                        callReportInterval: self.txConfig?.callReportInterval ?? 5.0,
                        callReportLogLevel: self.txConfig?.callReportLogLevel ?? "debug",
                        callReportMaxLogEntries: self.txConfig?.callReportMaxLogEntries ?? 1000,
                        pushWhenActive: self.txConfig?.pushWhenActive ?? false,
                        pushDeviceToken: self.txConfig?.pushNotificationConfig?.pushDeviceToken,
                        audioSessionManagement: self.txConfig?.audioSessionManagement ?? .sdkManaged)
        // Constructing an inbound call can emit NEW synchronously.
        guard connectionGeneration == incomingGeneration else {
            call.delegate = nil
            call.endCall()
            return
        }
        call.callInfo?.callerName = callerName
        call.callInfo?.callerNumber = callerNumber
        call.callOptions = TxCallOptions(audio: true)
        call.inviteCustomHeaders = customHeaders
        self.calls[appFacingCallId] = call
        // propagate the incoming call to the App
        Logger.log.i(message: "TxClient:: push flow createIncomingCall \(call)")

        currentCallId = appFacingCallId
        
        if isAttach {
            Logger.log.i(message: "TxClient :: Attaching Call....")
            // ATTACH is another valid server response to an answered push.
            // Resolve only the action whose app-facing UUID maps to this call.
            let pendingAnswer = takePendingCallKitAnswer(for: appFacingCallId)
            call.acceptReAttach(peer: nil,
                                customHeaders: pendingAnswer?.headers ?? [:],
                                debug: pendingAnswer?.debug ?? enableQualityMetrics) { attached in
                guard let pendingAnswer, !pendingAnswer.action.isComplete else { return }
                if attached {
                    pendingAnswer.action.fulfill()
                } else {
                    pendingAnswer.action.fail()
                }
            }
            if connectionGeneration == incomingGeneration && currentCallId == appFacingCallId {
                resetPushVariables()
            }
            return
        }

        if isCallFromPush {
            self.delegate?.onPushCall(call: call)
            // Delegate code may synchronously start another connection or push.
            guard connectionGeneration == incomingGeneration && currentCallId == appFacingCallId else { return }
            // Consume only the CallKit answer registered for this app-facing
            // call. An action for call A can never auto-answer call B.
            if let pendingAnswer = takePendingCallKitAnswer(for: appFacingCallId) {
                call.answer(customHeaders: pendingAnswer.headers,
                            debug: pendingAnswer.debug) { [weak self] answered in
                    guard let self else { return }
                    if answered {
                        pendingAnswer.action.fulfill()
                    } else {
                        pendingAnswer.action.fail()
                    }
                    if self.currentCallId == appFacingCallId && self.connectionGeneration == incomingGeneration {
                        self.resetPushVariables()
                    }
                }
            }
            
            guard connectionGeneration == incomingGeneration, currentCallId == appFacingCallId else { return }
            //End is pending from callkit
            if endCallAction != nil {
                call.hangup()
                guard connectionGeneration == incomingGeneration, currentCallId == appFacingCallId else { return }
                stopReconnectTimeout()
                currentCallId = UUID()
                resetPushVariables()
            }
        } else {
            self.delegate?.onIncomingCall(call: call)
        }
        if connectionGeneration == incomingGeneration && currentCallId == appFacingCallId {
            self.isCallFromPush = false
            clearPushRoutingMetadata()
        }
    }
}

// MARK: - Push Notifications handling
extension TxClient {

    /// Call this function to process a VoIP push notification of an incoming call.
    /// This function will be executed when the app was closed and the user executes an action over the VoIP push notification.
    ///  You will need to
    /// - Parameters:
    ///   - txConfig: The desired configuration to login to B2B2UA. User credentials must be the same as the
    ///   - serverConfiguration : required to setup from  VoIP push notification metadata.
    ///   - pushMetaData : meta data payload from VOIP Push notification
    ///                    (this should be gotten from payload.dictionaryPayload["metadata"] as? [String: Any])
    /// - Throws: Error during the connection process
    public func processVoIPNotification(txConfig: TxConfig,
                                        serverConfiguration: TxServerConfiguration,pushMetaData:[String: Any]) throws {
        
        
        let rtc_id = (pushMetaData["voice_sdk_id"] as? String)
        
        // Check if we are already connected and logged in
        FileLogger.isCallFromPush = true

        if(rtc_id == nil){
            Logger.log.e(message: "TxClient:: processVoIPNotification - pushMetaData is empty")
            throw TxError.clientConfigurationFailed(reason: .voiceSdkIsRequired)
        }

        pruneCompletedOrExpiredPendingCallKitAnswers()

        // Preserve an early answer only for the push with the same CallKit UUID.
        // Answers for other UUIDs remain isolated and cannot affect this flow.
        if let pushCallIdString = pushMetaData["call_id"] as? String,
           let pushCallId = UUID(uuidString: pushCallIdString),
           let pendingAnswer = pendingCallKitAnswer(for: pushCallId) {
            self.enableQualityMetrics = pendingAnswer.debug
        }
        let noActiveCalls = !self.calls.values.contains {
            $0.callState.isConsideredActive
        }

        // Tear down the previous push before storing the new push state.
        if noActiveCalls && isConnected() {
            Logger.log.i(message: "TxClient:: processVoIPNotification - No Active Calls disconnect")
            let disconnectGeneration = connectionGeneration &+ 1
            self.disconnect()
            guard connectionGeneration == disconnectGeneration else { return }
        }

        // Install new metadata only after old-call teardown has finished.
        self.pushMetaData = pushMetaData
        self.voiceSdkId = rtc_id
        self.voiceSdkIdRegion = serverConfiguration.region
        self.pushCallState = .idle

        // Store config objects for later use (don't login immediately)
        let pushServerConfiguration = TxServerConfiguration(
            signalingServer:nil,
            webRTCIceServers: serverConfiguration.webRTCIceServers,
            environment: serverConfiguration.environment,
            pushMetaData: pushMetaData,
            region: serverConfiguration.region)
        self.storedTxConfig = txConfig
        self.storedServerConfiguration = pushServerConfiguration
        
        if noActiveCalls {
            do {
                Logger.log.i(message: "TxClient:: No Active Calls - Only connecting socket, not logging in")
                // Only initiate socket connection, don't login yet
                try self.connectSocketOnly(serverConfiguration: pushServerConfiguration)
                
                // Create an initial call_object to handle early bye message
                if let newCallId = pushMetaData["call_id"] as? String,
                   let callUUID = UUID(uuidString: newCallId),
                   let socket = self.socket {
                    self.calls[callUUID] = Call(callId: callUUID,
                                               remoteSdp: "",
                                               sessionId: newCallId,
                                               socket: socket,
                                               delegate: self,
                                               iceServers: pushServerConfiguration.webRTCIceServers,
                                               debug: self.txConfig?.debug ?? false,
                                               forceRelayCandidate: self.txConfig?.forceRelayCandidate ?? false,
                                               sendWebRTCStatsViaSocket: self.txConfig?.sendWebRTCStatsViaSocket ?? false,
                                               useTrickleIce: self.txConfig?.useTrickleIce ?? false,
                                               enableMissedCallNotifications: self.txConfig?.enableMissedCallNotifications ?? false,
                                               enableCallReports: self.txConfig?.enableCallReports ?? true,
                                               callReportInterval: self.txConfig?.callReportInterval ?? 5.0,
                                               callReportLogLevel: self.txConfig?.callReportLogLevel ?? "debug",
                                               callReportMaxLogEntries: self.txConfig?.callReportMaxLogEntries ?? 1000,
                                               pushWhenActive: self.storedTxConfig?.pushWhenActive ?? false,
                                               pushDeviceToken: self.storedTxConfig?.pushNotificationConfig?.pushDeviceToken,
                                               audioSessionManagement: self.storedTxConfig?.audioSessionManagement ?? .sdkManaged)
                    self.currentCallId = callUUID
                } else {
                    Logger.log.e(message: "TxClient:: processVoIPNotification - Invalid call_id or socket. Cannot create call object.")
                }
            } catch let error {
                Logger.log.e(message: "TxClient:: push flow connect error \(error.localizedDescription)")
            }
        }

        self.isCallFromPush = true
    }

    /// To receive INVITE message after Push Noficiation is Received. Send attachCall Command
    fileprivate func sendAttachCall() {
        Logger.log.e(message: "TxClient:: PN Recieved.. Sending reattach call ")
        let pushProvider = self.txConfig?.pushNotificationConfig?.pushNotificationProvider
        let attachMessage = AttachCallMessage(pushNotificationProvider: pushProvider,pushEnvironment:self.txConfig?.pushEnvironment)
        let message = attachMessage.encode() ?? ""
        attachCallId = attachMessage.id
        self.socket?.sendMessage(message: message)
    }
}

// MARK: - Audio
extension TxClient {

    /// Select the internal earpiece as the audio output
    public func setEarpiece() {
        Logger.log.i(message: "[ACM_RESET] TxClient:: setEarpiece() called")
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.overrideOutputAudioPort(.none)
            _isSpeakerEnabled = false
            Logger.log.i(message: "[ACM_RESET] TxClient:: Earpiece set successfully, _isSpeakerEnabled: \(_isSpeakerEnabled)")
        } catch let error {
            Logger.log.e(message: "[ACM_RESET] TxClient:: Error setting Earpiece \(error)")
        }
    }

    /// Select the speaker as the audio output
    public func setSpeaker() {
        Logger.log.i(message: "[ACM_RESET] TxClient:: setSpeaker() called")
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.overrideOutputAudioPort(.speaker)
            _isSpeakerEnabled = true
            Logger.log.i(message: "[ACM_RESET] TxClient:: Speaker set successfully, _isSpeakerEnabled: \(_isSpeakerEnabled)")
        } catch let error {
            Logger.log.e(message: "[ACM_RESET] TxClient:: Error setting Speaker \(error)")
        }
    }
}

// MARK: - CallProtocol
extension TxClient: CallProtocol {

    func callStateUpdated(call: Call) {
        Logger.log.i(message: "TxClient:: callStateUpdated()")
        call.onInboundRtpSample = { [weak self, weak call] _, packetsReceived in
            guard let self = self, let call = call else { return }
            self.signalingHealthMonitor.inboundRtpSampleReceived(packetsReceived, for: call)
        }
        self.signalingHealthMonitor.callStateDidChange(call)

        guard let callId = call.callInfo?.callId else { return }
        
        let generation = connectionGeneration
        guard case let .DONE(reason) = call.callState else {
            delegate?.onCallStateUpdated(callState: call.callState, callId: callId)
            return
        }

        // Retire the call before a termination callback can disconnect again.
        guard calls[callId] === call else { return }
        Logger.log.i(message: "TxClient:: Remove call")
        if call.endedLocally {
            let causeCode = reason?.causeCode
                .flatMap { CauseCode(rawValue: $0) } ?? .NORMAL_CLEARING
            let signalingCallId = call.signalingCallId
            if localHangups[signalingCallId] == nil {
                localHangupOrder.append(signalingCallId)
            }
            localHangups[signalingCallId] = LocalHangup(
                causeCode: causeCode,
                byePending: localHangups[signalingCallId]?.byePending == true
                    || call.socket?.isConnected != true
            )
            if localHangups[signalingCallId]?.byePending == true {
                Logger.log.i(message: "TxClient:: Stored pending BYE for call [\(signalingCallId)]")
            }
            if localHangupOrder.count > Self.LOCAL_HANGUPS_LIMIT {
                localHangups.removeValue(forKey: localHangupOrder.removeFirst())
            }
        }
        self.calls.removeValue(forKey: callId)
        // Clean up reverse mapping if this was a push call with different signaling ID
        if call.signalingCallId != callId {
            socketToAppCallId.removeValue(forKey: call.signalingCallId)
        }

        if disconnectTerminations != nil {
            disconnectTerminations?.append((callId, reason))
            failPendingCallKitAnswer(for: callId)
            return
        }

        // Clear AI Assistant transcriptions when call ends
        self.aiAssistantManager.clearTranscriptions()

        failPendingCallKitAnswer(for: callId)
        guard connectionGeneration == generation else { return }

        delegate?.onCallStateUpdated(callState: .DONE(reason: reason), callId: callId)
        guard connectionGeneration == generation else { return }
        delegate?.onRemoteCallEnded(callId: callId, reason: reason)
        guard connectionGeneration == generation else { return }
        self._isSpeakerEnabled = false

        // A terminal event can arrive before the replayed INVITE.
        if isCallFromPush && callId == currentCallId {
            resetPushVariables()
        }

        if !isCallsActive {
            stopReconnectTimeout()
        }
    }
}

// MARK: - SocketDelegate
/**
 Listen for wss socket events
 */
extension TxClient : SocketDelegate {
    
    /// Stops the reconnection timeout timer.
    /// 
    /// This function cancels the timer that would terminate a call if reconnection takes too long.
    /// It should be called when a call has successfully reconnected or when the call is intentionally ended.
    /// 
    /// Thread-safe implementation that prevents EXC_BREAKPOINT crashes by properly managing
    /// the DispatchSourceTimer lifecycle and avoiding double-cancellation.
    func stopReconnectTimeout() {
        Logger.log.i(message: "Reconnect TimeOut stopped")

        // Always enqueue cancellation. If startReconnectTimeout() was just
        // queued, the serial reconnect queue will create and then cancel it.
        reconnectQueue.async { [weak self] in
            guard let self = self else { return }
            if let timer = self.reconnectTimeoutTimer {
                timer.cancel()
                self.reconnectTimeoutTimer = nil
                Logger.log.i(message: "Reconnect timeout timer cancelled successfully")
            } else {
                Logger.log.i(message: "Reconnect timeout timer is already nil")
            }
        }
    }

    /// Starts the reconnection timeout timer.
    /// 
    /// This function initializes and starts a timer that will terminate a call if reconnection
    /// takes longer than the configured timeout period (default: 60 seconds).
    /// 
    /// When the timer expires, the following actions occur:
    /// 1. The call state is updated to DONE
    /// 2. The client disconnects from the signaling server
    /// 3. A reconnectFailed error is triggered via the delegate
    /// 
    /// This prevents calls from being stuck in a "reconnecting" state indefinitely when
    /// network conditions prevent successful reconnection.
    /// 
    /// Thread-safe implementation that properly manages timer lifecycle to prevent crashes.
    func startReconnectTimeout() {
        Logger.log.i(message: "Reconnect TimeOut Started")
        
        // Ensure thread safety by dispatching to the reconnect queue
        reconnectQueue.async { [weak self] in
            guard let self = self else { return }
            
            // Cancel any existing timer before creating a new one
            if let existingTimer = self.reconnectTimeoutTimer {
                existingTimer.cancel()
                self.reconnectTimeoutTimer = nil
            }
            
            // Create and configure new timer
            let timer = DispatchSource.makeTimerSource(queue: self.reconnectQueue)
            timer.schedule(deadline: .now() + (self.txConfig?.reconnectTimeout ?? TxConfig.DEFAULT_TIMEOUT))
            timer.setEventHandler { [weak self] in
                guard let self = self else { return }
                Logger.log.i(message: "Reconnect TimeOut : after \(self.txConfig?.reconnectTimeout ?? TxConfig.DEFAULT_TIMEOUT) secs")
                
                let generation = self.connectionGeneration
                self.reconnectTimeoutTimer = nil
                self.updateActiveCallsState(callState: CallState.DONE(reason: nil))
                guard self.connectionGeneration == generation else { return }
                self.disconnect()
                guard self.connectionGeneration == generation &+ 1 else { return }
                self.delegate?.onClientError(error: TxError.callFailed(reason: .reconnectFailed))
            }
            
            // Store reference and start timer
            self.reconnectTimeoutTimer = timer
            timer.resume()
        }
    }
   
    func reconnectClient(forceRelayCandidateForRecovery: Bool = false) {
        forceRelayForNextRecoveredCallLock.lock()
        forceRelayForNextRecoveredCall = forceRelayCandidateForRecovery
        forceRelayForNextRecoveredCallLock.unlock()
        let hasActiveCalls = self.isCallsActive
        let hasPendingByes = localHangups.values.contains { $0.byePending }
        let shouldReconnectForPendingBye = self.gatewayState != .NOREG
            && hasPendingByes

        if hasActiveCalls {
            let generation = connectionGeneration
            updateActiveCallsState(callState: CallState.RECONNECTING(reason: .networkSwitch))
            guard connectionGeneration == generation else { return }
            startReconnectTimeout()
            Logger.log.i(message: "Reconnect Called : Calls are active")
        } else if shouldReconnectForPendingBye {
            Logger.log.i(message: "TxClient:: Reconnecting to deliver pending BYE")
        } else {
            return
        }
        if let txConfig = self.txConfig {
            if(txConfig.reconnectClient){
                if hasActiveCalls {
                    guard let currentCall = self.calls[self.currentCallId] else {

                        Logger.log.e(message: "Current Call not available for ATTACH")
                        return
                    }
                    currentCall.endForAttachCall()
                }
                if let socket = self.socket {
                    socket.disconnect(reconnect: true)
                } else {
                    do {
                        try self.startConnection(txConfig: txConfig,
                                                 serverConfiguration: self.serverConfiguration, reconnecting: true)
                    } catch {
                        Logger.log.e(message: "TxClient:: Pending BYE reconnect failed: \(error.localizedDescription)")
                    }
                }
            }else {
                Logger.log.i(message: "TxClient:: Reconnect Disabled")
            }
        }else {
            Logger.log.e(message:"TxClient:: Not Reconnecting")
        }
    }

    /// Consumes the one-shot relay override on the socket callback thread.
    /// A lock keeps this handoff race-free with reconnectClient on the main
    /// thread without moving all socket work onto the main queue.
    private func takeForceRelayForNextRecoveredCall() -> Bool {
        forceRelayForNextRecoveredCallLock.lock()
        defer { forceRelayForNextRecoveredCallLock.unlock() }
        let shouldForceRelay = forceRelayForNextRecoveredCall
        forceRelayForNextRecoveredCall = false
        return shouldForceRelay
    }
    
    func updateActiveCallsState(callState: CallState) {
        guard isCallsActive else { return }
        let generation = connectionGeneration
        for call in calls.values {
            call.updateCallState(callState: callState)
            guard connectionGeneration == generation else { return }
        }
    }
    
  
    func onSocketConnected() {
        Logger.log.i(message: "TxClient:: SocketDelegate onSocketConnected()")
        // A cleanup from an earlier connection got no response, so the next REGED retries it.
        pendingPushCleanup = nil
        isReconnectPendingForCallKitDecline = false
        let connectedGeneration = connectionGeneration
        let connectedCallId = currentCallId
        self.delegate?.onSocketConnected()
        guard connectionGeneration == connectedGeneration, currentCallId == connectedCallId else { return }

        // Handle push notification flows
        if isCallFromPush {
            Logger.log.i(message: "TxClient:: Socket connected isCallFromPush == true")
            if pendingCallDecline {
                Logger.log.i(message: "TxClient:: Socket connected for decline_push flow")
                performLogin(declinePush: true)
                return
            } else if pendingCallKitAnswer(for: currentCallId) != nil {
                if pushCallState == .loginSent {
                    Logger.log.i(message: "TxClient:: Socket connected for answer flow - push login already sent")
                } else {
                    Logger.log.i(message: "TxClient:: Socket connected for answer flow")
                    performLogin(declinePush: false)
                    pushCallState = .loginSent
                }
                return
            } else {
                Logger.log.i(message: "TxClient:: Socket connected from push - logging in immediately")
                performLogin(declinePush: false)
                pushCallState = .loginSent
                return
            }
        }

        // Check if there's a pending anonymous login message
        if let pendingMessage = self.pendingAnonymousLoginMessage {
            Logger.log.i(message: "TxClient:: SocketDelegate onSocketConnected() sending pending anonymous login message")
            self.socket?.sendMessage(message: pendingMessage.encode())

            // Extract target information from the pending message to update AI Assistant Manager
            if let params = pendingMessage.params {
                let targetId = params["target_id"] as? String
                let targetType = params["target_type"] as? String
                let targetVersionId = params["target_version_id"] as? String

                self.aiAssistantManager.updateConnectionState(
                    connected: true,
                    targetId: targetId,
                    targetType: targetType,
                    targetVersionId: targetVersionId
                )
            }

            self.pendingAnonymousLoginMessage = nil
            return
        }

        // Get push token and push provider if available
        let pushToken = self.txConfig?.pushNotificationConfig?.pushDeviceToken
        let pushProvider = self.txConfig?.pushNotificationConfig?.pushNotificationProvider

        //Login into the signaling server after the connection is produced.
        if let token = self.txConfig?.token  {
            Logger.log.i(message: "TxClient:: SocketDelegate onSocketConnected() login with Token")
            let vertoLogin = LoginMessage(token: token, pushDeviceToken: pushToken,
                                          pushNotificationProvider: pushProvider,
                                          startFromPush: self.isCallFromPush,
                                          pushEnvironment: self.txConfig?.pushEnvironment,
                                          sessionId: self.loginSessionId,
                                          declinePush: false,
                                          enableMissedCallNotifications: self.txConfig?.enableMissedCallNotifications ?? false,
                                          pushWhenActive: self.txConfig?.pushWhenActive ?? false)
            self.socket?.sendMessage(message: vertoLogin.encode())
        } else {
            Logger.log.i(message: "TxClient:: SocketDelegate onSocketConnected() login with SIP User and Password")
            guard let sipUser = self.txConfig?.sipUser else { return }
            guard let password = self.txConfig?.password else { return }
            let pushToken = self.txConfig?.pushNotificationConfig?.pushDeviceToken
            let vertoLogin = LoginMessage(user: sipUser,
                                          password: password,
                                          pushDeviceToken: pushToken,
                                          pushNotificationProvider: pushProvider,
                                          startFromPush: self.isCallFromPush,
                                          pushEnvironment: self.txConfig?.pushEnvironment,
                                          sessionId: self.loginSessionId,
                                          declinePush: false,
                                          enableMissedCallNotifications: self.txConfig?.enableMissedCallNotifications ?? false,
                                          pushWhenActive: self.txConfig?.pushWhenActive ?? false)
            self.socket?.sendMessage(message: vertoLogin.encode())
        }
    }
    
    func onSocketDisconnected(reconnect: Bool, region: Region?) {
        if reconnect {
            Logger.log.i(message: "TxClient:: SocketDelegate  Reconnecting")
            if pendingCallDecline {
                isReconnectPendingForCallKitDecline = true
            }
            connectionGeneration &+= 1
            let reconnectGeneration = connectionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + TxClient.RECONNECT_BUFFER) { [weak self] in
                guard let self, self.connectionGeneration == reconnectGeneration else { return }
                do {
                    var updatedServerConfig = self.serverConfiguration

                    // Override region only if region is NOT nil - fallack mechanism for failed refion
                    if region != nil {
                        updatedServerConfig = TxServerConfiguration(
                            signalingServer: nil, // Pass nil to rebuild URL without region prefix
                            webRTCIceServers: updatedServerConfig.webRTCIceServers,
                            environment: updatedServerConfig.environment,
                            pushMetaData: updatedServerConfig.pushMetaData,
                            region: .auto
                        )
                    }

                    guard let reconnectConfig = self.txConfig ?? self.storedTxConfig else {
                        Logger.log.e(message: "TxClient:: SocketDelegate reconnect skipped - missing config")
                        self.cleanupPendingCallKitDecline(reason: "decline_push reconnect skipped because config is missing")
                        return
                    }
                    try self.startConnection(txConfig: reconnectConfig, serverConfiguration: updatedServerConfig, reconnecting: true)
                    self.isReconnectPendingForCallKitDecline = false
                } catch let error {
                    Logger.log.e(message: "TxClient:: SocketDelegate reconnect error" + error.localizedDescription)
                    self.cleanupPendingCallKitDecline(reason: "decline_push reconnect failed")
                }
            }
            return
        }

        Logger.log.i(message: "TxClient:: SocketDelegate onSocketDisconnected()")
        cleanupPendingCallKitDecline(reason: "socket disconnected before decline_push login completed")
        connectionGeneration &+= 1
        self.socket = nil
        self.sessionId = nil
        self.hasAuthenticatedSession = false
        self.isReconnectingSession = false
        resetPushVariables()
        self.delegate?.onSocketDisconnected()
    }

    func onSocketError(error: Error) {
        Logger.log.i(message: "TxClient:: SocketDelegate onSocketError()")
        if pendingCallDecline && !isReconnectPendingForCallKitDecline {
            cleanupPendingCallKitDecline(reason: "socket error before decline_push login completed")
        }
        self.delegate?.onSocketDisconnected()
        Logger.log.e(message:"TxClient:: Socket Error" +  error.localizedDescription)
    }

    /**
     Each time we receive a message throught  the WSS this method will be called.
     Here we are checking the mesaging
     */
    func onMessageReceived(message: String) {
        Logger.log.i(message: "TxClient:: SocketDelegate onMessageReceived() message: \(message)")
        
        let messageGeneration = connectionGeneration
        // Post notification for websocket message capture
        NotificationCenter.default.post(name: .telnyxWebSocketMessageReceived, object: nil, userInfo: ["message": message])
        
        guard connectionGeneration == messageGeneration,
              let vertoMessage = Message().decode(message: message) else { return }
        self.signalingHealthMonitor.signalingMessageReceived(vertoMessage)
        
        // Process message through AI Assistant Manager
        if let messageDict = try? JSONSerialization.jsonObject(with: Data(message.utf8), options: []) as? [String: Any] {
            _ = self.aiAssistantManager.processIncomingMessage(messageDict)
        }

        guard connectionGeneration == messageGeneration else { return }
        if handleStalePushCleanupResponse(vertoMessage) {
            return
        }
        
       // FileLogger().log(message)

        //Check if server is sending an error code
        if let error = vertoMessage.serverError {
            if let attachCallId, attachCallId == vertoMessage.id {
                let callId = (pushMetaData?["call_id"] as? String).flatMap(UUID.init(uuidString:))
                finishFailedPush(callId: callId, reason: CallTerminationReason(cause: "REMOTE_ERROR"))
                return
            }
            let message: String = error["message"] as? String ?? "Unknown"
            let codeInt: Int = error["code"] as? Int ?? 0
            let code: String = String(codeInt)

            // Use the existing ServerErrorReason.signalingServerError approach
            let err = TxError.serverError(reason: .signalingServerError(message: message, code: code))
            self.delegate?.onClientError(error: err)
            guard connectionGeneration == messageGeneration else { return }
        }

        //Check if we are getting the new sessionId in response to the "login" message.
        if let result = vertoMessage.result {
            // Process gateway state result.
            if let params = result["params"] as? [String: Any],
               let state = params["state"] as? String,
               let gatewayState = GatewayStates(rawValue: state) {
                Logger.log.i(message: "GATEWAY_STATE RESULT HERE: \(state)")
                if let voiceSdkId = vertoMessage.voiceSdkId {
                    self.voiceSdkId = voiceSdkId
                    self.voiceSdkIdRegion = self.serverConfiguration.region
                }
                Logger.log.i(message: "VDK \(String(describing: vertoMessage.voiceSdkId))")
                
                // Capture call_report_id and voice_sdk_id for SDK call reporting
                if let callReportId = params["call_report_id"] as? String {
                    self.socket?.callReportId = callReportId
                    Logger.log.i(message: "TelnyxCallReportCollector: Captured call_report_id from REGED: \(callReportId)")
                } else {
                    Logger.log.w(message: "TelnyxCallReportCollector: No call_report_id found in REGED params: \(params.keys.joined(separator: ", "))")
                }
                self.socket?.voiceSdkId = vertoMessage.voiceSdkId
                
                self.updateGatewayState(newState: gatewayState)
                guard connectionGeneration == messageGeneration else { return }
              
            }
            
            //process disable push notification
            if let disablePushResult = vertoMessage.result {
                if let message = disablePushResult["message"] as? String {
                    if(vertoMessage.method == .DISABLE_PUSH){
                        Logger.log.i(message: "DisablePushMessage.DISABLE_PUSH_SUCCESS_MESSAGE")
                        self.delegate?.onPushDisabled(success: true, message: message)
                        guard connectionGeneration == messageGeneration else { return }
                    }
                }
            }
            
            //process ICE restart response (updateMedia)
            if let action = result["action"] as? String,
               action == "updateMedia",
               let callID = result["callID"] as? String,
               let callUUID = UUID(uuidString: callID),
               let call = call(forSocketCallId: callUUID) {
                call.handleVertoMessage(message: vertoMessage, dataMessage: message, txClient: self)
                // For ICE restart, we don't need to process sessionId, so we can return here
                return
            }

            guard let sessionId = result["sessid"] as? String, !sessionId.isEmpty else { return }
            // Only server-confirmed identity may be used by subsequent reconnects.
            self.sessionId = sessionId
            hasAuthenticatedSession = true
            self.voiceSdkIdRegion = self.serverConfiguration.region
            if let voiceSdkId = vertoMessage.voiceSdkId {
                self.voiceSdkId = voiceSdkId
            }
            self.delegate?.onSessionUpdated(sessionId: sessionId)
            
        } else {
            //Forward message to call based on it's uuid
            if let params = vertoMessage.params,
               let callUUIDString = params["callID"] as? String,
               let callUUID = UUID(uuidString: callUUIDString),
               let call = call(forSocketCallId: callUUID) {
                call.handleVertoMessage(message: vertoMessage, dataMessage: message, txClient: self)
                guard connectionGeneration == messageGeneration else { return }
            }
            

            Logger.log.i(message: "VDK \(String(describing: vertoMessage.voiceSdkId))")

            //Parse incoming Verto message
            switch vertoMessage.method {
                case .CLIENT_READY:
                    // Once the client logs into the backend, a registration process starts.
                    // Clients can receive or place calls when they are fully registered into the backend.
                    // If a client try to call beforw been registered, a GATEWAY_DOWN error is received.
                    // Therefore, we need to check the gateway state once we have successfully loged in:
                    self.requestGatewayState()
                    // If we are going to receive an incoming call
                    if let params = vertoMessage.params,
                       let _ = params["reattached_sessions"] {
                    }
                    
                    break

                case .INVITE:
                    if let params = vertoMessage.params {
                        guard let sdp = params["sdp"] as? String,
                              let callId = params["callID"] as? String,
                              let uuid = UUID(uuidString: callId) else {
                            return
                        }

                        // Only a usable INVITE resolves the pending push flow.
                        // Malformed messages must leave the watchdog armed.
                        if isCallFromPush {
                            pushCallState = .inviteReceived
                        }
                        if isWaitingForInviteAfterPush {
                            Logger.log.i(message: "TxClient:: INVITE received - stopping timeout timer for VoIP push call")
                            stopInviteTimeout()
                        }
                        
                        if let voiceSdkId = vertoMessage.voiceSdkId {
                            self.voiceSdkId = voiceSdkId
                            self.voiceSdkIdRegion = self.serverConfiguration.region
                        }

                        let callerName = params["caller_id_name"] as? String ?? ""
                        let callerNumber = params["caller_id_number"] as? String ?? ""
                        let telnyxSessionId = params["telnyx_session_id"] as? String ?? ""
                        let telnyxLegId = params["telnyx_leg_id"] as? String ?? ""
                        
                        if telnyxSessionId.isEmpty {
                            Logger.log.w(message: "TxClient:: Telnyx Session ID unavailable on INVITE message")
                        }
                        if telnyxLegId.isEmpty {
                            Logger.log.w(message: "TxClient:: Telnyx Leg ID unavailable on INVITE message")
                        }
                        
                        var customHeaders = [String:String]()
                        if params["dialogParams"] is [String:Any] {
                            do {
                                let dataDecoded = try JSONDecoder().decode(CustomHeaderData.self, from: message.data(using: .utf8)!)
                                dataDecoded.params.dialogParams.custom_headers.forEach { xHeader in
                                    customHeaders[xHeader.name] = xHeader.value
                                }
                            } catch {
                                Logger.log.e(message: "Custom header decoding error: \(error)")
                            }
                        }
                        self.createIncomingCall(callerName: callerName,
                                                callerNumber: callerNumber,
                                                callId: uuid,
                                                remoteSdp: sdp,
                                                telnyxSessionId: telnyxSessionId,
                                                telnyxLegId: telnyxLegId,
                                                customHeaders: customHeaders)
                        if connectionGeneration == messageGeneration && isCallFromPush {
                            /*FileLogger.shared.log("INVITE : \(message) \n")
                            FileLogger.shared.log("INVITE telnyxLegId: \(telnyxLegId) \n") */
                            self.sendFileLogs = true
                        }

                    }

                    break;
            case .ATTACH:
                Logger.log.i(message: "Attach Received")
                if let params = vertoMessage.params {
                    guard let sdp = params["sdp"] as? String,
                          let callId = params["callID"] as? String,
                          let uuid = UUID(uuidString: callId) else {
                        return
                    }

                    // A locally ended call must never be restored. Re-send BYE
                    // on every stale ATTACH so a previously lost write is retried.
                    if localHangups[uuid] != nil {
                        sendByeForLocalHangup(callId: uuid)
                        break
                    }

                    // This ATTACH belongs to the live call being recovered.
                    stopReconnectTimeout()

                    // ATTACH is a successful terminal outcome for the pending
                    // replay wait. Do not let the INVITE watchdog end this call.
                    stopInviteTimeout()
                    
                    if let voiceSdkId = vertoMessage.voiceSdkId {
                        self.voiceSdkId = voiceSdkId
                        self.voiceSdkIdRegion = self.serverConfiguration.region
                    }

                    let callerName = params["caller_id_name"] as? String ?? ""
                    let callerNumber = params["caller_id_number"] as? String ?? ""
                    let telnyxSessionId = params["telnyx_session_id"] as? String ?? ""
                    let telnyxLegId = params["telnyx_leg_id"] as? String ?? ""
                    
                    if telnyxSessionId.isEmpty {
                        Logger.log.w(message: "TxClient:: Telnyx Session ID unavailable on INVITE message")
                    }
                    if telnyxLegId.isEmpty {
                        Logger.log.w(message: "TxClient:: Telnyx Leg ID unavailable on INVITE message")
                    }
                    
                    var customHeaders = [String:String]()
                    if params["dialogParams"] is [String:Any] {
                        do {
                            let dataDecoded = try JSONDecoder().decode(CustomHeaderData.self, from: message.data(using: .utf8)!)
                            dataDecoded.params.dialogParams.custom_headers.forEach { xHeader in
                                customHeaders[xHeader.name] = xHeader.value
                            }
                        } catch {
                            Logger.log.e(message: "Custom header decoding error: \(error)")
                        }
                    }

                    Logger.log.i(message: "isAudioEnabled : \(self.isAudioDeviceEnabled)")
                    self.createIncomingCall(callerName: callerName,
                                            callerNumber: callerNumber,
                                            callId: uuid,
                                            remoteSdp: sdp,
                                            telnyxSessionId: telnyxSessionId,
                                            telnyxLegId: telnyxLegId,
                                            customHeaders: customHeaders,
                                            isAttach: true
                    )
                }
                 break;
                //Mark: to send meassage to pong
            case .PING:
                // Only reply to ping if we are authenticated (registered).
                // During push flow the socket is unauthenticated until the user
                // answers and performLogin completes. Sending pong on an
                // unauthenticated socket triggers a 401 error from the server
                // which corrupts SDK state and prevents future calls.
                if self.gatewayState == .REGED {
                    self.socket?.sendMessage(message: message)
                } else {
                    Logger.log.i(message: "TxClient:: Ignoring PING - not yet authenticated (gateway: \(self.gatewayState))")
                }
                break;
                default:
                    Logger.log.i(message: "TxClient:: SocketDelegate Default method")
                    break
            }
        }
    }

    func callIceConnectionStateUpdated(call: Call, state: RTCIceConnectionState) {
        self.signalingHealthMonitor.iceConnectionStateDidChange(call, state: state)
    }

    func callPeerConnectionStateUpdated(call: Call, state: RTCPeerConnectionState) {
        self.signalingHealthMonitor.peerConnectionStateDidChange(call, state: state)
    }

    func callIceRestartCompleted(call: Call) {
        self.signalingHealthMonitor.iceRestartDidComplete(for: call)
    }

    func callIceRestartFailed(call: Call, error: Error) {
        self.signalingHealthMonitor.iceRestartRequestDidFail(for: call, error: error)
    }
}

// MARK: - Audio session configurations
extension TxClient {
    internal func resetAudioConfiguration() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playback,
                mode: .default,
                options: [.mixWithOthers]
            )
        } catch {
            Logger.log.e(message: "Failed to set audio session category: \(error)")
        }
    }

    /// WebRTC's audio unit applies this global configuration when it starts. Without it,
    /// WebRTC would replace the call options on a session CallKit has already activated.
    internal static func setDefaultCallAudioConfiguration() {
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.categoryOptions = Peer.callAudioCategoryOptions
        RTCAudioSessionConfiguration.setWebRTC(configuration)
    }

    internal func setupCorrectAudioConfiguration() {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.lockForConfiguration()
        
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.categoryOptions = Peer.callAudioCategoryOptions
        
        do {
            try rtcAudioSession.setConfiguration(configuration)
        } catch {
            Logger.log.e(message: "Failed to set RTC audio session configuration: \(error)")
        }
        
        rtcAudioSession.unlockForConfiguration()
    }

    /// Forwards an app-owned audio session activation to WebRTC without configuring or
    /// activating the session.
    ///
    /// WebRTC's audio unit applies `RTCAudioSessionConfiguration.webRTC()` when it starts,
    /// so the app's current settings are copied there first. WebRTC is then told the
    /// session is active before its audio unit is enabled.
    internal func forwardAppManagedAudioActivation(_ audioSession: AVAudioSession) {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let wasAudioEnabled = rtcAudioSession.isAudioEnabled
        Logger.log.i(message: "TxClient:: forwarding audio activation (app-managed audio session); currentlyEnabled=\(wasAudioEnabled)")
        AudioSessionOwnership.mirrorApplicationAudioConfiguration(from: audioSession)
        if !wasAudioEnabled {
            rtcAudioSession.audioSessionDidActivate(audioSession)
        }
        rtcAudioSession.isAudioEnabled = true
        Logger.log.i(message: "TxClient:: audio activation forwarded; isAudioEnabled=\(rtcAudioSession.isAudioEnabled)")
    }

    /// Forwards an app-owned audio session deactivation to WebRTC without changing the
    /// session's category or deactivating it.
    internal func forwardAppManagedAudioDeactivation(_ audioSession: AVAudioSession) {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        let wasAudioEnabled = rtcAudioSession.isAudioEnabled
        Logger.log.i(message: "TxClient:: forwarding audio deactivation (app-managed audio session); currentlyEnabled=\(wasAudioEnabled)")
        if wasAudioEnabled {
            rtcAudioSession.audioSessionDidDeactivate(audioSession)
        }
        rtcAudioSession.isAudioEnabled = false
        Logger.log.i(message: "TxClient:: audio deactivation forwarded; isAudioEnabled=\(rtcAudioSession.isAudioEnabled)")
    }

    @discardableResult
    internal func setAudioSessionActive(_ active: Bool) -> Bool {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        var succeeded = false
        rtcAudioSession.lockForConfiguration()
        do {
            try rtcAudioSession.setActive(active)
            rtcAudioSession.isAudioEnabled = active
            succeeded = true
        } catch {
            Logger.log.e(message: "Failed to set audio session active: \(error)")
        }
        rtcAudioSession.unlockForConfiguration()
        return succeeded
    }
}
