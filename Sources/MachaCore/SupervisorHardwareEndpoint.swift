import Foundation

struct SupervisorHardwareEndpoint: Sendable {
    struct Device: Equatable, Sendable {
        let name: String
        let sysfs: String
        let devPath: String
        let subsystem: String
        let byID: String?
        let attributes: [String: String]
        let children: [String]

        var json: [String: Any] {
            [
                "name": name,
                "sysfs": sysfs,
                "dev_path": devPath,
                "subsystem": subsystem,
                "by_id": byID ?? NSNull(),
                "attributes": attributes,
                "children": children,
            ]
        }

        static func from(_ info: HostSerialDeviceInfo) -> Device {
            Device(
                name: info.name,
                sysfs: info.devicePath,
                devPath: info.devicePath,
                subsystem: "tty",
                byID: info.byID,
                attributes: info.udevAttributes,
                children: []
            )
        }
    }

    typealias EnumerateDevices = @Sendable () -> [Device]
    typealias EnumerateAudio = @Sendable () -> HostAudioDeviceSnapshot

    private let enumerateDevices: EnumerateDevices
    private let enumerateAudio: EnumerateAudio

    init(
        enumerateDevices: @escaping EnumerateDevices = { SupervisorHardwareEndpoint.systemSerialDevices() },
        enumerateAudio: @escaping EnumerateAudio = { HostAudioDevices.discover() }
    ) {
        self.enumerateDevices = enumerateDevices
        self.enumerateAudio = enumerateAudio
    }

    func response(to request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil, url.query == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid hardware request")
        }

        switch url.path {
        case "/hardware/info":
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid hardware request") }
            let devices = enumerateDevices()
            return json([
                "result": "ok",
                "data": [
                    "devices": devices.map(\.json),
                    "drives": [[String: Any]](),
                ],
            ])
        case "/hardware/audio":
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid hardware request") }
            let audio = enumerateAudio()
            return json([
                "result": "ok",
                "data": [
                    "audio": [
                        "input": audio.inputs,
                        "output": audio.outputs,
                    ]
                ],
            ])
        default:
            return .error(404, "Not Found")
        }
    }

    static func systemSerialDevices(in devDirectory: URL = URL(fileURLWithPath: "/dev", isDirectory: true)) -> [Device]
    {
        HostUSBSerialDevices.discover(in: devDirectory).map(Device.from)
    }

    private func validEmptyBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object.isEmpty
    }

    private func json(_ object: [String: Any]) -> SupervisorHTTPResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .error(500, "Failed to encode response")
        }
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: data)
    }
}
