//
//  TxConfig.swift
//  TelnyxRTC
//
//  Created by Guillermo Battistel on 03/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import Foundation

public enum PushEnvironment: String {
    case production = "production"
    case debug = "debug"
}

/// Describes who configures and activates the shared audio session (`AVAudioSession`)
/// for calls created by a client.
///
/// - SeeAlso: `TxConfig.audioSessionManagement`
public enum AudioSessionManagement: String {
    /// The SDK configures the audio session at call setup and runs its audio recovery
    /// activation cycles, exactly as it did before this option existed. This is the default.
    case sdkManaged
    /// The app owns the audio session (for example when the app drives its own `CXProvider`
    /// and applies its own `AVAudioSession` category, mode and options). The SDK performs no
    /// automatic session configuration or activation at call setup or during audio recovery.
    /// CallKit activation and deactivation are still forwarded to the WebRTC audio session
    /// through `TxClient.enableAudioSession(audioSession:)` and
    /// `TxClient.disableAudioSession(audioSession:)`, which remain app-invoked and keep
    /// their documented behaviour.
    case appManaged
}

/// This structure is intended to used for Telnyx SDK configurations.
public struct TxConfig {


    /// Default timeout value for reconnection attempts in seconds.
    /// After this period, if a call hasn't successfully reconnected, it will be terminated.
    public static let DEFAULT_TIMEOUT = 60.0

    // MARK: - Properties
    public internal(set) var sipUser: String?
    public internal(set) var password: String?
    public internal(set) var token: String?
    public internal(set) var pushNotificationConfig: TxPushConfig?

    public internal(set) var ringBackTone: String?
    public internal(set) var ringtone: String?
    public internal(set) var reconnectClient: Bool = true
    public internal(set) var pushEnvironment: PushEnvironment?
    /// Enables native iOS missed call push notifications by tagging the user agent as `iOS-mpn-<version>`.
    public internal(set) var enableMissedCallNotifications: Bool = false
    
    /// Enables WebRTC communication statistics reporting to Telnyx servers.
    /// - Note: This flag is different from `logLevel`:
    ///   - `debug`: When enabled, sends WebRTC communication statistics to Telnyx servers for monitoring and debugging purposes.
    ///     See `WebRTCStatsReporter` class for details on the statistics collected.
    ///   - `logLevel`: Controls console log output in Xcode when running the app in debug mode.
    /// - Important: The `debug` flag is disabled by default to minimize data usage.
    public internal(set) var debug: Bool = false
    
    /// Controls whether the SDK should force TURN relay for peer connections.
    /// When enabled, the SDK will only use TURN relay candidates for ICE gathering,
    /// which prevents the "local network access" permission popup from appearing.
    /// - Note: Enabling this may affect the quality of calls when devices are on the same local network,
    ///         as all media will be relayed through TURN servers.
    /// - Important: This setting is disabled by default to maintain optimal call quality.
    public internal(set) var forceRelayCandidate: Bool = false
    
    /// Controls whether the SDK should deliver call quality metrics
    public internal(set) var enableQualityMetrics: Bool = false
    
    /// Controls whether the SDK should send WebRTC statistics via socket
    /// - Note: This flag is independent of `debug` and `enableQualityMetrics`:
    ///   - `debug`: Enables WebRTC stats collection and real-time metrics
    ///   - `enableQualityMetrics`: Enables call quality metrics calculation
    ///   - `sendWebRTCStatsViaSocket`: Enables sending collected stats via socket to Telnyx servers
    /// - Important: This flag is disabled by default to minimize network traffic
    public internal(set) var sendWebRTCStatsViaSocket: Bool = false
    
    
    /// Maximum time (in seconds) the SDK will attempt to reconnect a call after network disruption.
    /// - If a call is successfully reconnected within this time, the call continues normally.
    /// - If reconnection fails after this timeout period, the call will be terminated and a `reconnectFailed` error will be triggered.
    /// - Default value is 60 seconds (defined by `DEFAULT_TIMEOUT`).
    /// - This timeout helps prevent calls from being stuck in a "reconnecting" state indefinitely.
    public internal(set) var reconnectTimeout: Double = DEFAULT_TIMEOUT
    
    /// Custom logger implementation for handling SDK logs
    /// If not provided, the default logger will be used
    public internal(set) var customLogger: TxLogger?
    
    /// Controls whether the SDK should use trickle ICE for WebRTC signaling.
    /// When enabled, ICE candidates are sent individually as they are discovered,
    /// rather than waiting for all candidates to be gathered before sending the offer/answer.
    /// - Note: This improves call setup time by allowing ICE connectivity checks to start earlier.
    /// - Important: This setting is disabled by default to maintain compatibility with existing implementations.
    public internal(set) var useTrickleIce: Bool = false
    
