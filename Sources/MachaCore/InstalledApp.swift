import Foundation

public struct InstalledApp: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case stopped
        case starting
        case running
        case stopping
        case interrupted
    }

    public let slug: String
    public let name: String
    public let state: State
    public let hasIngress: Bool
    public let webUI: String?
    public let sharedFolders: Set<SharedFolder>
    public let usesUART: Bool
    public let updateAvailable: Bool
    public let restartRequired: Bool
    public let latestVersion: String?
    public let progress: Double?

    public init(
        slug: String, name: String, state: State,
        hasIngress: Bool = false, webUI: String? = nil,
        sharedFolders: Set<SharedFolder> = [],
        usesUART: Bool = false,
        updateAvailable: Bool = false, restartRequired: Bool = false,
        latestVersion: String? = nil,
        progress: Double? = nil
    ) {
        self.slug = slug
        self.name = name
        self.state = state
        self.hasIngress = hasIngress
        self.webUI = webUI
        self.sharedFolders = sharedFolders
        self.usesUART = usesUART
        self.updateAvailable = updateAvailable
        self.restartRequired = restartRequired
        self.latestVersion = latestVersion
        self.progress = progress
    }

    public func uiURL(coreAddress: String?) -> URL? {
        guard state == .running else { return nil }
        if hasIngress {
            guard let coreAddress,
                var components = URLComponents(string: coreAddress),
                let scheme = components.scheme?.lowercased(),
                scheme == "http" || scheme == "https",
                let host = components.host, !host.isEmpty
            else {
                return nil
            }
            components.path = "/\(slug)"
            components.query = nil
            components.fragment = nil
            return components.url
        }
        guard let webUI, !webUI.isEmpty else { return nil }
        let rawHost: String
        if let coreAddress,
            let components = URLComponents(string: coreAddress),
            let parsedHost = components.host, !parsedHost.isEmpty
        {
            rawHost = parsedHost
        } else {
            rawHost = "127.0.0.1"
        }
        let placeholderFree = webUI.replacingOccurrences(of: "[HOST]", with: "127.0.0.1")
        guard !placeholderFree.contains("["), !placeholderFree.contains("]") else { return nil }
        let host = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
        let expanded = webUI.replacingOccurrences(of: "[HOST]", with: host)
        guard let components = URLComponents(string: expanded),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let parsedHost = components.host, !parsedHost.isEmpty
        else {
            return nil
        }
        return components.url
    }

    static func resolveWebUITemplate(_ template: String?, ports: [SupervisorAppPort], options: Data) -> String? {
        guard var expanded = template?.trimmingCharacters(in: .whitespacesAndNewlines),
            !expanded.isEmpty, expanded.utf8.count <= 1024,
            !expanded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            return nil
        }
        let parsedOptions = (try? JSONSerialization.jsonObject(with: options)) as? [String: Any]
        while let start = expanded.range(of: "[PROTO:") {
            guard let end = expanded[start.upperBound...].firstIndex(of: "]") else { return nil }
            let key = String(expanded[start.upperBound..<end])
            let useTLS = (parsedOptions?[key] as? Bool) ?? false
            expanded.replaceSubrange(start.lowerBound...end, with: useTLS ? "https" : "http")
        }
        while let start = expanded.range(of: "[PORT:") {
            guard let end = expanded[start.upperBound...].firstIndex(of: "]") else { return nil }
            let token = String(expanded[start.upperBound..<end])
            let parts = token.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard let guestPort = UInt16(parts[0]), guestPort > 0 else { return nil }
            let transport: SupervisorAppPort.Transport? =
                parts.count == 2
                ? SupervisorAppPort.Transport(rawValue: String(parts[1]).lowercased())
                : nil
            if parts.count == 2 && transport == nil { return nil }
            guard
                let mapped = ports.first(where: {
                    $0.guest == guestPort && (transport == nil ? $0.transport == .tcp : $0.transport == transport)
                }) ?? (transport == nil ? ports.first(where: { $0.guest == guestPort }) : nil)
            else {
                return nil
            }
            expanded.replaceSubrange(start.lowerBound...end, with: String(mapped.host))
        }
        let probe = expanded.replacingOccurrences(of: "[HOST]", with: "127.0.0.1")
        guard !probe.contains("["), !probe.contains("]"),
            let components = URLComponents(string: probe),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let parsedHost = components.host, !parsedHost.isEmpty
        else {
            return nil
        }
        return expanded
    }
}

extension InstalledApp.State {
    init(_ state: SupervisorAppRecord.State) {
        switch state {
        case .stopped: self = .stopped
        case .starting: self = .starting
        case .running: self = .running
        case .stopping: self = .stopping
        case .interrupted: self = .interrupted
        }
    }
}
