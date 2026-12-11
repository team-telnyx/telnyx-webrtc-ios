//
//  AudioSessionOwnership.swift
//  TelnyxRTC
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import AVFoundation
import Foundation
import TelnyxWebRTC

/// Process-wide bookkeeping for `TxConfig.AudioSessionManagementMode`.
///
/// `AVAudioSession`, `RTCAudioSession` and WebRTC's global `RTCAudioSessionConfiguration`
/// are shared by every `TxClient` in the process, while the management mode is chosen per
/// connection. This type keeps the shared state consistent with the mode in use:
///
/// - It tracks the mode of every live peer connection and logs a warning when peers with
///   different modes overlap, because neither mode can be honoured for both.
/// - In app-managed mode it copies the application's category, mode, options and I/O buffer
///   duration into WebRTC's global configuration, which WebRTC's audio unit applies when it
///   starts. It restores the SDK configuration before the next SDK-managed call.
enum AudioSessionOwnership {

    private static let lock = NSLock()
    private static var livePeerModes: [ObjectIdentifier: TxConfig.AudioSessionManagementMode] = [:]
    private static var savedSDKConfiguration: SavedConfiguration?

    private struct SavedConfiguration {
        let category: String
        let mode: String
        let categoryOptions: AVAudioSession.CategoryOptions
        let ioBufferDuration: TimeInterval
    }

    // MARK: - Live peer tracking

    /// Records a live peer connection and its mode.
    ///
    /// - Returns: `true` when another live peer uses a different mode. The SDK logs a
    ///   warning in that case and otherwise keeps going.
    @discardableResult
    static func register(_ peer: AnyObject, mode: TxConfig.AudioSessionManagementMode) -> Bool {
        lock.lock()
        let otherModes = Set(livePeerModes.values)
        livePeerModes[ObjectIdentifier(peer)] = mode
        lock.unlock()

        let hasConflict = otherModes.contains { $0 != mode }
        if hasConflict {
            Logger.log.w(message: "[AUDIO_OWNERSHIP] A call with \(mode.rawValue) audio session management started while another call uses a different mode. The audio session is shared by the whole process, so use the same TxConfig.audioSessionManagement for every client.")
        }
        return hasConflict
    }

    /// Removes a peer connection from the live set. Safe to call more than once.
    static func unregister(_ peer: AnyObject) {
        lock.lock()
        livePeerModes.removeValue(forKey: ObjectIdentifier(peer))
        lock.unlock()
    }

    // MARK: - WebRTC global configuration

    /// Copies the application's current audio session settings into WebRTC's global
    /// configuration, so WebRTC's audio unit keeps them when it starts.
    ///
    /// The category, mode, options and the session's current I/O buffer duration are copied
    /// as they are, including system defaults the app never set. The sample rate and channel
    /// counts remain WebRTC's own preferences.
    static func mirrorApplicationAudioConfiguration(from audioSession: AVAudioSession = .sharedInstance()) {
        lock.lock()
        defer { lock.unlock() }

        let configuration = RTCAudioSessionConfiguration.webRTC()
        if savedSDKConfiguration == nil {
            savedSDKConfiguration = SavedConfiguration(category: configuration.category,
                                                       mode: configuration.mode,
                                                       categoryOptions: configuration.categoryOptions,
                                                       ioBufferDuration: configuration.ioBufferDuration)
        }
        configuration.category = audioSession.category.rawValue
        configuration.mode = audioSession.mode.rawValue
        configuration.categoryOptions = audioSession.categoryOptions
        configuration.ioBufferDuration = audioSession.ioBufferDuration
        RTCAudioSessionConfiguration.setWebRTC(configuration)
        Logger.log.i(message: "[AUDIO_OWNERSHIP] Using the app-managed audio session configuration for WebRTC: category=\(configuration.category), mode=\(configuration.mode), options=\(configuration.categoryOptions.rawValue)")
    }

    /// Restores the SDK's WebRTC configuration if an app-managed call replaced it.
    static func restoreSDKAudioConfigurationIfNeeded() {
        lock.lock()
        defer { lock.unlock() }

        guard let saved = savedSDKConfiguration else {
            return
        }
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.category = saved.category
        configuration.mode = saved.mode
        configuration.categoryOptions = saved.categoryOptions
        configuration.ioBufferDuration = saved.ioBufferDuration
        RTCAudioSessionConfiguration.setWebRTC(configuration)
        savedSDKConfiguration = nil
        Logger.log.i(message: "[AUDIO_OWNERSHIP] Restored the SDK-managed WebRTC audio configuration")
    }

    // MARK: - Manual audio

    /// Keeps WebRTC from starting its audio unit, and with it configuring or activating
    /// the audio session, until the application forwards an activation.
    ///
    /// Only `useManualAudio` is written. `isAudioEnabled` is left as it is, so an activation
    /// that the application forwarded before the call was created still takes effect.
    static func requireForwardedActivation() {
        let rtcAudioSession = RTCAudioSession.sharedInstance()
        rtcAudioSession.lockForConfiguration()
        if !rtcAudioSession.useManualAudio {
            rtcAudioSession.useManualAudio = true
        }
        rtcAudioSession.unlockForConfiguration()
        Logger.log.i(message: "[AUDIO_OWNERSHIP] App-managed audio session: WebRTC audio starts on the app's forwarded activation (isAudioEnabled=\(rtcAudioSession.isAudioEnabled))")
    }
}
