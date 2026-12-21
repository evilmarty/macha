import Darwin
import Foundation
import SystemConfiguration

private enum HostnameError: LocalizedError {
    case resolution(String)

    var errorDescription: String? {
        switch self {
        case .resolution(let message): message
        }
    }
}

enum CoreEndpoints {
    struct Selection: Equatable, Sendable {
        let listenerAddresses: [String]
        let urls: [String]
    }

    static func select(
        addresses: [String], vmGateway: String?, port: UInt16, localName: String?,
        resolve: (String) throws -> [String]
    ) -> Selection {
        let numeric = addresses.map { "http://\($0):\(port)" }
        let fallback = Selection(listenerAddresses: addresses, urls: numeric)
        guard let localName, isValidLabel(localName) else {
            UnifiedLogging.supervisor.warning("Local hostname is unavailable; using numeric addresses.")
            return fallback
        }
        let hostname = "\(localName).local"
        do {
            let resolved = Set(try resolve(hostname))
            let lanAddresses = Set(addresses.filter { $0 != "127.0.0.1" })
            var allowed = Set(addresses)
            if let vmGateway { allowed.insert(vmGateway) }
            guard !resolved.isDisjoint(with: lanAddresses), resolved.isSubset(of: allowed) else {
                UnifiedLogging.supervisor.warning(
                    "Local hostname does not resolve to the selected listeners; using numeric addresses.")
                return fallback
            }
            var listeners = addresses
            if let vmGateway, resolved.contains(vmGateway), !listeners.contains(vmGateway) {
                listeners.append(vmGateway)
            }
            return Selection(listenerAddresses: listeners, urls: ["http://\(hostname):\(port)"] + numeric)
        } catch {
            UnifiedLogging.supervisor.warning(
                "Local hostname could not be resolved: \(error.localizedDescription, privacy: .public); using numeric addresses."
            )
            return fallback
        }
    }

    static func current(addresses: [String], vmGateway: String?, port: UInt16) -> Selection {
        let name = SCDynamicStoreCopyLocalHostName(nil) as String?
        return select(
            addresses: addresses, vmGateway: vmGateway, port: port,
            localName: name, resolve: resolveIPv4)
    }

    private static func isValidLabel(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 63, name.first != "-", name.last != "-" else {
            return false
        }
        return name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }

    private static func resolveIPv4(_ hostname: String) throws -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var first: UnsafeMutablePointer<addrinfo>?
        let code = getaddrinfo(hostname, nil, &hints, &first)
        guard code == 0 else { throw HostnameError.resolution(String(cString: gai_strerror(code))) }
        defer { if let first { freeaddrinfo(first) } }
        var addresses: [String] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ai_next }
            guard let address = entry.pointee.ai_addr else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address, entry.pointee.ai_addrlen, &host,
                socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard result == 0 else { throw HostnameError.resolution(String(cString: gai_strerror(result))) }
            addresses.append(String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        return addresses
    }
}
