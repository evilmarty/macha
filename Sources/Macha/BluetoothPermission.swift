import AppKit
import CoreBluetooth
import Foundation

enum BluetoothPermissionStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted

    init(cbAuthorization: CBManagerAuthorization) {
        switch cbAuthorization {
        case .allowedAlways:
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
final class BluetoothPermissionController {
    static let bluetoothSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"
    )!

    var status: BluetoothPermissionStatus {
        BluetoothPermissionStatus(cbAuthorization: CBManager.authorization)
    }

    func openSystemSettings() {
        NSWorkspace.shared.open(Self.bluetoothSettingsURL)
    }
}
