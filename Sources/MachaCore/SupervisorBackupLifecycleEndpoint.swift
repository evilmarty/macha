import CoreFoundation
import Foundation

struct SupervisorBackupLifecycleEndpoint: Sendable {
    let storage: SupervisorBackupStorage
    let freeze: SupervisorBackupFreezeController

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target), url.query == nil,
            url.scheme == nil, url.host == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid backup request")
        }
        switch url.path {
        case "/backups/options":
            return await options(request)
        case "/backups/reload":
            return await reload(request)
        case "/backups/freeze":
            return await handleFreeze(request)
        case "/backups/thaw":
            return await handleThaw(request)
        default:
            return .error(404, "Not Found")
        }
    }

    private func options(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard let object = Self.decodeJSONObject(request.body),
            object.keys.allSatisfy({ $0 == "days_until_stale" })
        else {
            return .error(400, "Unsupported backup options")
        }
        if let rawDays = object["days_until_stale"] {
            guard let days = Self.positiveInteger(rawDays) else {
                return .error(400, "Invalid days_until_stale")
            }
            do {
                try await storage.setDaysUntilStale(days)
            } catch {
                UnifiedLogging.supervisor.error("unable to persist Supervisor backup options")
                return .error(500, "Unable to update backup options")
            }
        }
        return Self.ok
    }

    private func reload(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard Self.isEmptyOrEmptyObject(request.body) else {
            return .error(400, "Invalid backup reload request")
        }
        do {
            try await storage.reload()
            return Self.ok
        } catch {
            UnifiedLogging.supervisor.error("unable to reload Supervisor backups")
            return .error(500, "Unable to reload backups")
        }
    }

    private func handleFreeze(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        let timeout: TimeInterval
        if request.body.isEmpty {
            timeout = SupervisorBackupFreezeController.defaultTimeout
        } else {
            guard let object = Self.decodeJSONObject(request.body),
                object.keys.allSatisfy({ $0 == "timeout" })
            else {
                return .error(400, "Unsupported backup freeze options")
            }
            if let rawTimeout = object["timeout"] {
                guard let seconds = Self.positiveInteger(rawTimeout) else {
                    return .error(400, "Invalid freeze timeout")
                }
                timeout = TimeInterval(seconds)
            } else {
                timeout = SupervisorBackupFreezeController.defaultTimeout
            }
        }
        do {
            try await freeze.freeze(timeout: timeout)
            return Self.ok
        } catch SupervisorBackupFreezeError.alreadyFrozen {
            return .error(409, "Backups are already frozen")
        } catch SupervisorJobError.busy {
            return .error(409, "Another backup or restore is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch {
            UnifiedLogging.supervisor.error("unable to freeze Supervisor backups")
            return .error(500, "Unable to freeze backups")
        }
    }

    private func handleThaw(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard Self.isEmptyOrEmptyObject(request.body) else {
            return .error(400, "Invalid backup thaw request")
        }
        do {
            try await freeze.thaw()
            return Self.ok
        } catch SupervisorBackupFreezeError.notFrozen {
            return .error(400, "Backups are not currently frozen")
        } catch SupervisorJobError.busy {
            return .error(409, "Another backup or restore is running")
        } catch {
            UnifiedLogging.supervisor.error("unable to thaw Supervisor backups")
            return .error(500, "Unable to thaw backups")
        }
    }

    private static var ok: SupervisorHTTPResponse {
        SupervisorHTTPResponse(
            status: 200, contentType: "application/json",
            body: Data(#"{"result":"ok","data":{}}"#.utf8))
    }

    private static func decodeJSONObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty,
            let value = try? JSONSerialization.jsonObject(with: data),
            let object = value as? [String: Any]
        else {
            return nil
        }
        return object
    }

    private static func isEmptyOrEmptyObject(_ data: Data) -> Bool {
        if data.isEmpty { return true }
        return decodeJSONObject(data)?.isEmpty == true
    }

    private static func positiveInteger(_ value: Any) -> Int? {
        guard let number = value as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID()
        else {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue >= 1,
            doubleValue <= Double(Int.max),
            floor(doubleValue) == doubleValue
        else {
            return nil
        }
        return number.intValue
    }
}
