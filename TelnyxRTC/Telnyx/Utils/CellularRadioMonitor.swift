import Foundation
import CoreTelephony

/// Observes the data subscription's reported radio technology, not physical cell identity.
/// All observation state and callbacks are serialized by the lock.
final class CellularRadioMonitor: NSObject {
    struct Sample {
        let service: String?
        let technology: String?
    }

    private let lock = NSRecursiveLock()
    private let notificationCenter: NotificationCenter
    private let sampleProvider: (() -> Sample)?
    private var telephony: CTTelephonyNetworkInfo?
    private var observer: NSObjectProtocol?
    private var generation: UInt = 0
    private var started = false
    private var isCellular = false
    private var previous: Sample?
    private var lastWasUnavailable = false
    var onObservation: (([String: Any]) -> Void)?

    init(notificationCenter: NotificationCenter = .default, sampleProvider: (() -> Sample)? = nil) {
        self.notificationCenter = notificationCenter
        self.sampleProvider = sampleProvider
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        if sampleProvider == nil {
            telephony = CTTelephonyNetworkInfo()
            if #available(iOS 13.0, *) { telephony?.delegate = self }
        }
        observer = notificationCenter.addObserver(
            forName: .CTServiceRadioAccessTechnologyDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            self?.observe()
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        started = false
        if let observer = observer { notificationCenter.removeObserver(observer) }
        observer = nil
        if #available(iOS 13.0, *) { telephony?.delegate = nil }
        telephony = nil
        previous = nil
        lastWasUnavailable = false
        isCellular = false
    }

    deinit { stop() }

    func updatePath(isCellular: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.isCellular = isCellular
        if !isCellular {
            generation &+= 1
            previous = nil
            lastWasUnavailable = false
        }
        observe()
    }

    var recoveryGeneration: UInt {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func canRecover(generation: UInt) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return started && isCellular && self.generation == generation
    }

    private func observe() {
        lock.lock()
        defer { lock.unlock() }
        guard started, isCellular else { return }
        let current: Sample
        if let sampleProvider = sampleProvider {
            current = sampleProvider()
        } else if #available(iOS 13.0, *) {
            let service = telephony?.dataServiceIdentifier
            current = Sample(service: service, technology: service.flatMap {
                telephony?.serviceCurrentRadioAccessTechnology?[$0]
            })
        } else {
            current = Sample(service: nil, technology: nil)
        }
        guard let service = current.service, !service.isEmpty,
              let technology = current.technology, !technology.isEmpty else {
            let shouldEmit = !lastWasUnavailable
            lastWasUnavailable = true
            if shouldEmit { emit(kind: "unavailable", current: nil) }
            return
        }
        lastWasUnavailable = false
        let kind: String
        if let previous = previous {
            if previous.service != service {
                kind = "dataServiceChanged"
            } else if previous.technology != technology {
                kind = "radioTechnologyChanged"
            } else {
                return
            }
        } else {
            kind = "baseline"
        }
        emit(kind: kind, current: current)
    }

    private func emit(kind: String, current: Sample?) {
        // Never serialize subscription identifiers, carrier details or addresses.
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let context: [String: Any] = [
            "observedAt": formatter.string(from: Date()),
            "kind": kind,
            "previousRadioTechnology": Self.label(previous?.technology),
            "radioTechnology": Self.label(current?.technology)
        ]
        previous = current
        onObservation?(context)
    }

    private static func label(_ technology: String?) -> String {
        guard let technology = technology else { return "unavailable" }
        if #available(iOS 14.1, *) {
            if technology == CTRadioAccessTechnologyNR { return "NR" }
            if technology == CTRadioAccessTechnologyNRNSA { return "NRNSA" }
        }
        switch technology {
        case CTRadioAccessTechnologyLTE: return "LTE"
        case CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyHSDPA,
             CTRadioAccessTechnologyHSUPA: return "3G"
        case CTRadioAccessTechnologyGPRS, CTRadioAccessTechnologyEdge: return "2G"
        default: return "other"
        }
    }
}

@available(iOS 13.0, *)
extension CellularRadioMonitor: CTTelephonyNetworkInfoDelegate {
    func dataServiceIdentifierDidChange(_ identifier: String) {
        observe()
    }
}

