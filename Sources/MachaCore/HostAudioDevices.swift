import CoreAudio
import CoreFoundation
import Foundation

public struct HostAudioDeviceInfo: Equatable, Hashable, Sendable {
    public let deviceID: UInt32
    public let uid: String
    public let name: String
    public let hasInput: Bool
    public let hasOutput: Bool
    public let isDefaultInput: Bool
    public let isDefaultOutput: Bool

    public init(
        deviceID: UInt32 = 0,
        uid: String,
        name: String,
        hasInput: Bool,
        hasOutput: Bool,
        isDefaultInput: Bool = false,
        isDefaultOutput: Bool = false
    ) {
        self.deviceID = deviceID
        self.uid = uid
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed.isEmpty ? uid : trimmed
        self.hasInput = hasInput
        self.hasOutput = hasOutput
        self.isDefaultInput = isDefaultInput
        self.isDefaultOutput = isDefaultOutput
    }

    public var inputProfileName: String? {
        guard hasInput else { return nil }
        return "macha_input.\(Self.sanitizeProfileToken(uid))"
    }

    public var outputProfileName: String? {
        guard hasOutput else { return nil }
        return "macha_output.\(Self.sanitizeProfileToken(uid))"
    }

    public static func sanitizeProfileToken(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(min(raw.utf8.count, 128))
        var previousUnderscore = false
        for byte in raw.utf8 {
            let allowed =
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
                || byte == 46 || byte == 95
            if allowed {
                result.append(Character(UnicodeScalar(byte)))
                previousUnderscore = (byte == 95)
            } else if !previousUnderscore {
                result.append("_")
                previousUnderscore = true
            }
            if result.utf8.count >= 128 { break }
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "_.-"))
        return trimmed.isEmpty ? "device" : trimmed
    }

    public static func isValidProfileName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

public struct HostAudioDeviceSnapshot: Equatable, Sendable {
    public struct Endpoint: Equatable, Sendable {
        public let profileName: String
        public let device: HostAudioDeviceInfo
    }

    public let devices: [HostAudioDeviceInfo]
    public let inputEndpoints: [Endpoint]
    public let outputEndpoints: [Endpoint]
    public let inputs: [String: String]
    public let outputs: [String: String]

    public static let empty = HostAudioDeviceSnapshot(devices: [])

    public init(devices: [HostAudioDeviceInfo]) {
        let sorted = devices.sorted { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            if lhs.uid != rhs.uid { return lhs.uid < rhs.uid }
            return lhs.deviceID < rhs.deviceID
        }
        self.devices = sorted

        var inputs: [String: String] = [:]
        var outputs: [String: String] = [:]
        var inputEndpoints: [Endpoint] = []
        var outputEndpoints: [Endpoint] = []
        for device in sorted {
            if let base = device.inputProfileName {
                let key = Self.uniqueKey(base, deviceID: device.deviceID, existing: inputs)
                inputs[key] = device.name
                inputEndpoints.append(Endpoint(profileName: key, device: device))
            }
            if let base = device.outputProfileName {
                let key = Self.uniqueKey(base, deviceID: device.deviceID, existing: outputs)
                outputs[key] = device.name
                outputEndpoints.append(Endpoint(profileName: key, device: device))
            }
        }
        self.inputEndpoints = inputEndpoints
        self.outputEndpoints = outputEndpoints
        self.inputs = inputs
        self.outputs = outputs
    }

    private static func uniqueKey(_ base: String, deviceID: UInt32, existing: [String: String]) -> String {
        if existing[base] == nil { return base }
        let suffixed = "\(base)_\(deviceID)"
        if existing[suffixed] == nil { return suffixed }
        var index = 2
        while existing["\(suffixed)_\(index)"] != nil {
            index += 1
        }
        return "\(suffixed)_\(index)"
    }
}

public enum HostAudioDevices {
    public static func discover() -> HostAudioDeviceSnapshot {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &devicesAddress, 0, nil, &dataSize) == noErr,
            dataSize > 0
        else {
            return .empty
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &devicesAddress, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return .empty
        }

        let defaultInput = defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let defaultOutput = defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)

        var discovered: [HostAudioDeviceInfo] = []
        discovered.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs where deviceID != kAudioObjectUnknown {
            let hasInput = hasStreams(deviceID: deviceID, scope: kAudioDevicePropertyScopeInput)
            let hasOutput = hasStreams(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput)
            guard hasInput || hasOutput else { continue }
            guard let uid = stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID),
                !uid.isEmpty
            else { continue }
            let name = stringProperty(deviceID: deviceID, selector: kAudioObjectPropertyName) ?? uid
            discovered.append(
                HostAudioDeviceInfo(
                    deviceID: deviceID,
                    uid: uid,
                    name: name,
                    hasInput: hasInput,
                    hasOutput: hasOutput,
                    isDefaultInput: hasInput && deviceID == defaultInput,
                    isDefaultOutput: hasOutput && deviceID == defaultOutput
                ))
        }

        return HostAudioDeviceSnapshot(devices: discovered)
    }

    private static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &deviceID) == noErr else {
            return kAudioObjectUnknown
        }
        return deviceID
    }

    private static func hasStreams(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else {
            return false
        }
        return size >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &unmanaged) == noErr,
            let value = unmanaged?.takeRetainedValue()
        else {
            return nil
        }
        return value as String
    }
}
