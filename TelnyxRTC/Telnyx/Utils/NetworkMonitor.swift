import Network
import Foundation
import SystemConfiguration

class NetworkMonitor {
    let cellularRadioMonitor: CellularRadioMonitor
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "NetworkMonitorQueue")
    /// NWPathMonitor can still deliver an update that was in flight when
    /// `cancel()` ran. Path handling holds this lock and checks `isMonitoring`,
    /// so once `stopMonitoring()` returns no stale update reaches the radio
    /// monitor or `onNetworkStateChange`. Recursive in case a callback re-enters.
    private let monitoringLock = NSRecursiveLock()
    private var isMonitoring = false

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
    
    init(cellularRadioMonitor: CellularRadioMonitor = CellularRadioMonitor()) {
        self.cellularRadioMonitor = cellularRadioMonitor
        // Set up the path update handler
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            self.monitoringLock.lock()
            defer { self.monitoringLock.unlock() }
            guard self.isMonitoring else { return }

            self.cellularRadioMonitor.updatePath(isCellular:
                path.status == .satisfied && path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            )

            let newState: NetworkState
            
            if path.status == .satisfied {
                if path.usesInterfaceType(.wifi) {
                    newState = .wifi
                } else if path.usesInterfaceType(.cellular) {
                    newState = .cellular
                } else {
                    // If satisfied but no specific interface, assume VPN
                    newState = .vpn
                }
                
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
                }
            } else {
                // No connection
                self.updateState(.noConnection)
            }
        }
        
    }



    private func updateState(_ newState: NetworkState) {
        // Also reached asynchronously from the VPN internet check.
        monitoringLock.lock()
        defer { monitoringLock.unlock() }
        guard isMonitoring else { return }
        if self.currentState != newState {
            self.currentState = newState
            self.onNetworkStateChange?(self.currentState)
        }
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
        monitoringLock.lock()
        isMonitoring = true
        monitoringLock.unlock()
        cellularRadioMonitor.start()
        monitor.start(queue: queue)
    }

    // Stop monitoring
    func stopMonitoring() {
        monitoringLock.lock()
        isMonitoring = false
        monitoringLock.unlock()
        cellularRadioMonitor.stop()
        monitor.cancel()
    }
}
