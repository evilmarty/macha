import Foundation
import XCTest

@testable import MachaCore

private actor GuestRuntimeTestGuest: GuestRuntimeGuest {
    private(set) var created = false
    private(set) var started = false
    private(set) var stopped = false
    private(set) var gracefulStop: Bool?
    private(set) var stopCount = 0
    private let failCreate: Bool
    private let failStart: Bool
    private let failStop: Bool

    init(failCreate: Bool = false, failStart: Bool = false, failStop: Bool = false) {
        self.failCreate = failCreate
        self.failStart = failStart
        self.failStop = failStop
    }

    func create() async throws {
        if failCreate { throw ContainerGuestRuntimeError.cleanup("create failed") }
        created = true
    }

    func start() async throws {
        guard created else { throw ContainerGuestRuntimeError.notCreated }
        if failStart { throw ContainerGuestRuntimeError.cleanup("start failed") }
        started = true
    }

    func wait() async throws -> Int32 {
        guard started else { throw ContainerGuestRuntimeError.notStarted }
        return 0
    }

    func address() async throws -> String {
        guard started else { throw ContainerGuestRuntimeError.notStarted }
        return "192.0.2.10"
    }

    func stop(graceful: Bool) async throws {
        stopCount += 1
        gracefulStop = graceful
        if failStop { throw ContainerGuestRuntimeError.cleanup("stop failed") }
        stopped = true
        started = false
    }
}

final class GuestRuntimeTests: XCTestCase {
    private func specification(
        identifier: String = "macha-test",
        imageReference: String = "example.invalid/test:aarch64",
        imageDigest: String? = nil,
        mounts: [GuestMountSpecification] = [],
        serialPorts: [GuestSerialPortSpecification] = []
    ) -> GuestSpecification {
        GuestSpecification(
            identifier: identifier,
            imageReference: imageReference,
            imageDigest: imageDigest,
            runsDirectory: FileManager.default.temporaryDirectory,
            process: GuestProcessSpecification(arguments: ["/init"], hostname: "macha-test"),
            resources: GuestResources(cpus: 2, memoryBytes: 512 * 1024 * 1024),
            mounts: mounts,
            serialPorts: serialPorts,
            network: GuestNetworkSpecification(identifierPrefix: "macha-test")
        )
    }

    func testValidSpecification() throws {
        let spec = specification(
            mounts: [.share(source: "/tmp/share", destination: "/share")]
        )
        XCTAssertNoThrow(try spec.validate())
    }

