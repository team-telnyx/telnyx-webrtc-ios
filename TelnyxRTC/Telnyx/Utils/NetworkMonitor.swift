import Network
import Foundation
import SystemConfiguration
import CoreTelephony

/// Observes the device network path and, while the path is cellular, the
/// underlying cellular radio access technology reported by CoreTelephony.
///
/// `NWPathMonitor` only reports interface-type changes, so a cellular-to-cellular
/// handover (for example `LTE -> 5G`, or `5G SA -> 5G NSA`) looks like an
/// unchanged `.cellular` path. This monitor compares the cellular data service
/// identifier and radio access technology and re-notifies subscribers with
/// `.cellular` when either changes. Subscribers such as `TxClient` treat that
/// notification as a request to disconnect and reconnect immediately, instead
/// of waiting for the signaling health monitor's self-recovery delay.
class NetworkMonitor: NSObject {

    /// Snapshot of the cellular radio state used to spot a handover that does
    /// not change the `NWPath` interface type.
    private struct CellularRadioSample: Equatable {
        let dataServiceIdentifier: String?
        let radioAccessTechnology: String?
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "NetworkMonitorQueue")

    /// Guards the cellular radio observation state. CoreTelephony notifications
    /// and `NWPathMonitor` callbacks arrive on different queues.
    private let radioLock = NSRecursiveLock()
    private var telephonyNetworkInfo: CTTelephonyNetworkInfo?
    private var radioObserver: NSObjectProtocol?
    private var isOnCellularPath = false
    private var lastCellularRadioSample: CellularRadioSample?

    // Enum to represent network state
    enum NetworkState {
        case wifi
        case cellular
        case vpn
        case noConnection
    }

    private(set) var currentState: NetworkState = .noConnection

    // Closure to notify when network state changes
    var onNetworkStateChange: ((NetworkState) -> Void)?

    override init() {
        super.init()
        // Set up the path update handler
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }

            let newState: NetworkState
            let isCellularPath: Bool

