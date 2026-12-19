import Containerization
import Foundation
import Yams

enum SupervisorAppBuildError: LocalizedError, Equatable {
    case missingDockerfile
    case invalidBuildConfig(String)
    case builderUnavailable
    case buildFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingDockerfile:
            "The app does not provide a pre-built image or a Dockerfile."
        case .invalidBuildConfig(let field):
            "The app has invalid build configuration (\(field))."
        case .builderUnavailable:
            "Building apps from source requires docker, podman, or container to be installed."
        case .buildFailed(let detail):
            "App image build failed: \(detail)"
        }
    }
}

struct SupervisorAppBuildSpec: Equatable, Sendable {
    let context: URL
    let buildFrom: String?
    let args: [String: String]
    let labels: [String: String]
    var forceRebuild: Bool = false

    static func load(from directory: URL) throws -> SupervisorAppBuildSpec {
        let dockerfile = directory.appendingPathComponent("Dockerfile")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dockerfile.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw SupervisorAppBuildError.missingDockerfile
        }

        let configFiles = ["build.yaml", "build.yml", "build.json"]
        guard let configURL = configFiles
            .map({ directory.appendingPathComponent($0) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return SupervisorAppBuildSpec(context: directory, buildFrom: nil, args: [:], labels: [:])
        }

        let parsed: [String: Any]
        if configURL.pathExtension.lowercased() == "json" {
            let data = try Data(contentsOf: configURL)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SupervisorAppBuildError.invalidBuildConfig("root")
            }
            parsed = object
        } else {
            let text = try String(contentsOf: configURL, encoding: .utf8)
            let loaded = try Yams.load(yaml: text)
            if loaded == nil {
                parsed = [:]
            } else if let object = loaded as? [String: Any] {
                parsed = object
            } else {
                throw SupervisorAppBuildError.invalidBuildConfig("root")
            }
        }

        let buildFrom: String?
        if let rawFrom = parsed["build_from"] {
            if let single = rawFrom as? String, !single.isEmpty {
                buildFrom = single
            } else if let byArch = rawFrom as? [String: Any] {
                guard let arm64 = byArch["aarch64"] as? String, !arm64.isEmpty else {
                    throw SupervisorAppBuildError.invalidBuildConfig("build_from")
                }
                buildFrom = arm64
            } else {
                throw SupervisorAppBuildError.invalidBuildConfig("build_from")
            }
        } else {
            buildFrom = nil
        }

        var args: [String: String] = [:]
        if let rawArgs = parsed["args"] {
            guard let map = rawArgs as? [String: Any] else {
                throw SupervisorAppBuildError.invalidBuildConfig("args")
            }
            for (key, value) in map {
                guard !key.isEmpty else { throw SupervisorAppBuildError.invalidBuildConfig("args") }
                if let text = value as? String {
                    args[key] = text
                } else if let number = value as? NSNumber {
                    args[key] = number.stringValue
                } else {
                    throw SupervisorAppBuildError.invalidBuildConfig("args")
                }
            }
        }

        var labels: [String: String] = [:]
        if let rawLabels = parsed["labels"] {
            guard let map = rawLabels as? [String: String] else {
                throw SupervisorAppBuildError.invalidBuildConfig("labels")
            }
            labels = map
        }

        return SupervisorAppBuildSpec(context: directory, buildFrom: buildFrom, args: args, labels: labels)
    }

    func buildArguments(version: String) -> [(String, String)] {
        var combined = args
        combined["BUILD_ARCH"] = "aarch64"
        combined["BUILD_VERSION"] = version
        if let buildFrom {
            combined["BUILD_FROM"] = buildFrom
        }
        return combined.sorted { $0.key < $1.key }
    }
}

enum SupervisorAppImageBuilder {
    enum Backend: String, Equatable, Sendable {
        case dockerBuildx
        case podman
        case container
    }

    typealias CommandRunner = @Sendable (_ executable: String, _ arguments: [String], _ currentDirectory: URL?) async throws -> (exitCode: Int32, stderr: String)
    typealias ExecutableFinder = @Sendable (_ name: String) -> String?

    static func detectBackend(findExecutable: ExecutableFinder = defaultFindExecutable) -> (backend: Backend, executable: String)? {
        if let path = findExecutable("docker") { return (.dockerBuildx, path) }
        if let path = findExecutable("podman") { return (.podman, path) }
        if let path = findExecutable("container") { return (.container, path) }
        return nil
    }