    /// Enable automatic call quality reporting to voice-sdk-proxy.
    /// When enabled, WebRTC stats are collected periodically during calls
    /// and posted to the voice-sdk-proxy /call_report endpoint when the call ends.
    /// - Important: This setting is enabled by default.
    public internal(set) var enableCallReports: Bool = true
    
    /// Interval in seconds for collecting call statistics.
    /// Stats are aggregated over each interval and stored locally until call end.
    /// - Important: Default is 5 seconds.
    public internal(set) var callReportInterval: TimeInterval = 5.0
    
    /// Minimum log level to capture for call reports ("debug", "info", "warn", "error").
    /// - Important: Default is "debug" to capture all logs.
    public internal(set) var callReportLogLevel: String = "debug"
    
    /// Maximum number of log entries to buffer per call.
    /// - Important: Default is 1000 entries to prevent memory issues on long calls.
    public internal(set) var callReportMaxLogEntries: Int = 1000

    /// Opt-in flag for push-when-active multi-device flows.
    ///
    /// When `true`, the SDK signals to the Telnyx backend during login that this
    /// device should be considered active for the purposes of incoming push
    /// notifications, and includes the configured VoIP push token in the
    /// `telnyx_rtc.answer` payload as `answered_device_token`. The backend uses
    /// that token to exclude the answering device from the answered-elsewhere /
    /// picked-off notification that is delivered to the remaining devices.
    ///
    /// The token is sourced internally from `pushNotificationConfig.pushDeviceToken`,
    /// so apps do not need to pass it again when calling `call.answer()`.
    /// - Important: Default is `false` to preserve existing single-device behaviour.
    public internal(set) var pushWhenActive: Bool = false

    /// Controls who configures and activates the shared audio session during calls.
    ///
    /// - `.sdkManaged` (default): the SDK applies its call audio session configuration
    ///   at call setup (`useManualAudio`, category, mode, category options and preferred
    ///   I/O buffer) and runs its audio recovery activation cycles, exactly as in
    ///   previous releases.
    /// - `.appManaged`: the app owns the audio session. The SDK performs no automatic
    ///   session category, mode, options, buffer or activation writes at call setup or
    ///   during audio recovery, and does not force WebRTC manual-audio mode. SDK-provided
    ///   ringtones still play, but the SDK does not configure or activate the session for
    ///   them; keep an active session while a call rings if you rely on SDK-provided
    ///   tones. CallKit activation and deactivation are still forwarded to the WebRTC
    ///   audio session through `TxClient.enableAudioSession(audioSession:)` and
    ///   `TxClient.disableAudioSession(audioSession:)`.
    ///
    /// - Important: Choose this value when creating `TxConfig`, before `connect()`. Calls
    ///   created while this is `.appManaged` leave the audio session untouched; calls
    ///   created before, and their peers, keep the policy they were created with.
    public internal(set) var audioSessionManagement: AudioSessionManagement = .sdkManaged

    // MARK: - Initializers

