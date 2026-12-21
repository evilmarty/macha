import AppKit
import AVFoundation
import Foundation

enum MicrophonePermissionStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted

    init(avAuthorization: AVAuthorizationStatus) {
        switch avAuthorization {
        case .authorized:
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
final class MicrophonePermissionController {
    static let microphoneSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
    )!

    var status: MicrophonePermissionStatus {
        MicrophonePermissionStatus(avAuthorization: AVCaptureDevice.authorizationStatus(for: .audio))
    }

    func openSystemSettings() {
        NSWorkspace.shared.open(Self.microphoneSettingsURL)
    }
}
