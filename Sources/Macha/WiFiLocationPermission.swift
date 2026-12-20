import AppKit
import CoreLocation
import Foundation

enum WiFiLocationStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted

    init(clStatus: CLAuthorizationStatus) {
        switch clStatus {
        case .authorizedAlways:
            self = .authorized
        case .notDetermined:
            self = .notDetermined
        case .denied:
            self = .denied
        case .restricted:
            self = .restricted
        @unknown default:
            self = .denied
        }
    }
}

@MainActor
final class WiFiLocationPermissionController: NSObject, CLLocationManagerDelegate {
    static let locationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"
    )!

    private let manager: CLLocationManager
    var onStatusChange: ((WiFiLocationStatus) -> Void)?

    var status: WiFiLocationStatus {
        WiFiLocationStatus(clStatus: manager.authorizationStatus)
    }

    override init() {
        self.manager = CLLocationManager()
        super.init()
        self.manager.delegate = self
    }

    func requestAuthorization() {
        manager.requestWhenInUseAuthorization()
    }

    func openSystemSettings() {
        NSWorkspace.shared.open(Self.locationSettingsURL)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let updated = WiFiLocationStatus(clStatus: manager.authorizationStatus)
        Task { @MainActor [weak self] in
            self?.onStatusChange?(updated)
        }
    }
}
