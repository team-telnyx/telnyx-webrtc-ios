//
//  AppDelegate.swift
//  TelnyxWebRTCDemo
//
//  Created by Guillermo Battistel on 01/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import UIKit
import PushKit
import CallKit
import TelnyxRTC
import SwiftUI

protocol VoIPDelegate: AnyObject {
    func onSocketConnected()
    func onSocketDisconnected()
    func onClientError(error: Error)
    func onClientReady()
    func onSessionUpdated(sessionId: String)
    func onCallStateUpdated(callState: CallState, callId: UUID)
    func onIncomingCall(call: Call)
    func onRemoteCallEnded(callId: UUID, reason: CallTerminationReason?)
    func executeCall(callUUID: UUID, completionHandler: @escaping (_ success: Call?) -> Void)
}

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?
    var telnyxClient : TxClient?
    var currentCall: Call?
    var previousCall: Call?
    var callKitUUID: UUID?
    
    var userDefaults: UserDefaults = UserDefaults.init()
    var isCallOutGoing:Bool = false

    private var pushRegistry = PKPushRegistry.init(queue: DispatchQueue.main)
    weak var voipDelegate: VoIPDelegate?
    var callKitProvider: CXProvider?
    let callKitCallController = CXCallController()
    var audioLifecycleGeneration = 0

   
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Configure for UI testing if needed
        TestConfiguration.configureForTesting()

        // Only create window if not using UIScene (iOS 12 and below)
        // For iOS 13+, window creation is handled by SceneDelegate
        if #available(iOS 13.0, *) {
            // UIScene is available, window will be created by SceneDelegate
        } else {
            // Create window for iOS 12
            window = UIWindow(frame: UIScreen.main.bounds)

            // Create hosting controller with background color
            let splashView = SplashScreen()
                .edgesIgnoringSafeArea(.all)

            let hostingController = UIHostingController(rootView: splashView)

            // Set as root
            window?.rootViewController = hostingController
            window?.makeKeyAndVisible()
        }

        // Instantiate the Telnyx Client SDK
        self.telnyxClient = TxClient()
        self.telnyxClient?.delegate = self
        self.initPushKit()
        self.initCallKit()

        // Observe cellular handover events for debug logging.
        // The TxClient itself observes this notification and triggers an
        // ICE restart on the active call; the demo app only logs the event.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCellularHandoverDetected),
            name: NSNotification.Name("TelnyxCellularHandoverDetected"),
            object: nil
        )

        // Observe SSL cellular handover arming for debug logging.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCellularHandoverArmed),
            name: NSNotification.Name("TelnyxSSLCellularHandoverArmed"),
            object: nil
        )

        // Initialize WebSocketMessageManager to start capturing messages from the beginning
        _ = WebSocketMessageManager.shared

        return true
    }
    
    func applicationWillEnterForeground(_ application: UIApplication) {
        
    }
    
    func applicationDidEnterBackground(_ application: UIApplication) {
        print("AppDelegate: applicationDidEnterBackground")
    }

    /// Logs when the cellular-to-cellular handover detector has been armed
    /// (i.e. a self-signed certificate was accepted for a local/private host).
    @objc private func handleCellularHandoverArmed(_ notification: Notification) {
        print("AppDelegate:: Cellular handover detector armed (self-signed cert accepted for local/private host)")
    }

    /// Logs when a cellular-to-cellular handover is detected (e.g. `4G → 5G`).
    /// Note: the actual ICE restart is handled by `TxClient` which observes
    /// the same notification internally.
    @objc private func handleCellularHandoverDetected(_ notification: Notification) {
        print("AppDelegate:: Cellular-to-cellular handover detected; TxClient will handle ICE restart")
    }

    lazy var dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS "
        return formatter
    }()
    
    
    func initPushKit() {
        pushRegistry.delegate = self
        pushRegistry.desiredPushTypes = Set([.voIP])
    }

    /**
     Initialize callkit framework
     */
    func initCallKit() {
        let configuration = CXProviderConfiguration(localizedName: "TelnyxRTC")
        configuration.maximumCallGroups = 2
        configuration.maximumCallsPerCallGroup = 1
        callKitProvider = CXProvider(configuration: configuration)
        if let provider = callKitProvider {
            provider.setDelegate(self, queue: nil)
        }
    }

    deinit {
        // CallKit has an odd API contract where the developer must call invalidate or the CXProvider is leaked.
        if let provider = callKitProvider {
            provider.invalidate()
        }
    }

    // MARK: - UISceneSession Lifecycle

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        // Called when a new scene session is being created.
        // Use this method to select a configuration to create the new scene with.
        return UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        // Called when the user discards a scene session.
        // If any sessions were discarded while the application was not running, this will be called shortly after application:didFinishLaunchingWithOptions.
        // Use this method to release any resources that were specific to the discarded scenes, as they will not return.
    }

}

