import Darwin
import Foundation
import MachaCore

private func writeError(_ message: String) {
    let text = "Error: \(message)\n"
    FileHandle.standardError.write(Data(text.utf8))
}

let arguments = CommandLine.arguments
let launcherURL = Bundle.main.executableURL ?? URL(fileURLWithPath: arguments.first ?? "ha")

let resolution = SupervisorCLILauncher.resolve(
    arguments: arguments,
    environment: ProcessInfo.processInfo.environment,
    launcherExecutable: launcherURL,
    resolveSocket: {
        let dataDirectory = try SupervisorCLISocket.defaultDataDirectory()
        return try SupervisorCLISocket.resolve(in: dataDirectory)
    }
)

switch resolution {
case .failure(let message):
    writeError(message)
    exit(1)

case .exec(let executable, let environment):
    let argvStrings = [arguments.first ?? "ha"] + Array(arguments.dropFirst())
    let envStrings = environment.map { "\($0.key)=\($0.value)" }

    var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
    cArgs.append(nil)
    var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
    cEnv.append(nil)

    execve(executable.path, &cArgs, &cEnv)

    let errorText = String(cString: strerror(errno))
    for ptr in cArgs { free(ptr) }
    for ptr in cEnv { free(ptr) }
    writeError("Failed to launch \(executable.path): \(errorText)")
    exit(127)
}
