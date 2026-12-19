import CoreFoundation
import Foundation

enum SupervisorAppOptionsError: LocalizedError {
    case invalid
    case invalidOption(String)
    case unsupported

    var errorDescription: String? {
        switch self {
        case .invalid: "The app options do not match its schema."
        case .invalidOption(let path): "Invalid app option: \(path)."
        case .unsupported: "The app options schema uses an unsupported type."
        }
    }
}

enum SupervisorAppOptions {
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
                  (limits[0].isEmpty || Double(limits[0]) != nil),
                  (limits[1].isEmpty || Double(limits[1]) != nil) else { return nil }
            if let minimum = Double(limits[0]) { result["lengthMin"] = minimum }
            if let maximum = Double(limits[1]) { result["lengthMax"] = maximum }
        }
        return result
    }

    @discardableResult
    static func validate(_ options: [String: Any], schema: [String: Any]) throws -> [String: Any] {
        try validateMap(options, schema: schema)
    }

    private static func validateMap(_ value: [String: Any], schema: [String: Any]) throws -> [String: Any] {
        var sanitized: [String: Any] = [:]
        for key in value.keys.sorted() where schema[key] == nil {
            NSLog("macha: ignoring unknown app option '%@'", key)
        }
        for key in schema.keys.sorted() {
            guard let specification = schema[key] else { continue }
            let safeKey = !key.isEmpty && key.utf8.count <= 128 && key.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
            }
            guard let item = value[key] else {
                if optional(specification) { continue }
                throw safeKey ? SupervisorAppOptionsError.invalidOption(key) : .invalid
            }
            do {
                sanitized[key] = try validateValue(item, specification: specification)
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

    private static func validateValue(_ value: Any, specification: Any) throws -> Any {
        if let nested = specification as? [String: Any] {
            guard let object = value as? [String: Any] else { throw SupervisorAppOptionsError.invalid }
            return try validateMap(object, schema: nested)
        }
        if let list = specification as? [Any] {
            guard list.count == 1 else { throw SupervisorAppOptionsError.unsupported }
            guard let values = value as? [Any] else { throw SupervisorAppOptionsError.invalid }
            return try values.map { try validateValue($0, specification: list[0]) }
        }
        guard let raw = specification as? String else { throw SupervisorAppOptionsError.unsupported }
        let type = raw.hasSuffix("?") ? String(raw.dropLast()) : raw
        if let text = value as? String, text.hasPrefix("!secret ") {
            throw SupervisorAppOptionsError.unsupported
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
                  expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else {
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
                  (limits[0].isEmpty || Double(limits[0]) != nil),
                  (limits[1].isEmpty || Double(limits[1]) != nil) else {
                throw SupervisorAppOptionsError.unsupported
            }
            bounds = (Double(limits[0]), Double(limits[1]))
        }
        func checkBounds(_ number: Double) throws {
            guard number.isFinite, bounds.0.map({ number >= $0 }) ?? true,
                  bounds.1.map({ number <= $0 }) ?? true else { throw SupervisorAppOptionsError.invalid }
        }
        switch name {
        case "str", "password":
            guard let text = value as? String else { throw SupervisorAppOptionsError.invalid }
            try checkBounds(Double(text.count))
        case "bool":
            guard parts.count == 1, let number = value as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else { throw SupervisorAppOptionsError.invalid }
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
                  let url = URLComponents(string: text), url.scheme != nil, url.host != nil else {
                throw SupervisorAppOptionsError.invalid
            }
        case "email":
            guard parts.count == 1, let text = value as? String,
                  text.split(separator: "@", omittingEmptySubsequences: false).count == 2,
                  !text.hasPrefix("@"), !text.hasSuffix("@") else { throw SupervisorAppOptionsError.invalid }
        default:
            throw SupervisorAppOptionsError.unsupported
        }
        return value
    }
}
