import Foundation

public final class ProcessController {
    private var childProcess: Process?
    private let lock = NSLock()
    public var onLogLine: (@Sendable (String) -> Void)?
    public var onProcessExit: (@Sendable (Int32) -> Void)?

    public init() {}

    /// Locates the `meow` CLI executable embedded in the `.app` bundle or local build directory.
    public static func resolveMeowExecutable() -> URL? {
        let fileManager = FileManager.default

        // 1. Explicit override via environment variable
        if let envPath = ProcessInfo.processInfo.environment["MEOW_BIN"],
           fileManager.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }

        // 2. Inside Meow.app/Contents/MacOS/meow (sibling to MeowApp executable)
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL.deletingLastPathComponent().appendingPathComponent("meow")
            if fileManager.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }

        // 3. Auxiliary executable lookup on Bundle.main
        if let auxURL = Bundle.main.url(forAuxiliaryExecutable: "meow"),
           fileManager.isExecutableFile(atPath: auxURL.path) {
            return auxURL
        }

        // 4. Local workspace target/release/meow or target/debug/meow when running via `swift run`
        let cwd = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        let candidateRoots = [cwd, cwd.deletingLastPathComponent()]
        for root in candidateRoots {
            for profile in ["release", "debug"] {
                let candidate = root
                    .appendingPathComponent("target", isDirectory: true)
                    .appendingPathComponent(profile, isDirectory: true)
                    .appendingPathComponent("meow", isDirectory: false)
                if fileManager.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }

        return nil
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return childProcess?.isRunning ?? false
    }

    public func startLongRunning(arguments: [String]) throws {
        stopRunningProcess()

        guard let executableURL = Self.resolveMeowExecutable() else {
            throw NSError(
                domain: "MeowApp.ProcessController",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Could not find bundled `meow` binary. Build with `make app` first."
                ]
            )
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let logCallback = onLogLine
        let exitCallback = onProcessExit

        let stdoutReader = ManagedPipeReader(handle: stdoutPipe.fileHandleForReading)
        let stderrReader = ManagedPipeReader(handle: stderrPipe.fileHandleForReading)
        stdoutReader.start(callback: logCallback)
        stderrReader.start(callback: logCallback)

        process.terminationHandler = { [weak self] terminated in
            stdoutReader.close()
            stderrReader.close()
            self?.lock.lock()
            if self?.childProcess === terminated {
                self?.childProcess = nil
            }
            self?.lock.unlock()
            exitCallback?(terminated.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            stdoutReader.close()
            stderrReader.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw error
        }

        // Close parent's write ends immediately so EOF is delivered as soon as the child closes them.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        lock.lock()
        childProcess = process
        lock.unlock()
    }

    public func stopRunningProcess() {
        lock.lock()
        let process = childProcess
        childProcess = nil
        lock.unlock()

        guard let process, process.isRunning else { return }
        process.interrupt()

        let deadline = Date().addingTimeInterval(0.6)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
        }
    }

    public static func runOneShot(arguments: [String]) throws -> String {
        guard let executableURL = resolveMeowExecutable() else {
            throw NSError(
                domain: "MeowApp.ProcessController",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Could not find bundled `meow` binary. Build with `make app` first."
                ]
            )
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            throw error
        }

        try? pipe.fileHandleForWriting.close()
        defer { try? pipe.fileHandleForReading.close() }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if process.terminationStatus != 0 {
            throw NSError(
                domain: "MeowApp.ProcessController",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: output.isEmpty
                        ? "Command `meow \(arguments.joined(separator: " "))` failed (exit \(process.terminationStatus))"
                        : output
                ]
            )
        }

        return output
    }

    private final class ManagedPipeReader: @unchecked Sendable {
        private let handle: FileHandle
        private let lock = NSLock()
        private var isClosed = false

        init(handle: FileHandle) {
            self.handle = handle
        }

        func start(callback: (@Sendable (String) -> Void)?) {
            handle.readabilityHandler = { [weak self] fileHandle in
                guard let self else {
                    fileHandle.readabilityHandler = nil
                    try? fileHandle.close()
                    return
                }

                let data: Data
                self.lock.lock()
                if self.isClosed {
                    fileHandle.readabilityHandler = nil
                    self.lock.unlock()
                    return
                }
                data = fileHandle.availableData
                if data.isEmpty {
                    self.isClosed = true
                    fileHandle.readabilityHandler = nil
                    try? fileHandle.close()
                    self.lock.unlock()
                    return
                }
                self.lock.unlock()

                guard let callback, let chunk = String(data: data, encoding: .utf8) else {
                    return
                }
                let lines = chunk.components(separatedBy: .newlines)
                for line in lines {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        callback(trimmed)
                    }
                }
            }
        }

        func close() {
            lock.lock()
            guard !isClosed else {
                lock.unlock()
                return
            }
            isClosed = true
            handle.readabilityHandler = nil
            try? handle.close()
            lock.unlock()
        }
    }
}
