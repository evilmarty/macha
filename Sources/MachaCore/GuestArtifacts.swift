import Containerization
import CryptoKit
import Foundation

enum ArtifactError: LocalizedError {
    case downloadStatus(Int)
    case badDigest
    case extraction(Int32)
    case invalidKernel

    var errorDescription: String? {
        switch self {
        case .downloadStatus(let code): "Kernel download returned HTTP \(code)."
        case .badDigest: "The downloaded kernel archive failed its SHA-256 verification."
        case .extraction(let status): "Kernel extraction failed with exit status \(status)."
        case .invalidKernel: "The extracted kernel is empty."
        }
    }
}

enum GuestArtifacts {
    static let kernelURL = URL(
        string:
            "https://github.com/kata-containers/kata-containers/releases/download/4.3.1/kata-static-4.3.1-arm64.tar.zst"
    )!
    static let kernelDigest = "2c5bf7cde334ad5307d482f45cceda496f91c9b6b96f5278c47f4f4eac1bbae6"
    static let kernelMember = "./opt/kata/share/kata-containers/vmlinux-6.18.56-208-debug"
    static let initReference = "ghcr.io/apple/containerization/vminit:0.60.1"

    static func kernel(in directory: URL) async throws -> Kernel {
        let destination = directory.appendingPathComponent("vmlinux-6.18.56-208-debug")
        if FileManager.default.fileExists(atPath: destination.path) {
            return Kernel(path: destination, platform: .linuxArm)
        }
        let (archive, response) = try await URLSession.shared.download(from: kernelURL)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ArtifactError.downloadStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation()
            digest.update(data: chunk)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == kernelDigest else { throw ArtifactError.badDigest }

        let temporary = directory.appendingPathComponent("kernel-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: temporary)
        let result: SubprocessResult
        do {
            result = try await SubprocessRunner.run(
                executable: "/usr/bin/tar",
                arguments: ["-xOf", archive.path, kernelMember],
                standardOutput: .fileHandle(output),
                standardError: .discard
            )
        } catch {
            try? output.close()
            throw error
        }
        try output.close()
        guard result.exitCode == 0 else { throw ArtifactError.extraction(result.exitCode) }
        let attrs = try FileManager.default.attributesOfItem(atPath: temporary.path)
        guard (attrs[.size] as? NSNumber)?.intValue ?? 0 > 0 else { throw ArtifactError.invalidKernel }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: destination)
        return Kernel(path: destination, platform: .linuxArm)
    }

    static func initFilesystem(store: ImageStore, directory: URL) async throws -> Mount {
        let destination = directory.appendingPathComponent("vminit-0.60.1.ext4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return .block(format: "ext4", source: destination.path, destination: "/", options: ["ro"])
        }
        let initImage = try await store.getInitImage(reference: initReference)
        let temporary = directory.appendingPathComponent("init-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try await initImage.initBlock(at: temporary, for: .linuxArm)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: destination)
        return .block(format: "ext4", source: destination.path, destination: "/", options: ["ro"])
    }
}
