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
/// This structure is intended to used for Telnyx SDK configurations.
public struct TxConfig {

    /// Describes who owns the iOS audio session during calls.
    public enum AudioSessionManagement {
        /// Default. The SDK manages the audio session for calls: peer setup configures
        /// the `AVAudioSession` (category, mode, options and the preferred I/O buffer),
        /// WebRTC is kept in manual-audio mode, and audio recovery runs the
        /// SDK-driven activation/deactivation cycles. This preserves the behavior of
        /// every SDK release that shipped before this option existed.
        case sdkManaged
        /// The app owns the audio session (for example a custom CallKit integration).
        /// Peer setup and audio recovery never write the session: no
        /// category/mode/options or preferred I/O buffer changes and no SDK-driven
        /// `setActive` cycles. The app configures and activates the session itself and
        /// forwards CallKit activation/deactivation through
        /// `TxClient.enableAudioSession(audioSession:)` and
        /// `TxClient.disableAudioSession(audioSession:)`, which only toggle WebRTC's
        /// audio enablement in this mode.
        case appManaged
    }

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

    /// Controls who owns the iOS audio session during calls.
    ///
    /// - `.sdkManaged` (default): the SDK configures `AVAudioSession` for calls and
    ///   runs its audio recovery activation/deactivation cycles, exactly as in
    ///   every release before this option existed.
    /// - `.appManaged`: the app owns the audio session. Peer setup and ICE/audio
    ///   recovery do not overwrite app-owned session settings and do not run
    ///   SDK-driven activation/deactivation cycles. The app configures and activates
    ///   the session itself and forwards CallKit activation/deactivation through
    ///   `TxClient.enableAudioSession(audioSession:)` /
    ///   `TxClient.disableAudioSession(audioSession:)`.
    /// - Important: Set this before `TxClient.connect(txConfig:)` so the policy is
    ///   already in place when the first call creates its peer connection.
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
    ///   - audioSessionManagement: (Optional) Controls who owns the iOS audio session during calls. `.sdkManaged` (default) keeps the SDK configuring and
    ///     recovering the audio session; `.appManaged` leaves the session to the app, so peer setup and recovery never write it. See `TxConfig.AudioSessionManagement`.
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
    ///   - audioSessionManagement: (Optional) Controls who owns the iOS audio session during calls. `.sdkManaged` (default) keeps the SDK configuring and
    ///     recovering the audio session; `.appManaged` leaves the session to the app, so peer setup and recovery never write it. See `TxConfig.AudioSessionManagement`.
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
