import CoreFoundation
import CryptoKit
import Foundation
import Yams

enum SupervisorAppOptionsError: LocalizedError {
    case invalid
    case invalidOption(String)
    case missingSecret(String)
    case unsupported

    var errorDescription: String? {
        switch self {
        case .invalid: "The app options do not match its schema."
        case .invalidOption(let path): "Invalid app option: \(path)."
        case .missingSecret(let name): "Secret '\(name)' not found."
        case .unsupported: "The app options schema uses an unsupported type."
        }
    }
}

enum SupervisorPwnedCheck {
    typealias RangeLookup = @Sendable (String) async throws -> String

    static func sha1Hex(_ secret: String) -> String {
        Insecure.SHA1.hash(data: Data(secret.utf8))
            .map { String(format: "%02X", $0) }
            .joined()
    }

    static func isPwned(
        _ secrets: [String],
        lookup: RangeLookup = SupervisorPwnedCheck.fetchHIBPRange
    ) async -> Bool {
        var seen: Set<String> = []
        for secret in secrets where !secret.isEmpty && seen.insert(secret).inserted {
            let digest = sha1Hex(secret)
            let prefix = String(digest.prefix(5))
            let suffix = String(digest.dropFirst(5))
            do {
                let body = try await lookup(prefix)
                for line in body.split(whereSeparator: \.isNewline) {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2,
                        parts[0].trimmingCharacters(in: .whitespaces).uppercased() == suffix,
                        let count = Int(parts[1].trimmingCharacters(in: .whitespaces)),
                        count > 0
                    else { continue }
                    return true
                }
            } catch {
                UnifiedLogging.supervisor.error("unable to query pwned passwords service")
            }
        }
        return false
    }

    static func fetchHIBPRange(prefix: String) async throws -> String {
        guard prefix.count == 5, prefix.allSatisfy(\.isHexDigit),
            let url = URL(string: "https://api.pwnedpasswords.com/range/\(prefix)")
        else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("true", forHTTPHeaderField: "Add-Padding")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            let text = String(data: data, encoding: .utf8)
        else {
            throw URLError(.badServerResponse)
        }
        return text
    }
}

enum SupervisorAppOptions {
    typealias SecretResolver = (String) -> Any?

    static func secretName(in value: Any) -> String? {
        guard let text = value as? String, text.hasPrefix("!secret ") else { return nil }
        let name = text.dropFirst(8).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    static func loadSecrets(from sharedDirectory: URL) -> [String: Any] {
        guard let configDirectory = try? SupervisorConfigurationLayout.configuration(directory: sharedDirectory) else {
            return [:]
        }
        return loadSecrets(at: configDirectory.appendingPathComponent("secrets.yaml"))
    }

    static func loadSecrets(at fileURL: URL) -> [String: Any] {
        guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
            values.isRegularFile == true, values.isSymbolicLink != true,
            (values.fileSize ?? 0) <= 1_048_576,
            let data = try? Data(contentsOf: fileURL),
            let text = String(data: data, encoding: .utf8),
            let parsed = try? Yams.load(yaml: text) as? [String: Any]
        else {
            return [:]
        }
        return parsed
    }

    static func resolveSecrets(in options: [String: Any], resolveSecret: SecretResolver) throws -> [String: Any] {
        var resolved: [String: Any] = [:]
        for (key, value) in options {
            resolved[key] = try resolveSecretValue(value, resolveSecret: resolveSecret)
        }
        return resolved
    }

    static func resolveSecrets(in data: Data, resolveSecret: SecretResolver) throws -> Data {
        guard let options = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SupervisorAppOptionsError.invalid
        }
        let resolved = try resolveSecrets(in: options, resolveSecret: resolveSecret)
        guard JSONSerialization.isValidJSONObject(resolved) else {
            throw SupervisorAppOptionsError.invalid
        }
        return try JSONSerialization.data(withJSONObject: resolved, options: [.sortedKeys])
    }

    private static func resolveSecretValue(_ value: Any, resolveSecret: SecretResolver) throws -> Any {
        if let nested = value as? [String: Any] {
            return try resolveSecrets(in: nested, resolveSecret: resolveSecret)
        }
        if let list = value as? [Any] {
            return try list.map { try resolveSecretValue($0, resolveSecret: resolveSecret) }
        }
        if let text = value as? String, text == "!secret" || text.hasPrefix("!secret ") {
            guard let name = secretName(in: text) else { throw SupervisorAppOptionsError.invalid }
            guard let resolved = resolveSecret(name) else {
                throw SupervisorAppOptionsError.missingSecret(name)
            }
            return resolved
        }
        return value
    }

    static func passwordValues(
        in options: [String: Any], schema: [String: Any],
        resolveSecret: SecretResolver? = nil
    ) -> [String] {
        var result: [String] = []
        collectPasswords(options, schema: schema, resolveSecret: resolveSecret, into: &result)
        return result
    }

    private static func collectPasswords(
        _ value: [String: Any], schema: [String: Any],
        resolveSecret: SecretResolver?, into result: inout [String]
    ) {
        for key in schema.keys.sorted() {
            guard let specification = schema[key], let item = value[key] else { continue }
            collectPasswordValue(item, specification: specification, resolveSecret: resolveSecret, into: &result)
        }
    }