    func testRejectsInvalidIdentifiers() {
        XCTAssertThrowsError(try specification(identifier: "../bad").validate()) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidIdentifier)
        }
    }

    func testRejectsInvalidDigest() {
        XCTAssertThrowsError(try specification(imageDigest: "sha256:bad").validate()) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidImage)
        }
    }

    func testRejectsUnsafeMountAndInitialFilePaths() {
        XCTAssertThrowsError(
            try specification(
                mounts: [.share(source: "/tmp/share", destination: "/share/../config")]
            ).validate()
        ) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidMount("/share/../config"))
        }
    }

    func testValidatesSerialPortSpecifications() {
        XCTAssertNoThrow(
            try specification(
                serialPorts: [
                    GuestSerialPortSpecification(
                        devicePath: "/dev/cu.usbserial-1410",
                        baudRate: 115_200,
                        guestAliases: ["/dev/serial/by-id/usb-Nabu_Casa_SkyConnect-if00"]
                    )
                ]
            ).validate())

        XCTAssertThrowsError(
            try specification(
                serialPorts: [
                    GuestSerialPortSpecification(devicePath: "/dev/ttyS0", baudRate: 115_200)
                ]
            ).validate()
        ) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidSerialPort("/dev/ttyS0"))
        }

        XCTAssertThrowsError(
            try specification(
                serialPorts: [
                    GuestSerialPortSpecification(devicePath: "/dev/cu.usbserial-1410", baudRate: 100)
                ]
            ).validate()
        ) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidSerialPort("/dev/cu.usbserial-1410"))
        }

        XCTAssertThrowsError(
            try specification(
                serialPorts: [
                    GuestSerialPortSpecification(devicePath: "/dev/cu.usbserial-1410", baudRate: 115_200),
                    GuestSerialPortSpecification(devicePath: "/dev/cu.usbserial-1410", baudRate: 57_600),
                ]
            ).validate()
        ) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidSerialPort("/dev/cu.usbserial-1410"))
        }

        XCTAssertThrowsError(
            try specification(
                serialPorts: [
                    GuestSerialPortSpecification(
                        devicePath: "/dev/cu.usbserial-1410",
                        baudRate: 115_200,
                        guestAliases: ["/dev/cu.usbserial-1410"]
                    )
                ]
            ).validate()
        ) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidSerialPort("/dev/cu.usbserial-1410"))
        }
    }

    func testRejectsOverlappingMountDestinations() {
        XCTAssertThrowsError(
            try specification(
                mounts: [
                    .share(source: "/tmp/share", destination: "/data"),
                    .block(source: "/tmp/data.ext4", destination: "/data/private", format: "ext4"),
                ]
            ).validate()
        ) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidMount("/data"))
        }
    }

    func testAllowsNestedShareMountsWhenParentPrecedesChildAndRejectsReversedOrder() {
        let validNested = specification(
            mounts: [
                .share(source: "/tmp/media", destination: "/media"),
                .share(source: "/Volumes/EXTERNAL", destination: "/media/EXTERNAL", readOnly: true),
            ]
        )
        XCTAssertNoThrow(try validNested.validate())

        let reversedOrder = specification(
            mounts: [
                .share(source: "/Volumes/EXTERNAL", destination: "/media/EXTERNAL"),
                .share(source: "/tmp/media", destination: "/media"),
            ]
        )
        XCTAssertThrowsError(try reversedOrder.validate()) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidMount("/media/EXTERNAL"))
        }

        let duplicateShare = specification(
            mounts: [
                .share(source: "/tmp/media", destination: "/media"),
                .share(source: "/tmp/other", destination: "/media"),
            ]
        )
        XCTAssertThrowsError(try duplicateShare.validate()) { error in
            XCTAssertEqual(error as? GuestSpecificationError, .invalidMount("/media"))
        }
    }

    func testGuestLifecycleInterface() async throws {
        let guest = GuestRuntimeTestGuest()
        try await guest.create()
        try await guest.start()
        let exitStatus = try await guest.wait()
        let address = try await guest.address()
        XCTAssertEqual(exitStatus, 0)
        XCTAssertEqual(address, "192.0.2.10")
        try await guest.stop(graceful: true)
        await Task.yield()
        let gracefulStop = await guest.gracefulStop
        let stopped = await guest.stopped
        XCTAssertEqual(gracefulStop, true)
        XCTAssertEqual(stopped, true)
    }

    func testStartRequiresCreate() async {
        let guest = GuestRuntimeTestGuest()
        do {
            try await guest.start()
            XCTFail("Start must fail before create")
        } catch let error as ContainerGuestRuntimeError {
            XCTAssertEqual(error, .notCreated)
        } catch {
            XCTFail("Unexpected error")
        }
    }

    func testForcedStopIsDistinctFromGracefulStop() async throws {
        let guest = GuestRuntimeTestGuest()
        try await guest.create()
        try await guest.start()
        try await guest.stop(graceful: false)
        let gracefulStop = await guest.gracefulStop
        let stopCount = await guest.stopCount
        XCTAssertEqual(gracefulStop, false)
        XCTAssertEqual(stopCount, 1)
    }

    func testCreateStartAndStopFailuresRemainVisible() async throws {
        for guest in [
            GuestRuntimeTestGuest(failCreate: true),
            GuestRuntimeTestGuest(failStart: true),
            GuestRuntimeTestGuest(failStop: true),
        ] {
            do {
                try await guest.create()
                try await guest.start()
                try await guest.stop(graceful: false)
                XCTFail("Lifecycle failure should be preserved")
            } catch let error as ContainerGuestRuntimeError {
                guard case .cleanup = error else {
                    XCTFail("Expected cleanup error")
                    continue
                }
            }
        }
    }
}
