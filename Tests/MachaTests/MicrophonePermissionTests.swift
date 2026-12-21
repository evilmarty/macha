import AVFoundation
import Foundation
import XCTest

@testable import Macha
@testable import MachaCore

final class MicrophonePermissionTests: XCTestCase {
    func testAVAuthorizationStatusMapping() {
        XCTAssertEqual(MicrophonePermissionStatus(avAuthorization: .notDetermined), .notDetermined)
        XCTAssertEqual(MicrophonePermissionStatus(avAuthorization: .authorized), .authorized)
        XCTAssertEqual(MicrophonePermissionStatus(avAuthorization: .denied), .denied)
        XCTAssertEqual(MicrophonePermissionStatus(avAuthorization: .restricted), .restricted)
    }

    @MainActor
    func testPreferencesBannerVisibilityForMicrophonePermission() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macha-mic-prefs-\(UUID().uuidString)", isDirectory: true)
        var settingsOpened = false
        let controller = PreferencesWindowController(
            dataDirectory: dir,
            initialOrigins: .default,
            initialMicrophonePermissionStatus: .authorized,
            onOriginsChange: { _ in },
            openMicrophoneSettings: { settingsOpened = true },
            onRestart: { _, _ in }
        )

        XCTAssertFalse(controller.isMicrophonePermissionBannerVisible)

        controller.updateMicrophonePermissionStatus(.denied)
        XCTAssertTrue(controller.isMicrophonePermissionBannerVisible)
        XCTAssertEqual(controller.microphonePermissionBannerTitle, "Microphone permission denied")

        controller.updateMicrophonePermissionStatus(.restricted)
        XCTAssertTrue(controller.isMicrophonePermissionBannerVisible)
        XCTAssertEqual(controller.microphonePermissionBannerTitle, "Microphone permission restricted")

        controller.triggerMicrophoneSettingsAction()
        XCTAssertTrue(settingsOpened)
    }
}