    private static func collectPasswordValue(
        _ value: Any, specification: Any,
        resolveSecret: SecretResolver?, into result: inout [String]
    ) {
        if let nested = specification as? [String: Any], let object = value as? [String: Any] {
            collectPasswords(object, schema: nested, resolveSecret: resolveSecret, into: &result)
            return
        }
        if let list = specification as? [Any], list.count == 1, let values = value as? [Any] {
            for item in values {
                collectPasswordValue(item, specification: list[0], resolveSecret: resolveSecret, into: &result)
            }
            return
        }
        guard let raw = specification as? String else { return }
        let type = raw.hasSuffix("?") ? String(raw.dropLast()) : raw
        let name = String(type.prefix(while: { $0 != "(" }))
        guard name == "password" else { return }
        let actual: Any
        if let key = secretName(in: value), let resolved = resolveSecret?(key) {
            actual = resolved
        } else {
            actual = value
        }
        if let text = actual as? String, !text.isEmpty {
            result.append(text)
        }
    }

    static func uiSchema(_ schema: [String: Any]) -> [[String: Any]]? {
        var result: [[String: Any]] = []
        for key in schema.keys.sorted() {
            guard let specification = schema[key], let item = uiNode(key, specification: specification) else {
                return nil
            }
            result.append(item)
        }
        return result
    }