    /// Constructor for the Telnyx SDK configuration using SIP credentials.
    /// - Parameters:
    ///   - sipUser: The SIP username for authentication
    ///   - password: The password associated with the SIP user
    ///   - pushDeviceToken: (Optional) The device's push notification token, required for receiving inbound call notifications
    ///   - ringtone: (Optional) The audio file name to play for incoming calls (e.g., "my-ringtone.mp3")
    ///   - ringBackTone: (Optional) The audio file name to play while making outbound calls (e.g., "my-ringbacktone.mp3")
    ///   - pushEnvironment: (Optional) The push notification environment (production or debug)
    ///   - logLevel: (Optional) The verbosity level for SDK logs (defaults to `.none`)
    ///   - customLogger: (Optional) Custom logger implementation for handling SDK logs. If not provided, the default logger will be used
    ///   - reconnectClient: (Optional) Whether the client should attempt to reconnect automatically. Default is true.
    ///   - debug: (Optional) Enables WebRTC communication statistics reporting to Telnyx servers. Default is false.
    ///   - forceRelayCandidate: (Optional) Controls whether the SDK should force TURN relay for peer connections. Default is false.
    ///   - enableQualityMetrics: (Optional) Controls whether the SDK should deliver call quality metrics. Default is false.
    ///   - sendWebRTCStatsViaSocket: (Optional) Whether to send WebRTC statistics via socket to Telnyx servers. Default is false.
    ///   - reconnectTimeOut: (Optional) Maximum time in seconds the SDK will attempt to reconnect a call after network disruption. Default is 60 seconds.
    ///   - useTrickleIce: (Optional) Controls whether the SDK should use trickle ICE for WebRTC signaling. Default is false.
    ///   - enableCallReports: (Optional) Enable automatic call quality reporting to voice-sdk-proxy. Default is true.
    ///   - callReportInterval: (Optional) Interval in seconds for collecting call statistics. Default is 5.0.
    ///   - callReportLogLevel: (Optional) Minimum log level to capture for call reports. Default is "debug".
    ///   - enableMissedCallNotifications: (Optional) Enables native iOS missed call push notifications by tagging the user agent as `iOS-mpn-<version>`. Default is false.
    ///   - callReportMaxLogEntries: (Optional) Maximum number of log entries to buffer per call. Default is 1000.
    ///   - pushWhenActive: (Optional) Opt-in flag for push-when-active multi-device flows. When true, the SDK includes the configured VoIP push token in the `telnyx_rtc.answer` payload as `answered_device_token` and signals `push_when_active = "true"` during login. Default is false.
    ///   - audioSessionManagement: (Optional) Controls who configures and activates the audio session during calls. `.sdkManaged` (default) keeps the SDK-managed behaviour of previous releases; `.appManaged` makes the app own the audio session, so the SDK performs no automatic session configuration or activation at call setup or during audio recovery. See `TxConfig.audioSessionManagement` for the full contract.
    public init(sipUser: String, password: String,
                pushDeviceToken: String? = nil,
                ringtone: String? = nil,
                ringBackTone: String? = nil,
                pushEnvironment: PushEnvironment? = nil,
                enableMissedCallNotifications: Bool = false,
                logLevel: LogLevel = .none,
                customLogger: TxLogger? = nil,
                reconnectClient: Bool = true,
                debug: Bool = false,
                forceRelayCandidate: Bool = false,
                enableQualityMetrics: Bool = false,
                sendWebRTCStatsViaSocket: Bool = false,
                reconnectTimeOut: Double = DEFAULT_TIMEOUT,
                useTrickleIce: Bool = false,
                enableCallReports: Bool = true,
                callReportInterval: TimeInterval = 5.0,
                callReportLogLevel: String = "debug",
                callReportMaxLogEntries: Int = 1000,
                pushWhenActive: Bool = false,
                audioSessionManagement: AudioSessionManagement = .sdkManaged
    ) {
        self.sipUser = sipUser
        self.password = password
        if let pushToken = pushDeviceToken {
            //Create a notification configuration if there's an available a device push notification token
            pushNotificationConfig = TxPushConfig(pushDeviceToken: pushToken)
        }
        self.ringBackTone = ringBackTone
        self.ringtone = ringtone
        self.reconnectClient = reconnectClient
        self.pushEnvironment = pushEnvironment
        self.enableMissedCallNotifications = enableMissedCallNotifications
        self.debug = debug
        self.forceRelayCandidate = forceRelayCandidate
        self.customLogger = customLogger
        self.reconnectClient = reconnectClient
        self.enableQualityMetrics = enableQualityMetrics
        self.sendWebRTCStatsViaSocket = sendWebRTCStatsViaSocket
        self.reconnectTimeout = reconnectTimeOut
        self.useTrickleIce = useTrickleIce
        self.enableCallReports = enableCallReports
        self.callReportInterval = callReportInterval
        self.callReportLogLevel = callReportLogLevel
        self.callReportMaxLogEntries = callReportMaxLogEntries
        self.pushWhenActive = pushWhenActive
        self.audioSessionManagement = audioSessionManagement
        Logger.log.verboseLevel = logLevel
        Logger.log.customLogger = customLogger ?? TxDefaultLogger()
    }

