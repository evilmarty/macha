import Foundation
import XCTest

@testable import MachaCore

private actor RecordedCommands {
    struct Call: Equatable, Sendable {
        let executable: String
        let arguments: [String]
    }

    private(set) var calls: [Call] = []

    func record(executable: String, arguments: [String]) {
        calls.append(Call(executable: executable, arguments: arguments))
    }
}

final class SupervisorAppImageBuilderTests: XCTestCase {
    func testLoadBuildSpecFromYAMLJSONAndDefaults() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Missing Dockerfile throws missingDockerfile
        XCTAssertThrowsError(try SupervisorAppBuildSpec.load(from: directory)) { error in
            XCTAssertEqual(error as? SupervisorAppBuildError, .missingDockerfile)
        }

        // Dockerfile without build.yaml produces empty build spec
        try Data("FROM scratch\n".utf8).write(to: directory.appendingPathComponent("Dockerfile"))
        let plain = try SupervisorAppBuildSpec.load(from: directory)
        XCTAssertNil(plain.buildFrom)
        XCTAssertEqual(plain.args, [:])
        XCTAssertEqual(plain.labels, [:])
        XCTAssertEqual(plain.buildArguments(version: "1.2.3").map(\.0), ["BUILD_ARCH", "BUILD_VERSION"])

        // build.yaml with arch-mapped build_from, args, and labels
        try Data(
            """
            build_from:
              aarch64: ghcr.io/home-assistant/aarch64-base:3.20
              amd64: ghcr.io/home-assistant/amd64-base:3.20
            args:
              APP_PORT: 8080
              ENABLE_FEATURE: "yes"
            labels:
              org.opencontainers.image.title: Example
            """.utf8
        ).write(to: directory.appendingPathComponent("build.yaml"))
        let yamlSpec = try SupervisorAppBuildSpec.load(from: directory)
        XCTAssertEqual(yamlSpec.buildFrom, "ghcr.io/home-assistant/aarch64-base:3.20")
        XCTAssertEqual(yamlSpec.args, ["APP_PORT": "8080", "ENABLE_FEATURE": "yes"])
        XCTAssertEqual(yamlSpec.labels, ["org.opencontainers.image.title": "Example"])
        let resolvedArgs = Dictionary(uniqueKeysWithValues: yamlSpec.buildArguments(version: "2.0.0"))
        XCTAssertEqual(resolvedArgs["BUILD_ARCH"], "aarch64")
        XCTAssertEqual(resolvedArgs["BUILD_VERSION"], "2.0.0")
        XCTAssertEqual(resolvedArgs["BUILD_FROM"], "ghcr.io/home-assistant/aarch64-base:3.20")
        XCTAssertEqual(resolvedArgs["APP_PORT"], "8080")

        // Missing aarch64 in build_from throws invalidBuildConfig
        try Data(
            """
            build_from:
              amd64: ghcr.io/home-assistant/amd64-base:3.20
            """.utf8
        ).write(to: directory.appendingPathComponent("build.yaml"))
        XCTAssertThrowsError(try SupervisorAppBuildSpec.load(from: directory)) { error in
            XCTAssertEqual(error as? SupervisorAppBuildError, .invalidBuildConfig("build_from"))
        }

        // build.json works when build.yaml is absent (including boolean args)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("build.yaml"))
        try Data(#"{"build_from":"alpine:3.20","args":{"MODE":"prod","DEBUG":true,"STRIP":false,"COUNT":1}}"#.utf8)
            .write(to: directory.appendingPathComponent("build.json"))
        let jsonSpec = try SupervisorAppBuildSpec.load(from: directory)
        XCTAssertEqual(jsonSpec.buildFrom, "alpine:3.20")
        XCTAssertEqual(jsonSpec.args, ["MODE": "prod", "DEBUG": "true", "STRIP": "false", "COUNT": "1"])
    }

    func testDefinitionWithoutImageUsesLocalBuildSpec() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("FROM alpine:3.20\n".utf8).write(to: directory.appendingPathComponent("Dockerfile"))

        let definition = try SupervisorAppDefinition(
            slug: "local_custom",
            configuration: ["version": "0.5.0", "arch": ["aarch64"]],
            sourceDirectory: directory
        )
        XCTAssertEqual(definition.image, "local/local_custom:0.5.0")
        XCTAssertNotNil(definition.build)
        XCTAssertEqual(definition.build?.forceRebuild, false)
        XCTAssertEqual(definition.rebuilding().build?.forceRebuild, true)
    }

    func testBuildOCILayoutInvokesDockerBuildxAndPodmanAndErrorsWhenUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = directory.appendingPathComponent("src", isDirectory: true)
        let layout = directory.appendingPathComponent("layout", isDirectory: true)
        try FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
        try Data("FROM alpine:3.20\n".utf8).write(to: context.appendingPathComponent("Dockerfile"))
        var spec = try SupervisorAppBuildSpec.load(from: context)
        spec.forceRebuild = true

        // Unavailable when no builder exists
        do {
            try await SupervisorAppImageBuilder.buildOCILayout(
                spec: spec, version: "1.0.0", imageReference: "local/test:1.0.0",
                into: layout, findExecutable: { _ in nil }
            )
            XCTFail("Expected builderUnavailable")
        } catch let error as SupervisorAppBuildError {
            XCTAssertEqual(error, .builderUnavailable)
        }

        // docker buildx path: buildx build + tar extract
        let dockerRecorder = RecordedCommands()
        try await SupervisorAppImageBuilder.buildOCILayout(
            spec: spec, version: "1.0.0", imageReference: "local/test:1.0.0",
            into: layout,
            findExecutable: { $0 == "docker" ? "/usr/local/bin/docker" : nil },
            runCommand: { executable, arguments, _ in
                await dockerRecorder.record(executable: executable, arguments: arguments)
                return (0, "")
            }
        )
        let dockerCalls = await dockerRecorder.calls
        XCTAssertEqual(dockerCalls.count, 2)
        XCTAssertEqual(dockerCalls[0].executable, "/usr/local/bin/docker")
        XCTAssertTrue(dockerCalls[0].arguments.contains("buildx"))
        XCTAssertTrue(dockerCalls[0].arguments.contains("--no-cache"))
        XCTAssertTrue(dockerCalls[0].arguments.contains("BUILD_ARCH=aarch64"))
        XCTAssertTrue(dockerCalls[0].arguments.contains("BUILD_VERSION=1.0.0"))
        XCTAssertEqual(dockerCalls[1].executable, "/usr/bin/tar")

        // podman path: podman build + podman save --format oci-dir
        let podmanRecorder = RecordedCommands()
        try await SupervisorAppImageBuilder.buildOCILayout(
            spec: spec, version: "1.0.0", imageReference: "local/test:1.0.0",
            into: layout,
            findExecutable: { $0 == "podman" ? "/opt/homebrew/bin/podman" : nil },
            runCommand: { executable, arguments, _ in
                await podmanRecorder.record(executable: executable, arguments: arguments)
                return (0, "")
            }
        )
        let podmanCalls = await podmanRecorder.calls
        XCTAssertEqual(podmanCalls.count, 2)
        XCTAssertEqual(podmanCalls[0].executable, "/opt/homebrew/bin/podman")
        XCTAssertEqual(podmanCalls[1].arguments.prefix(4), ["save", "--format", "oci-dir", "-o"])
    }
}