    private static func validDeviceSpec(_ type: String) -> Bool {
        if type == "device" { return true }
        guard type.hasPrefix("device("), type.hasSuffix(")") else { return false }
        let inner = type.dropFirst(7).dropLast()
        guard !inner.isEmpty else { return false }
        let parts = inner.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0] == "subsystem" && !parts[1].isEmpty
    }

    private static func uiNode(_ key: String, specification: Any, multiple: Bool = false) -> [String: Any]? {
        if let list = specification as? [Any] {
            guard !multiple, list.count == 1 else { return nil }
            return uiNode(key, specification: list[0], multiple: true)
        }
        if let nested = specification as? [String: Any] {
            guard let children = uiSchema(nested) else { return nil }
            return ["name": key, "type": "schema", "schema": children, "optional": true, "multiple": multiple]
        }
        guard let raw = specification as? String else { return nil }
        let isOptional = raw.hasSuffix("?")
        let type = isOptional ? String(raw.dropLast()) : raw
        let name = String(type.prefix(while: { $0 != "(" }))
        var result: [String: Any] = ["name": key, "required": !isOptional]
        if isOptional { result["optional"] = true }
        if multiple { result["multiple"] = true }
        switch name {
        case "str", "password", "match", "url", "email":
            result["type"] = "string"
            if name == "password" || name == "url" || name == "email" { result["format"] = name }
        case "device":
            guard validDeviceSpec(type) else { return nil }
            result["type"] = "string"
        case "int", "port": result["type"] = "integer"
        case "float": result["type"] = "float"
        case "bool": result["type"] = "boolean"
        case "list":
            guard type.hasPrefix("list("), type.hasSuffix(")") else { return nil }
            result["type"] = "select"
            result["options"] = type.dropFirst(5).dropLast().split(separator: "|").map(String.init)
        default: return nil
        }
        if ["str", "password", "int", "float"].contains(name), type.contains("(") {
            guard type.hasSuffix(")"), let start = type.firstIndex(of: "(") else { return nil }
            let limits = type[type.index(after: start)..<type.index(before: type.endIndex)]
                .split(separator: ",", omittingEmptySubsequences: false)
            guard limits.count == 2,
                limits[0].isEmpty || Double(limits[0]) != nil,
                limits[1].isEmpty || Double(limits[1]) != nil
            else { return nil }
            if let minimum = Double(limits[0]) { result["lengthMin"] = minimum }
            if let maximum = Double(limits[1]) { result["lengthMax"] = maximum }
        }
        return result
    }

    @discardableResult
    static func validate(
        _ options: [String: Any], schema: [String: Any],
        resolveSecret: SecretResolver? = nil
    ) throws -> [String: Any] {
        try validateMap(options, schema: schema, resolveSecret: resolveSecret)
    }

    private static func validateMap(
        _ value: [String: Any], schema: [String: Any],
        resolveSecret: SecretResolver?
    ) throws -> [String: Any] {
        var sanitized: [String: Any] = [:]
        for key in value.keys.sorted() where schema[key] == nil {
            UnifiedLogging.supervisor.warning("ignoring unknown app option '\(key, privacy: .public)'")
        }
        for key in schema.keys.sorted() {
            guard let specification = schema[key] else { continue }
            let safeKey =
                !key.isEmpty && key.utf8.count <= 128
                && key.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
                }
            guard let item = value[key] else {
                if optional(specification) { continue }
                throw safeKey ? SupervisorAppOptionsError.invalidOption(key) : .invalid
            }
            do {
                sanitized[key] = try validateValue(item, specification: specification, resolveSecret: resolveSecret)
            } catch SupervisorAppOptionsError.invalid {
                throw safeKey ? SupervisorAppOptionsError.invalidOption(key) : .invalid
            } catch SupervisorAppOptionsError.invalidOption(let child) {
                throw safeKey ? SupervisorAppOptionsError.invalidOption("\(key).\(child)") : .invalid
            }
        }
        return sanitized
    }

    private static func optional(_ specification: Any) -> Bool {
        if let text = specification as? String { return text.hasSuffix("?") }
        if let array = specification as? [Any], array.count == 1 { return optional(array[0]) }
        return false
    }

    private static func validateValue(
        _ value: Any, specification: Any,
        resolveSecret: SecretResolver?
    ) throws -> Any {
        if let nested = specification as? [String: Any] {
            guard let object = value as? [String: Any] else { throw SupervisorAppOptionsError.invalid }
            return try validateMap(object, schema: nested, resolveSecret: resolveSecret)
        }
        if let list = specification as? [Any] {
            guard list.count == 1 else { throw SupervisorAppOptionsError.unsupported }
            guard let values = value as? [Any] else { throw SupervisorAppOptionsError.invalid }
            return try values.map { try validateValue($0, specification: list[0], resolveSecret: resolveSecret) }
        }
        guard let raw = specification as? String else { throw SupervisorAppOptionsError.unsupported }
        let type = raw.hasSuffix("?") ? String(raw.dropLast()) : raw
        if let text = value as? String, text == "!secret" || text.hasPrefix("!secret ") {
            guard let key = secretName(in: text) else { throw SupervisorAppOptionsError.invalid }
            guard let resolved = resolveSecret?(key) else {
                throw SupervisorAppOptionsError.missingSecret(key)
            }
            _ = try validateValue(resolved, specification: specification, resolveSecret: nil)
            return text
        }
        if type == "device" || type.hasPrefix("device(") {
            guard validDeviceSpec(type) else { throw SupervisorAppOptionsError.unsupported }
            guard let text = value as? String, text.hasPrefix("/"), text.count > 1,
                !text.split(separator: "/").contains(".."),
                !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else {
                throw SupervisorAppOptionsError.invalid
            }
            return text
        }
        if type.hasPrefix("list("), type.hasSuffix(")") {
            guard let text = value as? String else { throw SupervisorAppOptionsError.invalid }
            let choices = type.dropFirst(5).dropLast().split(separator: "|").map(String.init)
            guard choices.contains(text) else { throw SupervisorAppOptionsError.invalid }
            return text
        }
        if type.hasPrefix("match("), type.hasSuffix(")") {
            guard let text = value as? String else { throw SupervisorAppOptionsError.invalid }
            let pattern = String(type.dropFirst(6).dropLast())
            guard let expression = try? NSRegularExpression(pattern: "^(?:\(pattern))"),
                expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            else {
                throw SupervisorAppOptionsError.invalid
            }
            return text
        }
        let parts = type.split(separator: "(", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(parts[0])
        var bounds: (Double?, Double?) = (nil, nil)
        if parts.count == 2 {
            guard type.hasSuffix(")") else { throw SupervisorAppOptionsError.unsupported }
            let limits = parts[1].dropLast().split(separator: ",", omittingEmptySubsequences: false)
            guard limits.count == 2,
                limits[0].isEmpty || Double(limits[0]) != nil,
                limits[1].isEmpty || Double(limits[1]) != nil
            else {
                throw SupervisorAppOptionsError.unsupported
            }
            bounds = (Double(limits[0]), Double(limits[1]))
        }
        func checkBounds(_ number: Double) throws {
            guard number.isFinite, bounds.0.map({ number >= $0 }) ?? true,
                bounds.1.map({ number <= $0 }) ?? true
            else { throw SupervisorAppOptionsError.invalid }
        }
        switch name {
        case "str", "password":
            guard let text = value as? String else { throw SupervisorAppOptionsError.invalid }
            try checkBounds(Double(text.count))
        case "bool":
            guard parts.count == 1, let number = value as? NSNumber,
                CFGetTypeID(number) == CFBooleanGetTypeID()
            else { throw SupervisorAppOptionsError.invalid }
        case "int", "float", "port":
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                throw SupervisorAppOptionsError.invalid
            }
            let amount = number.doubleValue
            if name != "float", amount.rounded(.towardZero) != amount { throw SupervisorAppOptionsError.invalid }
            if name == "port", !(1...65535).contains(amount) { throw SupervisorAppOptionsError.invalid }
            try checkBounds(amount)
        case "url":
            guard parts.count == 1, let text = value as? String,
                let url = URLComponents(string: text), url.scheme != nil, url.host != nil
            else {
                throw SupervisorAppOptionsError.invalid
            }
        case "email":
            guard parts.count == 1, let text = value as? String,
                text.split(separator: "@", omittingEmptySubsequences: false).count == 2,
                !text.hasPrefix("@"), !text.hasSuffix("@")
            else { throw SupervisorAppOptionsError.invalid }
        default:
            throw SupervisorAppOptionsError.unsupported
        }
        return value
    }
}
