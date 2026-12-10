import Foundation

struct CommandResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

enum CommandRunnerError: Error {
    case executableNotFound(String)
    case nonZeroExit(CommandResult)
    case commandFailed(tool: String, message: String)
    case timedOut(tool: String, seconds: TimeInterval)
}

extension CommandRunnerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .executableNotFound(let path):
            return "Executable not found: \(path)"
        case .nonZeroExit(let result):
            let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if stderr.isEmpty {
                return "Command failed with exit code \(result.status)"
            }
            return "Command failed with exit code \(result.status), stderr: \(stderr)"
        case .commandFailed(let tool, let message):
            return "\(tool) unavailable: \(message)"
        case .timedOut(let tool, let seconds):
            return "\(tool) timed out after \(Int(seconds))s and was terminated"
        }
    }
}

/// The single entry point for running external commands.
///
/// Hand-written `Process` + `Pipe` code that waits for the child to exit before
/// reading the pipes deadlocks as soon as the child prints more than the pipe
/// buffer holds (about 64KB on macOS): the child blocks on the full pipe while
/// the parent waits for its exit. `security find-certificate` on the system
/// roots keychain prints about 240KB, which is how the combined CA bundle once
/// ended up without any system roots.
///
/// Guarantees:
///  1. stdout and stderr are drained concurrently, so no output size can deadlock;
///  2. a run longer than `timeout` is terminated with SIGTERM, then SIGKILL;
///  3. the returned output is complete: EOF is reached before the process is reaped.
///
/// Run every external command through this type. Do not hand-write `Process` + `Pipe`.
struct CommandRunner {

    /// Runs the command and captures its output. A non-zero exit does not throw;
    /// the caller checks `result.status`.
    ///
    /// - Throws: `commandFailed` when the process cannot be started,
    ///   `timedOut` when it runs longer than `timeout`.
    @discardableResult
    static func capture(
        _ executable: String,
        _ arguments: [String] = [],
        timeout: TimeInterval = 30,
        environment: [String: String]? = nil
    ) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw CommandRunnerError.commandFailed(tool: executable, message: error.localizedDescription)
        }

        let outBox = PipeBox()
        let errBox = PipeBox()
        let readers = DispatchGroup()

        func drain(_ pipe: Pipe, into box: PipeBox) {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                // Blocks until EOF, i.e. until the child closes its write end.
                // This runs in parallel with the wait below, so the two cannot lock up.
                box.store(pipe.fileHandleForReading.readDataToEndOfFile())
                readers.leave()
            }
        }
        drain(outPipe, into: outBox)
        drain(errPipe, into: errBox)

        var timedOut = false
        if readers.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()                                  // SIGTERM
            if readers.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)         // last resort
                _ = readers.wait(timeout: .now() + 2)
            }
        }
        // Both pipes are at EOF by now, so this returns immediately.
        process.waitUntilExit()

        let result = CommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: outBox.data, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self)
        )

        if timedOut {
            throw CommandRunnerError.timedOut(tool: executable, seconds: timeout)
        }
        return result
    }

    /// Runs the command; a non-zero exit throws `nonZeroExit`.
    @discardableResult
    static func run(_ executable: String, _ arguments: [String] = [], timeout: TimeInterval = 30) throws -> CommandResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw CommandRunnerError.executableNotFound(executable)
        }
        let result = try capture(executable, arguments, timeout: timeout)
        if result.status != 0 {
            throw CommandRunnerError.nonZeroExit(result)
        }
        return result
    }

    /// Returns nil when the executable is missing, cannot be started or times out.
    /// A non-zero exit still returns the result.
    ///
    /// For call sites that only probe state (`launchctl print`, `lsof`, `security`):
    /// they do not care why a command failed, only whether there is a result.
    static func captureIfAvailable(
        _ executable: String,
        _ arguments: [String] = [],
        timeout: TimeInterval = 30
    ) -> CommandResult? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        return try? capture(executable, arguments, timeout: timeout)
    }
}

/// Collects pipe data across threads: the reader stores on a background queue,
/// the caller reads once the wait is over.
private final class PipeBox {
    private let lock = NSLock()
    private var storage = Data()

    func store(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