    static func buildCommandArguments(backend: Backend, spec: SupervisorAppBuildSpec,
                                      version: String, imageReference: String,
                                      tarPath: URL) -> [String] {
        var arguments: [String]
        switch backend {
        case .dockerBuildx:
            arguments = ["buildx", "build", "--platform", "linux/arm64",
                         "--output", "type=oci,dest=\(tarPath.path)"]
        case .podman:
            arguments = ["build", "--platform", "linux/arm64", "-t", imageReference]
        case .container:
            arguments = ["build", "--arch", "arm64", "-t", imageReference]
        }
        if spec.forceRebuild {
            arguments.append("--no-cache")
        }
        for (key, value) in spec.buildArguments(version: version) {
            arguments += ["--build-arg", "\(key)=\(value)"]
        }
        for (key, value) in spec.labels.sorted(by: { $0.key < $1.key }) {
            arguments += ["--label", "\(key)=\(value)"]
        }
        arguments.append(spec.context.path)
        return arguments
    }

    static func buildOCILayout(spec: SupervisorAppBuildSpec, version: String,
                               imageReference: String, into layoutDirectory: URL,
                               findExecutable: ExecutableFinder = defaultFindExecutable,
                               runCommand: CommandRunner = defaultRunCommand) async throws {
        guard let detected = detectBackend(findExecutable: findExecutable) else {
            throw SupervisorAppBuildError.builderUnavailable
        }
        try FileManager.default.createDirectory(at: layoutDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let tarPath = layoutDirectory.deletingLastPathComponent()
            .appendingPathComponent("image-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: tarPath) }

        let buildArgs = buildCommandArguments(
            backend: detected.backend, spec: spec, version: version,
            imageReference: imageReference, tarPath: tarPath
        )
        let buildResult = try await runCommand(detected.executable, buildArgs, spec.context)
        guard buildResult.exitCode == 0 else {
            throw SupervisorAppBuildError.buildFailed(
                buildResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        switch detected.backend {
        case .dockerBuildx:
            let extract = try await runCommand("/usr/bin/tar", ["-xf", tarPath.path, "-C", layoutDirectory.path], nil)
            guard extract.exitCode == 0 else {
                throw SupervisorAppBuildError.buildFailed(
                    extract.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        case .podman:
            let save = try await runCommand(
                detected.executable,
                ["save", "--format", "oci-dir", "-o", layoutDirectory.path, imageReference],
                nil
            )
            guard save.exitCode == 0 else {
                throw SupervisorAppBuildError.buildFailed(
                    save.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        case .container:
            let save = try await runCommand(
                detected.executable,
                ["image", "save", "-o", tarPath.path, imageReference],
                nil
            )
            guard save.exitCode == 0 else {
                throw SupervisorAppBuildError.buildFailed(
                    save.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            let extract = try await runCommand("/usr/bin/tar", ["-xf", tarPath.path, "-C", layoutDirectory.path], nil)
            guard extract.exitCode == 0 else {
                throw SupervisorAppBuildError.buildFailed(
                    extract.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
    }

    static func build(_ definition: SupervisorAppDefinition, into store: ImageStore,
                      findExecutable: ExecutableFinder = defaultFindExecutable,
                      runCommand: CommandRunner = defaultRunCommand) async throws -> Image {
        guard let spec = definition.build else {
            throw SupervisorAppBuildError.missingDockerfile
        }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("macha-build-\(UUID().uuidString)", isDirectory: true)
        let layout = staging.appendingPathComponent("oci-layout", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try await buildOCILayout(
            spec: spec, version: definition.version, imageReference: definition.image,
            into: layout, findExecutable: findExecutable, runCommand: runCommand
        )
        return try await store.load(from: layout, as: definition.image, platform: .current)
    }

    static func defaultFindExecutable(_ name: String) -> String? {
        let searchPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init) +
            ["/usr/local/bin", "/opt/homebrew/bin", "/usr/bin"]
        for dir in searchPaths where !dir.isEmpty {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    static func defaultRunCommand(_ executable: String, _ arguments: [String], _ currentDirectory: URL?) async throws -> (exitCode: Int32, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = currentDirectory
            let stderrPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderrPipe
            process.terminationHandler = { proc in
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let stderr = String(decoding: data, as: UTF8.self)
                continuation.resume(returning: (proc.terminationStatus, stderr))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
