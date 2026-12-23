import CoreLocation
import Observation
import UIKit

@MainActor @Observable
final class CodexKeepAlive: NSObject, CLLocationManagerDelegate {
    private(set) var enabled = UserDefaults.standard.bool(forKey: "codexKeepAlive") {
        didSet { UserDefaults.standard.set(enabled, forKey: "codexKeepAlive") }
    }
    private(set) var active = false
    var unavailable = false
    private var working = false
    @ObservationIgnored private lazy var manager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyReduced
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        manager.delegate = self
        return manager
    }()

    override init() {
        super.init()
        if enabled && manager.authorizationStatus == .notDetermined { enabled = false }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        if value && manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        refresh()
    }

    func setRunning(_ running: Bool) {
        working = running
        refresh()
    }

    func refresh() {
        guard enabled else { return stop() }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            guard working else { return stop() }
            guard !active, UIApplication.shared.applicationState == .active else { return }
            manager.allowsBackgroundLocationUpdates = true
            manager.startUpdatingLocation()
            active = true
        case .notDetermined:
            stop()
        default:
            disable()
        }
    }

    private func disable() {
        stop()
        unavailable = enabled
        enabled = false
    }

    private func stop() {
        guard active else { return }
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        active = false
    }

    nonisolated func locationManagerDidChangeAuthorization(_: CLLocationManager) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func locationManager(_: CLLocationManager, didUpdateLocations _: [CLLocation]) {}

    nonisolated func locationManager(_: CLLocationManager, didFailWithError error: Error) {
        guard (error as? CLError)?.code != .locationUnknown else { return }
        Task { @MainActor in
            if self.active { self.disable() }
        }
    }
}
