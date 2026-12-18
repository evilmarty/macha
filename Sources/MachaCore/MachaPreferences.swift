import CoreFoundation
import Foundation

public struct MachaPreferences: Sendable {
    public let startCoreAutomatically: Bool
    public let logMaxBytes: UInt64
    public let logGenerations: Int
    public let appRepositories: [String]
    public let coreImage: String

    public static let domain = "app.macha.supervisor"
    static let defaultCoreImage = "ghcr.io/home-assistant/home-assistant@\(ArchiveHelper.supportedImageDigest)"

    public init(defaults: UserDefaults = .standard) throws {
        func invalid(_ key: String) -> RuntimeError {
            .startup("Invalid macha preference \(key).")
        }
        func integer(_ key: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
            guard let value = defaults.object(forKey: key) else { return fallback }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  CFNumberIsFloatType(number as CFNumber) == false,
                  let result = Int(exactly: number.int64Value), range.contains(result) else {
                throw invalid(key)
            }
            return result
        }
        if let value = defaults.object(forKey: "StartCoreAutomatically") {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw invalid("StartCoreAutomatically")
            }
            startCoreAutomatically = number.boolValue
        } else {
            startCoreAutomatically = true
        }
        logMaxBytes = UInt64(try integer("LogMaxBytes", default: 1_048_576, range: 1...67_108_864))
        logGenerations = try integer("LogGenerations", default: 3, range: 1...100)
        guard logMaxBytes * UInt64(logGenerations) <= 67_108_864 else {
            throw RuntimeError.startup("LogMaxBytes multiplied by LogGenerations must not exceed 67108864 bytes.")
        }
        if let value = defaults.object(forKey: "AppRepositories") {
            guard let repositories = value as? [String], Set(repositories).count == repositories.count else {
                throw invalid("AppRepositories")
            }
            appRepositories = repositories
        } else {
            appRepositories = []
        }
        if let value = defaults.object(forKey: "CoreImage") {
            guard let image = value as? String, !image.isEmpty else { throw invalid("CoreImage") }
            coreImage = image
        } else {
            coreImage = Self.defaultCoreImage
        }
        let initialValues: [String: Any] = [
            "StartCoreAutomatically": startCoreAutomatically,
            "LogMaxBytes": logMaxBytes,
            "LogGenerations": logGenerations,
            "AppRepositories": appRepositories,
            "CoreImage": coreImage
        ]
        for (key, value) in initialValues where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
    }
}
