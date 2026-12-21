import Foundation
import XCTest

@testable import MachaCore

final class SupervisorHardwareEndpointTests: XCTestCase {
    func testHardwareInfoAndAudio() async throws {
        let endpoint = SupervisorHardwareEndpoint(
            enumerateDevices: {
                [
                    .init(
                        name: "cu.usbserial-1410",
                        sysfs: "/dev/cu.usbserial-1410",
                        devPath: "/dev/cu.usbserial-1410",
                        subsystem: "tty",
                        byID: nil,
                        attributes: [:],
                        children: []
                    )
                ]
            },
            enumerateAudio: {
                HostAudioDeviceSnapshot(devices: [
                    HostAudioDeviceInfo(
                        deviceID: 10,
                        uid: "BuiltInMicrophoneDevice",
                        name: "MacBook Pro Microphone",
                        hasInput: true,
                        hasOutput: false,
                        isDefaultInput: true
                    ),
                    HostAudioDeviceInfo(
                        deviceID: 11,
                        uid: "BuiltInSpeakerDevice",
                        name: "MacBook Pro Speakers",
                        hasInput: false,
                        hasOutput: true,
                        isDefaultOutput: true
                    ),
                    HostAudioDeviceInfo(
                        deviceID: 12,
                        uid: "USB:Audio/Interface 1",
                        name: "USB Audio Interface",
                        hasInput: true,
                        hasOutput: true
                    ),
                ])
            }
        )

        // GET /hardware/info
        let infoRes = endpoint.response(to: .init(method: "GET", target: "/hardware/info", range: nil, body: Data()))
        XCTAssertEqual(infoRes.status, 200)
        let info = try decodeData(infoRes)
        let devices = try XCTUnwrap(info["devices"] as? [[String: Any]])
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0]["name"] as? String, "cu.usbserial-1410")
        XCTAssertEqual(devices[0]["dev_path"] as? String, "/dev/cu.usbserial-1410")
        XCTAssertEqual(devices[0]["subsystem"] as? String, "tty")
        XCTAssertTrue(devices[0]["by_id"] is NSNull)
        let drives = try XCTUnwrap(info["drives"] as? [[String: Any]])
        XCTAssertTrue(drives.isEmpty)

        // GET /hardware/audio
        let audioRes = endpoint.response(to: .init(method: "GET", target: "/hardware/audio", range: nil, body: Data()))
        XCTAssertEqual(audioRes.status, 200)
        let audioData = try decodeData(audioRes)
        let audio = try XCTUnwrap(audioData["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: String])
        let output = try XCTUnwrap(audio["output"] as? [String: String])
        XCTAssertEqual(
            input,
            [
                "macha_input.BuiltInMicrophoneDevice": "MacBook Pro Microphone",
                "macha_input.USB_Audio_Interface_1": "USB Audio Interface",
            ])
        XCTAssertEqual(
            output,
            [
                "macha_output.BuiltInSpeakerDevice": "MacBook Pro Speakers",
                "macha_output.USB_Audio_Interface_1": "USB Audio Interface",
            ])

        // Method checks and 404
        XCTAssertEqual(
            endpoint.response(to: .init(method: "POST", target: "/hardware/info", range: nil, body: Data())).status, 405
        )
        XCTAssertEqual(
            endpoint.response(to: .init(method: "POST", target: "/hardware/audio", range: nil, body: Data())).status,
            405)
        XCTAssertEqual(
            endpoint.response(to: .init(method: "GET", target: "/hardware/unknown", range: nil, body: Data())).status,
            404)
    }

    func testSystemSerialDeviceEnumerationFiltersAndSortsCalloutDevices() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macha-hw-dev-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for name in ["cu.usbserial-2", "cu.Bluetooth-Incoming-Port", "tty.usbserial-2", "null", "disk0"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
        }

        let devices = SupervisorHardwareEndpoint.systemSerialDevices(in: dir)
        XCTAssertEqual(devices.map(\.name), ["cu.Bluetooth-Incoming-Port", "cu.usbserial-2"])
        XCTAssertTrue(devices.allSatisfy { $0.subsystem == "tty" })
    }

    func testRouterDispatchesHardwareRoutes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macha-hw-router-\(UUID().uuidString)")
        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: dir) }

        let hardware = SupervisorHardwareEndpoint(enumerateDevices: { [] })
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: try SupervisorLog(directory: logsDir)),
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDir)),
            downloads: SupervisorBackupDownloadEndpoint(storage: try SupervisorBackupStorage(directory: backupsDir)),
            hardware: hardware
        )

        let info = try decodeData(
            await router.response(to: .init(method: "GET", target: "/hardware/info", range: nil, body: Data())))
        XCTAssertTrue((info["devices"] as? [[String: Any]])?.isEmpty == true)

        let audio = try decodeData(
            await router.response(to: .init(method: "GET", target: "/hardware/audio", range: nil, body: Data())))
        XCTAssertNotNil(audio["audio"])
    }

    func testHostSerialDeviceInfoUSBMetadataAndHardwareDeviceMapping() throws {
        let skyConnect = HostSerialDeviceInfo(
            devicePath: "/dev/cu.usbserial-1410",
            vendorID: 0x10C4,
            productID: 0xEA60,
            vendorName: "Nabu Casa",
            productName: "SkyConnect v1.0",
            serialNumber: "48a1b2c3d4e5",
            interfaceNumber: 0
        )
        XCTAssertTrue(skyConnect.isUSB)
        XCTAssertEqual(skyConnect.vendorIDHex, "10c4")
        XCTAssertEqual(skyConnect.productIDHex, "ea60")
        XCTAssertEqual(skyConnect.byID, "/dev/serial/by-id/usb-Nabu_Casa_SkyConnect_v1.0_48a1b2c3d4e5-if00")
        XCTAssertEqual(skyConnect.displayName, "Nabu Casa SkyConnect v1.0")

        let device = SupervisorHardwareEndpoint.Device.from(skyConnect)
        XCTAssertEqual(device.name, "cu.usbserial-1410")
        XCTAssertEqual(device.devPath, "/dev/cu.usbserial-1410")
        XCTAssertEqual(device.subsystem, "tty")
        XCTAssertEqual(device.byID, "/dev/serial/by-id/usb-Nabu_Casa_SkyConnect_v1.0_48a1b2c3d4e5-if00")
        XCTAssertEqual(device.attributes["DEVNAME"], "/dev/cu.usbserial-1410")
        XCTAssertEqual(device.attributes["SUBSYSTEM"], "tty")
        XCTAssertEqual(device.attributes["ID_BUS"], "usb")
        XCTAssertEqual(device.attributes["ID_VENDOR_ID"], "10c4")
        XCTAssertEqual(device.attributes["ID_MODEL_ID"], "ea60")
        XCTAssertEqual(device.attributes["ID_VENDOR"], "Nabu Casa")
        XCTAssertEqual(device.attributes["ID_MODEL"], "SkyConnect v1.0")
        XCTAssertEqual(device.attributes["ID_SERIAL_SHORT"], "48a1b2c3d4e5")
        XCTAssertEqual(device.attributes["ID_USB_INTERFACE_NUM"], "00")
        XCTAssertEqual(device.attributes["DEVLINKS"], skyConnect.byID)

        let vidPidOnly = HostSerialDeviceInfo(
            devicePath: "/dev/cu.usbmodem101",
            vendorID: 0x0658,
            productID: 0x0200,
            interfaceNumber: 2
        )
        XCTAssertEqual(vidPidOnly.byID, "/dev/serial/by-id/usb-0658_0200-if02")
        XCTAssertEqual(vidPidOnly.displayName, "USB Serial (0658:0200)")

        let bluetooth = HostSerialDeviceInfo(devicePath: "/dev/cu.Bluetooth-Incoming-Port")
        XCTAssertFalse(bluetooth.isUSB)
        XCTAssertNil(bluetooth.byID)
        XCTAssertNil(bluetooth.displayName)
        XCTAssertEqual(
            bluetooth.udevAttributes,
            [
                "DEVNAME": "/dev/cu.Bluetooth-Incoming-Port",
                "SUBSYSTEM": "tty",
            ])
    }

    func testHostAudioDeviceSnapshotDisambiguatesCollidingSanitizedUIDs() {
        let snapshot = HostAudioDeviceSnapshot(devices: [
            HostAudioDeviceInfo(deviceID: 21, uid: "usb:mic/1", name: "Mic A", hasInput: true, hasOutput: false),
            HostAudioDeviceInfo(deviceID: 22, uid: "usb/mic:1", name: "Mic B", hasInput: true, hasOutput: false),
        ])
        XCTAssertEqual(
            snapshot.inputs,
            [
                "macha_input.usb_mic_1": "Mic A",
                "macha_input.usb_mic_1_22": "Mic B",
            ])
        XCTAssertTrue(snapshot.outputs.isEmpty)
        XCTAssertTrue(HostAudioDeviceInfo.isValidProfileName("macha_input.usb_mic_1"))
        XCTAssertFalse(HostAudioDeviceInfo.isValidProfileName(""))
        XCTAssertFalse(HostAudioDeviceInfo.isValidProfileName("has space"))
        XCTAssertFalse(HostAudioDeviceInfo.isValidProfileName("line\nbreak"))
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["result"] as? String, "ok")
        return try XCTUnwrap(obj["data"] as? [String: Any])
    }
}