    /// Constructor for the Telnyx SDK configuration using JWT token authentication.
    /// - Parameters:
    ///   - token: JWT token generated from https://developers.telnyx.com/docs/v2/webrtc/quickstart
    ///   - pushDeviceToken: (Optional) The device's push notification token, required for receiving inbound call notifications
    ///   - ringtone: (Optional) The audio file name to play for incoming calls (e.g., "my-ringtone.mp3")
    ///   - ringBackTone: (Optional) The audio file name to play while making outbound calls (e.g., "my-ringbacktone.mp3")
    ///   - pushEnvironment: (Optional) The push notification environment (production or debug)
    ///   - logLevel: (Optional) The verbosity level for SDK logs (defaults to `.none`)
    ///   - customLogger: (Optional) Custom logger implementation for handling SDK logs. If not provided, the default logger will be used
    ///   - reconnectClient: (Optional) Whether the client should attempt to reconnect automatically. Default is true.
    ///   - debug: (Optional) Enables WebRTC communication statistics reporting to Telnyx servers. Default is false.
    ///   - forceRelayCandidate: (Optional) Controls whether the SDK should force TURN relay for peer connections. Default is false.
    ///   - enableQualityMetrics: (Optional) Controls whether the SDK should deliver call quality metrics. Default is false.
    ///   - sendWebRTCStatsViaSocket: (Optional) Whether to send WebRTC statistics via socket to Telnyx servers. Default is false.
    ///   - reconnectTimeOut: (Optional) Maximum time in seconds the SDK will attempt to reconnect a call after network disruption. Default is 60 seconds.
    ///   - useTrickleIce: (Optional) Controls whether the SDK should use trickle ICE for WebRTC signaling. Default is false.
    ///   - enableCallReports: (Optional) Enable automatic call quality reporting to voice-sdk-proxy. Default is true.
    ///   - callReportInterval: (Optional) Interval in seconds for collecting call statistics. Default is 5.0.
    ///   - callReportLogLevel: (Optional) Minimum log level to capture for call reports. Default is "debug".
    ///   - enableMissedCallNotifications: (Optional) Enables native iOS missed call push notifications by tagging the user agent as `iOS-mpn-<version>`. Default is false.
    ///   - callReportMaxLogEntries: (Optional) Maximum number of log entries to buffer per call. Default is 1000.
    ///   - pushWhenActive: (Optional) Opt-in flag for push-when-active multi-device flows. When true, the SDK includes the configured VoIP push token in the `telnyx_rtc.answer` payload as `answered_device_token` and signals `push_when_active = "true"` during login. Default is false.
    ///   - audioSessionManagement: (Optional) Controls who configures and activates the audio session during calls. `.sdkManaged` (default) keeps the SDK-managed behaviour of previous releases; `.appManaged` makes the app own the audio session, so the SDK performs no automatic session configuration or activation at call setup or during audio recovery. See `TxConfig.audioSessionManagement` for the full contract.
    public init(token: String,
                pushDeviceToken: String? = nil,
                ringtone: String? = nil,
                ringBackTone: String? = nil,
                pushEnvironment: PushEnvironment? = nil,
                enableMissedCallNotifications: Bool = false,
                logLevel: LogLevel = .none,
                customLogger: TxLogger? = nil,
                reconnectClient: Bool = true,
                debug: Bool = false,
                forceRelayCandidate: Bool = false,
                enableQualityMetrics: Bool = false,
                sendWebRTCStatsViaSocket: Bool = false,
                reconnectTimeOut: Double = DEFAULT_TIMEOUT,
                useTrickleIce: Bool = false,
                enableCallReports: Bool = true,
                callReportInterval: TimeInterval = 5.0,
                callReportLogLevel: String = "debug",
                callReportMaxLogEntries: Int = 1000,
                pushWhenActive: Bool = false,
                audioSessionManagement: AudioSessionManagement = .sdkManaged
    ) {
        self.token = token
        if let pushToken = pushDeviceToken {
            //Create a notification configuration if there's an available a device push notification token
            pushNotificationConfig = TxPushConfig(pushDeviceToken: pushToken)
        }
        self.ringBackTone = ringBackTone
        self.ringtone = ringtone
        self.pushEnvironment = pushEnvironment
        self.enableMissedCallNotifications = enableMissedCallNotifications
        self.debug = debug
        self.forceRelayCandidate = forceRelayCandidate
        self.enableQualityMetrics = enableQualityMetrics
        self.sendWebRTCStatsViaSocket = sendWebRTCStatsViaSocket
        self.customLogger = customLogger
        self.reconnectClient = reconnectClient
        self.reconnectTimeout = reconnectTimeOut
        self.useTrickleIce = useTrickleIce
        self.enableCallReports = enableCallReports
        self.callReportInterval = callReportInterval
        self.callReportLogLevel = callReportLogLevel
        self.callReportMaxLogEntries = callReportMaxLogEntries
        self.pushWhenActive = pushWhenActive
        self.audioSessionManagement = audioSessionManagement
        Logger.log.verboseLevel = logLevel
        Logger.log.customLogger = customLogger ?? TxDefaultLogger()
    }

    // MARK: - Methods

    /// Validate if TxConfig parameters are valid
    /// - Throws: Throws TxConfig parameters errors
    public func validateParams() throws {
        Logger.log.i(message: "TxConfig :: validateParams()")
        //Check if user has entered username and password parameters
        if let password = self.password,
           let user = self.sipUser {
            if (password.isEmpty && user.isEmpty) {
                throw TxError.clientConfigurationFailed(reason: .userNameAndPasswordAreRequired)
            }
            if (password.isEmpty) {
                throw TxError.clientConfigurationFailed(reason: .passwordIsRequired)
            }
            if (user.isEmpty) {
                throw TxError.clientConfigurationFailed(reason: .userNameIsRequired)
            }
        } else {
            //check if user has entered token as login
            if let token = self.token,
               token.isEmpty {
                throw TxError.clientConfigurationFailed(reason: .tokenIsRequired)
            }
        }
    }
}
