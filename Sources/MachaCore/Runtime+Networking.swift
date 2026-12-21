import Foundation
import Network

extension MachaRuntime {
    public func updateBluetoothProxyEnabled(_ enabled: Bool) async {
        bluetoothProxyEnabled = enabled
        guard active != nil, hostPortOverride == nil else { return }
        if enabled {
            await startBluetoothProxyIfEnabled()
        } else {
            await stopBluetoothProxy()
        }
    }

    func startBluetoothProxyIfEnabled() async {
        guard bluetoothProxyEnabled,
            active?.bluetoothProxy == nil,
            let network = supervisorNetwork
        else {
            return
        }
        let identity = BluetoothProxyService.defaultIdentity(directory: directory)
        let proxy = BluetoothProxyService(
            bindHost: network.gateway,
            preferredPort: BluetoothProxyService.defaultPort,
            allowedPeerIP: network.guest,
            identity: identity,
            onWarning: { [supervisorLog] message in
                do { try supervisorLog.record("Bluetooth proxy: \(message)") } catch {
                    UnifiedLogging.supervisor.warning("Bluetooth proxy: \(message, privacy: .public)")
                }
            },
            onStatusChange: { [weak self] status in
                Task { await self?.handleBluetoothProxyStatus(status) }
            }
        )
        do {
            let port = try await proxy.start()
            guard active != nil, bluetoothProxyEnabled else {
                await proxy.stop()
                return
            }
            active?.bluetoothProxy = proxy
            active?.discoveryRelay?.publishLocalService(proxy.localServiceAnnouncement(port: port))
            try? supervisorLog.record("Bluetooth proxy listening on \(network.gateway):\(port) for \(network.guest).")
        } catch {
            let message = "Bluetooth proxy could not start: \(error.localizedDescription)"
            try? supervisorLog.record(message)
            reportEvent?(
                .bluetoothProxyStatus(
                    BluetoothProxyStatus(
                        isRunning: false,
                        scannerState: .failed,
                        scannerMode: .passive,
                        connectedClients: 0,
                        activeGATTConnections: 0,
                        maxGATTConnections: 3,
                        lastWarning: error.localizedDescription
                    )))
            reportEvent?(.discoveryWarning(message))
        }
    }

    private func handleBluetoothProxyStatus(_ status: BluetoothProxyStatus) {
        reportEvent?(.bluetoothProxyStatus(status))
        if status.isRunning {
            try? supervisorLog.record("Bluetooth proxy status: \(status.summaryText)")
        }
    }

    func stopBluetoothProxy() async {
        active?.discoveryRelay?.unpublishLocalService()
        guard let proxy = active?.bluetoothProxy else {
            reportEvent?(.bluetoothProxyStatus(.stopped))
            return
        }
        active?.bluetoothProxy = nil
        await proxy.stop()
        reportEvent?(.bluetoothProxyStatus(.stopped))
        try? supervisorLog.record("Bluetooth proxy stopped.")
    }

    func configuredPorts() throws -> [UInt16]? {
        let file = try SupervisorConfigurationLayout.configuration(directory: directory)
            .appendingPathComponent(".storage/http")
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        return try CoreHTTPPorts.candidates(from: data)
    }

    private func activePort(guest: String) async throws -> UInt16? {
        guard let candidates = try configuredPorts() else { return nil }
        let session = self.session
        let port = try await CoreHTTPPorts.activePort(in: candidates) { candidate in
            let url = URL(string: "http://\(guest):\(candidate)/")!
            do {
                let (body, response) = try await session.data(from: url)
                return (response as? HTTPURLResponse)?.statusCode == 200
                    && String(decoding: body, as: UTF8.self).contains("Home Assistant")
            } catch let error as URLError {
                switch error.code {
                case .cancelled:
                    throw CancellationError()
                case .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
                    return false
                default:
                    throw error
                }
            }
        }
        if port == nil {
            try await CoreHTTPPorts.checkLocalAccess(to: guest, port: candidates[0])
        }
        return port
    }

    func waitForActivePort(guest: String, generation: UUID) async throws -> UInt16 {
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        while ContinuousClock.now < deadline {
            try checkStartup(generation)
            if let port = try await activePort(guest: guest) { return port }
            try await Task.sleep(for: .seconds(2))
        }
        throw RuntimeError.readinessTimedOut("The active Home Assistant HTTP port could not be determined.")
    }

