//
//  CellularHandoverDetector.swift
//  TelnyxRTC
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import Foundation

#if canImport(CoreTelephony)
import CoreTelephony
#endif

/// Detects cellular-to-cellular handovers (e.g. `4G → 5G`) that
/// `NWPathMonitor` cannot observe because the network interface type
/// remains `.cellular` throughout the transition.
///
/// The detector is **armed** by `SSLValidationHelper.shouldAllowSelfSigned(for:)`
/// when the signaling server resolves to a localhost or RFC-1918 address
/// (i.e. a local-development or on-device-proxy connection).  Once armed it
/// uses `CTTelephonyNetworkInfo` to watch for radio-access-technology
/// changes and posts `telnyxCellularHandoverDetected` when a change is
/// observed while the device is still on a cellular interface.
///
/// `CTTelephonyNetworkInfoDelegate` (automatic callback) is available from
/// iOS 16+, but the manual `checkForCellularHandover()` — driven by
/// `NetworkMonitor` — works on all iOS versions that ship
/// `CTTelephonyNetworkInfo` (iOS 12+).
///
/// On platforms where `CoreTelephony` is unavailable (Linux, simulator without
/// telephony hardware) the arming and reset APIs still function so that the
/// SDK compiles and tests can verify the wiring.
final class CellularHandoverDetector: NSObject {

    // MARK: - Public API

    /// Shared singleton used by `SSLValidationHelper` and `TxClient`.
    static let shared = CellularHandoverDetector()

    /// `true` after `arm()` has been called and before `reset()` clears state.
    /// Exposed primarily for unit tests that verify the detector is armed
    /// as a side effect of `shouldAllowSelfSigned`.
    private(set) var isArmed: Bool = false

    /// Arms the detector so that subsequent cellular-to-cellular handovers
    /// are observable.
    ///
    /// Called from `SSLValidationHelper.shouldAllowSelfSigned(for:)` whenever
    /// the signaling server host is a loopback or private address, at which
    /// point ICE-restart recovery is the preferred remediation for media
    /// disruption caused by a handover.
    func arm() {
        isArmed = true
        #if canImport(CoreTelephony)
        startRadioAccessTechnologyMonitoring()
        #else
        Logger.log.i(message: "[CELLULAR-HANDOVER] Detector armed (CoreTelephony unavailable on this platform)")
        #endif
    }

    /// Returns the detector to its pre-arm state.
    /// Cleans up any CoreTelephony delegate references so that a subsequent
    /// `arm()` can re-establish monitoring cleanly.
    func reset() {
        isArmed = false
        #if canImport(CoreTelephony)
        lastRadioAccessTechnology = nil
        if #available(iOS 16.0, *) {
            telephonyNetworkInfo?.delegate = nil
        }
        telephonyNetworkInfo = nil
        #endif
        Logger.log.i(message: "[CELLULAR-HANDOVER] Detector reset")
    }

    // MARK: - CoreTelephony Monitoring

    #if canImport(CoreTelephony)
    private var telephonyNetworkInfo: CTTelephonyNetworkInfo?
    private var lastRadioAccessTechnology: [String: String]?
    #endif

    private func startRadioAccessTechnologyMonitoring() {
        #if canImport(CoreTelephony)
        guard telephonyNetworkInfo == nil else { return }

        telephonyNetworkInfo = CTTelephonyNetworkInfo()
        lastRadioAccessTechnology = telephonyNetworkInfo?.serviceCurrentRadioAccessTechnology

        // The delegate API (iOS 16+) provides automatic callback when the radio
        // access technology changes.  On earlier versions we rely solely on the
        // manual check performed by `NetworkMonitor`.
        if #available(iOS 16.0, *), let info = telephonyNetworkInfo {
            info.delegate = self
        }

        Logger.log.i(message: "[CELLULAR-HANDOVER] Started radio-access-technology monitoring")
        #endif
    }

    /// Compares the currently reported radio-access technology with the last
    /// known value.  If they differ (and both are non-empty), a cellular-to-
    /// cellular handover has occurred.
    ///
    /// This method is invoked from two paths:
    /// 1. The `CTTelephonyNetworkInfoDelegate` callback (automatic monitoring)
    ///    — iOS 16+ only.
    /// 2. `NetworkMonitor` when it observes a `.cellular` reachability change
    ///    (complementary check for environments where the delegate does not fire
    ///    or on iOS < 16).
    func checkForCellularHandover() {
        guard isArmed else { return }

        #if canImport(CoreTelephony)
        guard let info = telephonyNetworkInfo else { return }

        let currentRadioTech = info.serviceCurrentRadioAccessTechnology
        let lastRadioTech = lastRadioAccessTechnology

        // A handover requires both a prior and current technology; if either
        // is missing or empty we simply record the baseline.
        guard let last = lastRadioTech, !last.isEmpty,
              let current = currentRadioTech, !current.isEmpty else {
            lastRadioAccessTechnology = currentRadioTech
            return
        }

        if last != current {
            lastRadioAccessTechnology = currentRadioTech
            postCellularHandoverDetected()
        }
        #else
        // On non-iOS platforms there is no runtime radio-tech info to compare,
        // but the method is still callable for test-path completeness.
        Logger.log.i(message: "[CELLULAR-HANDOVER] checkForCellularHandover() called (CoreTelephony unavailable)")
        #endif
    }

    // MARK: - Notification

    private func postCellularHandoverDetected() {
        NotificationCenter.default.post(
            name: NSNotification.Name(InternalConfig.NotificationNames.telnyxCellularHandoverDetected),
            object: nil
        )
        Logger.log.i(message: "[CELLULAR-HANDOVER] Cellular-to-cellular handover detected; posted notification")
    }
}

// MARK: - CTTelephonyNetworkInfoDelegate

#if canImport(CoreTelephony)
@available(iOS 16.0, *)
extension CellularHandoverDetector: CTTelephonyNetworkInfoDelegate {

    /// Called by CoreTelephony whenever the radio-access technology changes
    /// for any service subscription.  We treat any such change as a potential
    /// cellular-to-cellular handover and delegate the comparison to
    /// `checkForCellularHandover()`.
    ///
    /// - Parameter serviceDescriptor: Identifier of the service whose radio
    ///   technology changed.
    func radioAccessTechnologyDidChange(_ serviceDescriptor: String) {
        Logger.log.i(message: "[CELLULAR-HANDOVER] Radio access technology changed for service: \(serviceDescriptor)")
        checkForCellularHandover()
    }
}
#endif
