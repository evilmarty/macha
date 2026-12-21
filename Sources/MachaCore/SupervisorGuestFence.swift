import Darwin
import Foundation

enum SupervisorGuestFenceError: LocalizedError {
    case invalidDirectory
    case invalidRecord
    case rebootRequired
    case recoveryRequired
    case bootIdentityUnavailable
    case processIdentityUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The Supervisor data directory is not private or is invalid."
        case .invalidRecord: "The Supervisor guest safety record is invalid and requires manual attention."
        case .rebootRequired: "A previous Supervisor guest may still be running. Restart the Mac before retrying."
        case .recoveryRequired: "An interrupted Supervisor session requires recovery before starting."
        case .bootIdentityUnavailable: "The current macOS boot session could not be identified."
        case .processIdentityUnavailable: "The current process identity could not be determined."
        }
    }
}

// Keep the runtime's exclusive lock throughout inspection, recovery, and use.
// The fence is stored in supervisor.plist before launching any guest and cleared
// only after all guests are known stopped. A different boot or an exited owning
// process establishes that Virtualization.framework XPC guests from the recorded
// session cannot still be running.
struct SupervisorGuestFence {
    enum State: Equatable {
        case clear
        case active
        case recoverable(UUID)
    }

    struct ProcessIdentity: Equatable, Sendable {
        let pid: Int32
        let startSec: Int64
        let startUsec: Int32
    }

    private let directory: URL
    private let boot: UUID
    private let processOverride: ProcessIdentity?
    private let processAliveCheck: @Sendable (ProcessIdentity) -> Bool

    init(
        directory: URL,
        boot: UUID,
        process: ProcessIdentity? = nil,
        isProcessAlive: (@Sendable (ProcessIdentity) -> Bool)? = nil
    ) {
        self.directory = directory
        self.boot = boot
        self.processOverride = process
        self.processAliveCheck = isProcessAlive ?? Self.isProcessAlive
    }

    static func currentBoot() throws -> UUID {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
            size > 1, size <= 128
        else {
            throw SupervisorGuestFenceError.bootIdentityUnavailable
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0,
            size > 1, size <= buffer.count, buffer[size - 1] == 0,
            let value = UUID(uuidString: String(decoding: buffer[..<(size - 1)], as: UTF8.self))
        else {
            throw SupervisorGuestFenceError.bootIdentityUnavailable
        }
        return value
    }

    static func currentProcess() throws -> ProcessIdentity {
        let pid = getpid()
        guard let start = processStartTime(pid: pid) else {
            throw SupervisorGuestFenceError.processIdentityUnavailable
        }
        return ProcessIdentity(pid: pid, startSec: start.sec, startUsec: start.usec)
    }

    static func isProcessAlive(_ identity: ProcessIdentity) -> Bool {
        guard let start = processStartTime(pid: identity.pid) else { return false }
        return start.sec == identity.startSec && start.usec == identity.startUsec
    }

    private static func processStartTime(pid: Int32) -> (sec: Int64, usec: Int32)? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let result = mib.withUnsafeMutableBufferPointer { buffer in
            sysctl(buffer.baseAddress, UInt32(buffer.count), &info, &size, nil, 0)
        }
        guard result == 0, size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_stat != SZOMB else {
            return nil
        }
        let start = info.kp_proc.p_starttime
        return (Int64(start.tv_sec), Int32(start.tv_usec))
    }

    func inspect() throws -> State {
        guard let record = try readRecord() else { return .clear }
        return state(for: record)
    }

    func begin() throws {
        if let record = try readRecord() {
            switch state(for: record) {
            case .active:
                throw SupervisorGuestFenceError.rebootRequired
            case .recoverable:
                throw SupervisorGuestFenceError.recoveryRequired
            case .clear:
                break
            }
        }
        let owner = try processOverride ?? Self.currentProcess()
        let record = SupervisorSetup.GuestFence(
            boot: boot,
            pid: owner.pid,
            processStartSec: owner.startSec,
            processStartUsec: owner.startUsec
        )
        do {
            try SupervisorSetup.writeGuestFence(record, directory: directory)
        } catch SupervisorSetupError.invalidDirectory {
            throw SupervisorGuestFenceError.invalidDirectory
        } catch SupervisorSetupError.invalidState {
            throw SupervisorGuestFenceError.invalidRecord
        }
    }

    // Call only after all guests are verified stopped and recovery is complete.
    func clear(expectedBoot: UUID) throws {
        guard let record = try readRecord(), record.boot == expectedBoot else {
            throw SupervisorGuestFenceError.invalidRecord
        }
        do {
            try SupervisorSetup.clearGuestFence(directory: directory)
        } catch SupervisorSetupError.invalidDirectory {
            throw SupervisorGuestFenceError.invalidDirectory
        } catch SupervisorSetupError.invalidState {
            throw SupervisorGuestFenceError.invalidRecord
        }
    }

    private func state(for record: SupervisorSetup.GuestFence) -> State {
        guard record.boot == boot else { return .recoverable(record.boot) }
        let owner = ProcessIdentity(
            pid: record.pid, startSec: record.processStartSec, startUsec: record.processStartUsec
        )
        return processAliveCheck(owner) ? .active : .recoverable(record.boot)
    }

    private func readRecord() throws -> SupervisorSetup.GuestFence? {
        do {
            return try SupervisorSetup.readGuestFence(directory: directory)
        } catch SupervisorSetupError.invalidDirectory {
            throw SupervisorGuestFenceError.invalidDirectory
        } catch SupervisorSetupError.invalidState {
            throw SupervisorGuestFenceError.invalidRecord
        }
    }
}