            if path.status == .satisfied {
                if path.usesInterfaceType(.wifi) {
                    newState = .wifi
                    isCellularPath = false
                } else if path.usesInterfaceType(.cellular) {
                    newState = .cellular
                    isCellularPath = true
                } else {
                    // If satisfied but no specific interface, assume VPN
                    newState = .vpn
                    isCellularPath = false
                }

                self.updateCellularPath(isCellularPath: isCellularPath)

                // Check for actual internet connectivity when VPN is active
                if newState == .vpn {
                    self.checkInternetAccess { hasInternet in
                        if !hasInternet {
                            // No internet despite VPN being active
                            self.updateState(.noConnection)
                        } else {
                            // Internet is available
                            self.updateState(newState)
                        }
                    }
                } else {
                    // For Wi-Fi or cellular, assume internet is available
                    self.updateState(newState)

                    if isCellularPath {
                        // NWPath can also fire for interface-index changes while
                        // the interface type stays cellular.
                        self.compareCellularRadioSample()
                    }
                }
            } else {
                // No connection
                self.updateCellularPath(isCellularPath: false)
                self.updateState(.noConnection)
            }
        }

    }

    private func updateState(_ newState: NetworkState, forceNotification: Bool = false) {
        guard forceNotification || self.currentState != newState else { return }
        self.currentState = newState
        self.onNetworkStateChange?(self.currentState)
    }

    /// Records whether the active path is cellular and seeds the radio baseline
    /// when entering a cellular path. Leaving cellular clears the baseline so a
    /// later cellular session never compares against a stale sample.
    private func updateCellularPath(isCellularPath: Bool) {
        radioLock.lock()
        defer { radioLock.unlock() }

        guard isCellularPath else {
            self.isOnCellularPath = false
            self.lastCellularRadioSample = nil
            return
        }

        if !self.isOnCellularPath {
            self.isOnCellularPath = true
            self.lastCellularRadioSample = currentCellularRadioSample()
        }
    }

    /// Compares the current cellular radio sample with the previous one and
    /// re-notifies subscribers with `.cellular` when the underlying radio path
    /// changed. `NWPathMonitor` does not emit a callback for those handovers.
    private func compareCellularRadioSample() {
        radioLock.lock()
        guard isOnCellularPath else {
            radioLock.unlock()
            return
        }

        let sample = currentCellularRadioSample()
        guard let technology = sample.radioAccessTechnology, !technology.isEmpty else {
            // CoreTelephony has not reported a technology yet. Keep the previous
            // baseline so the first real reading is not treated as a handover.
            radioLock.unlock()
            return
        }

        let previous = lastCellularRadioSample
        lastCellularRadioSample = sample
        radioLock.unlock()

        guard currentState == .cellular else { return }
        guard let previousTechnology = previous?.radioAccessTechnology,
              !previousTechnology.isEmpty else {
            // First valid reading for this cellular session: this is the baseline.
            return
        }
        guard previous != sample else { return }

        let previousLabel = Self.radioTechnologyLabel(previousTechnology)
        let currentLabel = Self.radioTechnologyLabel(technology)
        Logger.log.i(
            message: "[NETWORK] Cellular radio path changed (\(previousLabel) -> \(currentLabel)). "
                + "Requesting an immediate reconnect instead of waiting for self-recovery."
        )

        // Re-emit `.cellular` even though the enum value is unchanged so
        // `TxClient` performs its intentional disconnect/reconnect sequence.
        updateState(.cellular, forceNotification: true)
    }

    /// Reads the data subscription and radio access technology currently
    /// reported by CoreTelephony. Must be called while `radioLock` is held.
    private func currentCellularRadioSample() -> CellularRadioSample {
        let info: CTTelephonyNetworkInfo
        if let telephonyNetworkInfo = telephonyNetworkInfo {
            info = telephonyNetworkInfo
        } else {
            let created = CTTelephonyNetworkInfo()
            telephonyNetworkInfo = created
            info = created
        }

        var service: String?
        var technology: String?
        if #available(iOS 13.0, *) {
            service = info.dataServiceIdentifier
            if let service = service {
                technology = info.serviceCurrentRadioAccessTechnology?[service]
            }
            if technology == nil {
                // Some devices do not expose a data service identifier. Fall back
                // to any reported cellular technology to keep SA -> NSA detection.
                technology = info.serviceCurrentRadioAccessTechnology?.values.first(where: { !$0.isEmpty })
            }
        }
        return CellularRadioSample(dataServiceIdentifier: service, radioAccessTechnology: technology)
    }

    private static func radioTechnologyLabel(_ technology: String) -> String {
        if #available(iOS 14.1, *) {
            if technology == CTRadioAccessTechnologyNR { return "NR (5G SA)" }
            if technology == CTRadioAccessTechnologyNRNSA { return "NRNSA (5G NSA)" }
        }
        switch technology {
        case CTRadioAccessTechnologyLTE:
            return "LTE"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA, CTRadioAccessTechnologyHSUPA:
            return "3G"
        case CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyEdge:
            return "2G"
        default:
            return technology
        }
    }

    private func startCellularRadioObservation() {
        radioLock.lock()
        defer { radioLock.unlock() }

        if telephonyNetworkInfo == nil {
            telephonyNetworkInfo = CTTelephonyNetworkInfo()
        }
        if #available(iOS 13.0, *) {
            telephonyNetworkInfo?.delegate = self
        }

        guard radioObserver == nil else { return }
        if #available(iOS 12.0, *) {
            radioObserver = NotificationCenter.default.addObserver(
                forName: .CTServiceRadioAccessTechnologyDidChange,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.compareCellularRadioSample()
            }
        }
    }

    private func stopCellularRadioObservation() {
        radioLock.lock()
        let observer = radioObserver
        radioObserver = nil
        if #available(iOS 13.0, *) {
            telephonyNetworkInfo?.delegate = nil
        }
        isOnCellularPath = false
        lastCellularRadioSample = nil
        radioLock.unlock()

        if let observer = observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    deinit {
        stopCellularRadioObservation()
    }

    private func checkInternetAccess(completion: @escaping (Bool) -> Void) {
        let url = URL(string: "https://www.google.com")! // Use a reliable server
        let request = URLRequest(url: url, timeoutInterval: 1) // Set a timeout

        let task = URLSession.shared.dataTask(with: request) { _, response, error in
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                // Internet is reachable
                completion(true)
            } else {
                // No internet
                completion(false)
            }
        }
        task.resume()
    }

    // Start monitoring
    func startMonitoring() {
        startCellularRadioObservation()
        monitor.start(queue: queue)
    }

    // Stop monitoring
    func stopMonitoring() {
        stopCellularRadioObservation()
        monitor.cancel()
    }
}

@available(iOS 13.0, *)
extension NetworkMonitor: CTTelephonyNetworkInfoDelegate {
    /// Called when the data subscription changes (for example when the user
    /// switches the cellular data line). That switch can keep the path cellular.
    func dataServiceIdentifierDidChange(_ identifier: String) {
        compareCellularRadioSample()
    }
}