    func startForwarder(port: UInt16, guest: String, addresses: [String], generation: UUID) async throws {
        try checkStartup(generation)
        let forwarder = PortForwarder(addresses: addresses, port: NWEndpoint.Port(rawValue: hostPortOverride ?? port)!)
        active?.forwarder = forwarder
        try await forwarder.start(guest: guest, guestPort: NWEndpoint.Port(rawValue: port)) { [weak self] message in
            Task { await self?.forwarderFailed(generation, message: message) }
        }
        try checkStartup(generation)
    }

    func endpointSelection(
        addresses: [String], vmGateway: String, port: UInt16,
        generation: UUID
    ) async throws -> CoreEndpoints.Selection {
        if let hostPortOverride {
            try checkStartup(generation)
            return .init(listenerAddresses: ["127.0.0.1"], urls: ["http://127.0.0.1:\(hostPortOverride)"])
        }
        let available = try localAddresses(including: vmGateway)
        let gateway = available.contains(vmGateway) ? vmGateway : nil
        let result = await Task.detached {
            CoreEndpoints.current(addresses: addresses, vmGateway: gateway, port: port)
        }.value
        try checkStartup(generation)
        return result
    }

    func monitorPort(
        _ initialPort: UInt16, guest: String, addresses: [String],
        vmGateway: String, generation: UUID
    ) async {
        var current = initialPort
        do {
            while true {
                try await Task.sleep(for: .seconds(5))
                try checkStartup(generation)
                let found = try await activePort(guest: guest)
                try checkStartup(generation)
                if found == current { continue }
                try await active?.forwarder?.stop()
                try checkStartup(generation)
                active?.forwarder = nil
                reportEvent?(.progress("Waiting for Core to respond"))
                let port: UInt16
                if let found {
                    port = found
                } else {
                    port = try await waitForActivePort(guest: guest, generation: generation)
                }
                let endpoints = try await endpointSelection(
                    addresses: addresses, vmGateway: vmGateway,
                    port: port, generation: generation)
                try await startForwarder(
                    port: port, guest: guest, addresses: endpoints.listenerAddresses,
                    generation: generation)
                try await waitForHTTP(port: port, generation: generation)
                try checkStartup(generation)
                current = port
                reportEvent?(.endpoints(endpoints.urls))
            }
        } catch is CancellationError {
            return
        } catch {
            guard launchID == generation else { return }
            let report = reportEvent
            do {
                try await stop(graceful: true)
                report?(.failed("Core's HTTP endpoint failed: \(error.localizedDescription)"))
            } catch let cleanupError {
                report?(
                    .failed(
                        "Core's HTTP endpoint failed: \(error.localizedDescription) Cleanup failed: \(cleanupError.localizedDescription)"
                    ))
            }
        }
    }

    func waitForHTTP(port: UInt16, generation: UUID) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        let url = URL(string: "http://127.0.0.1:\(hostPortOverride ?? port)/")!
        var detail = "No HTTP response."
        while ContinuousClock.now < deadline {
            try checkStartup(generation)
            do {
                let (_, response) = try await session.data(from: url)
                if (response as? HTTPURLResponse)?.statusCode == 200 { return }
                if let status = (response as? HTTPURLResponse)?.statusCode {
                    detail = "HTTP \(status)."
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                detail = error.localizedDescription
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw RuntimeError.readinessTimedOut(detail)
    }

    func checkStartup(_ generation: UUID) throws {
        try Task.checkCancellation()
        if let startupFailure { throw RuntimeError.startup(startupFailure) }
        guard launchID == generation, active != nil else { throw RuntimeError.exitedDuringStartup }
    }

    func unexpectedExit(_ generation: UUID, message: String) async {
        guard launchID == generation else { return }
        if isStarting {
            startupFailure = message
            startupExited = true
            return
        }
        let report = reportEvent
        do {
            try await stop(graceful: false)
            report?(.failed(message))
        } catch {
            report?(.failed("\(message) Cleanup failed: \(error.localizedDescription)"))
        }
    }

    func discoveryRelayFailed(_ generation: UUID, message: String) {
        guard launchID == generation else { return }
        reportEvent?(.discoveryWarning("Network discovery: \(message)"))
    }

    func forwarderFailed(_ generation: UUID, message: String) async {
        guard launchID == generation else { return }
        if isStarting {
            startupFailure = "The LAN endpoint failed: \(message)"
            return
        }
        let report = reportEvent
        do {
            try await stop(graceful: true)
            report?(.failed("The LAN endpoint failed: \(message)"))
        } catch {
            report?(.failed("The LAN endpoint failed: \(message) Cleanup failed: \(error.localizedDescription)"))
        }
    }

}