// MARK: - PKPushRegistryDelegate
extension AppDelegate: PKPushRegistryDelegate {

    func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        print("pushRegistry:didUpdatePushCredentials:forType:")
        if (type == .voIP) {
            // Store incoming token in user defaults
            let userDefaults = UserDefaults.standard
            let deviceToken = credentials.token.reduce("", {$0 + String(format: "%02X", $1) })
            userDefaults.savePushToken(deviceToken)
            print("Device push token: \(deviceToken)")
        }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        print("pushRegistry:didInvalidatePushTokenForType:")
        if (type == .voIP) {
            // Delete incoming token in user defaults
            let userDefaults = UserDefaults.init()
            userDefaults.deletePushToken()
        }
    }

    /**
     .According to the docs, this delegate method is deprecated by Apple.
    */
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType) {
        print("pushRegistry:didReceiveIncomingPushWithPayload:forType: old")
        if (payload.type == .voIP) {
            self.handleVoIPPushNotification(payload: payload)
        }
    }

    /**
     This delegate method is available on iOS 11 and above. Call the completion handler once the
     */
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        print("pushRegistry:didReceiveIncomingPushWithPayload:forType:completion new: \(payload.dictionaryPayload)")
        if (payload.type == .voIP) {
            self.handleVoIPPushNotification(payload: payload)
        }

        if let version = Float(UIDevice.current.systemVersion), version >= 13.0 {
            completion()
        }
    }

    func handleVoIPPushNotification(payload: PKPushPayload) {
        // Check if this notification should dismiss an existing CallKit call.
        if let aps = payload.dictionaryPayload["aps"] as? [String: Any],
           let alert = aps["alert"] as? String,
           let callEndedReason = PushCallUUIDResolver.callEndedReason(forAlert: alert) {
            PushCallUUIDResolver.handleMissedCall(
                metadata: payload.dictionaryPayload["metadata"] as? [String: Any],
                handleMissedCallNotification: { callUUID, pushMetaData in
                    self.handleMissedCallNotification(
                        callUUID: callUUID,
                        pushMetaData: pushMetaData,
                        callEndedReason: callEndedReason
                    )
                }
            )
            return
        }
        
        // Handle regular incoming call notification
        PushCallUUIDResolver.handleIncomingCall(
            metadata: payload.dictionaryPayload["metadata"] as? [String: Any],
            processVoIPNotification: { self.processVoIPNotification(callUUID: $0, pushMetaData: $1) },
            reportNewIncomingCall: { self.newIncomingCall(from: $0, uuid: $1) }
        )
    }
    
    /// Handle missed call VoIP push notification by reporting the call as answered elsewhere
    /// - Parameters:
    ///   - callUUID: The UUID of the missed call
    ///   - pushMetaData: The metadata from the push notification
    ///   - callEndedReason: The CallKit reason to use when ending the stale call
    func handleMissedCallNotification(callUUID: UUID, pushMetaData: [String: Any], callEndedReason: CXCallEndedReason) {
        print("AppDelegate:: handleMissedCallNotification for call: \(callUUID)")

        guard let provider = callKitProvider else {
            print("AppDelegate:: CallKit provider not available for missed call handling")
            return
        }

        // Satisfy Apple's PushKit requirement: every VoIP push must have a
        // corresponding reportNewIncomingCall. Report a temporary call and
        // immediately end both (temp + original) inside the completion handler.
        let tempUUID = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: " ")

        provider.reportNewIncomingCall(with: tempUUID, update: update) { _ in
            // End the original incoming call that is ringing in CallKit
            provider.reportCall(with: callUUID, endedAt: Date(), reason: callEndedReason)
            print("AppDelegate:: Reported original call ended for call: \(callUUID), reason: \(callEndedReason.rawValue)")
            // End the temporary call
            provider.reportCall(with: tempUUID, endedAt: Date(), reason: callEndedReason)
            print("AppDelegate:: Reported temp call for PushKit compliance: \(tempUUID), reason: \(callEndedReason.rawValue)")
        }

        // 3. Clean up any stored call references
        if self.callKitUUID == callUUID {
            self.callKitUUID = nil
        }

        if let currentCall = self.currentCall,
           currentCall.callInfo?.callId == callUUID {
            self.currentCall = nil
        }

        if let previousCall = self.previousCall,
           previousCall.callInfo?.callId == callUUID {
            self.previousCall = nil
        }
    }
}
