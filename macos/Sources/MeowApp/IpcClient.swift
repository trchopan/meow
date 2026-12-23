import Darwin
import Foundation

public enum IpcError: LocalizedError {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case connectionFailed(String, Int32)
    case writeFailed(Int32)
    case readFailed(Int32)
    case serverError(String)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "Socket path exceeds maximum Unix socket length: \(path)"
        case .socketCreationFailed(let code):
            return "Failed to create Unix socket (errno \(code))"
        case .connectionFailed(let path, let code):
            return "Host daemon is not running (\(path), errno \(code))"
        case .writeFailed(let code):
            return "Failed to write IPC request (errno \(code))"
        case .readFailed(let code):
            return "Failed to read IPC response (errno \(code))"
        case .serverError(let message):
            return message
        }
    }
}

public enum MeowPaths {
    public static func stateDirectory() -> URL {
        if let custom = ProcessInfo.processInfo.environment["MEOW_STATE_DIR"],
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("meow", isDirectory: true)
    }

    public static func socketURL() -> URL {
        stateDirectory().appendingPathComponent("meow.sock", isDirectory: false)
    }

    public static func hostStateURL() -> URL {
        stateDirectory().appendingPathComponent("host_state.json", isDirectory: false)
    }

    public static func configURL() -> URL {
        stateDirectory().appendingPathComponent("config.json", isDirectory: false)
    }

    public static func loadPersistedHostState() -> PersistedHostState? {
        let url = hostStateURL()
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PersistedHostState.self, from: data)
    }

    public static func loadConfig() -> AppConfig {
        loadConfig(at: configURL())
    }

    public static func loadConfig(at url: URL) -> AppConfig {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        return decoded
    }

    public static func saveConfig(_ config: AppConfig) throws {
        try saveConfig(config, to: configURL())
    }

    public static func saveConfig(_ config: AppConfig, to url: URL) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)

        let tempURL = parent.appendingPathComponent(".\(url.lastPathComponent).tmp-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create temporary config file (errno \(errno))"]
            )
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(errno),
                            userInfo: [NSLocalizedDescriptionKey: "Failed to write config file (errno \(errno))"]
                        )
                    }
                    offset += written
                }
            }
            _ = Darwin.fsync(fd)
            Darwin.close(fd)
            if Darwin.rename(tempURL.path, url.path) != 0 {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(errno),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to replace config file (errno \(errno))"]
                )
            }
        } catch {
            Darwin.close(fd)
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }
}

public enum IpcClient {
    public static func send(_ command: IpcCommand, socketPath: String? = nil) throws -> IpcResponse {
        let resolvedPath = socketPath ?? MeowPaths.socketURL().path
        let requestData = try JSONEncoder().encode(command)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IpcError.socketCreationFailed(errno)
        }
        defer {
            Darwin.close(fd)
        }

        // Prevent SIGPIPE on broken socket writes
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        // Set 1.5s read/write timeout so UI polling never hangs
        var timeout = timeval(tv_sec: 1, tv_usec: 500_000)
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = resolvedPath.utf8CString
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxPathLen else {
            throw IpcError.socketPathTooLong(resolvedPath)
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            pathBytes.withUnsafeBytes { srcBuffer in
                if let dst = rawBuffer.baseAddress, let src = srcBuffer.baseAddress {
                    memcpy(dst, src, srcBuffer.count)
                }
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            throw IpcError.connectionFailed(resolvedPath, errno)
        }

        try requestData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < rawBuffer.count {
                let sent = Darwin.write(fd, base.advanced(by: totalSent), rawBuffer.count - totalSent)
                if sent < 0 {
                    throw IpcError.writeFailed(errno)
                }
                totalSent += sent
            }
        }

        _ = Darwin.shutdown(fd, SHUT_WR)

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let readCount = Darwin.read(fd, &buffer, buffer.count)
            if readCount > 0 {
                responseData.append(buffer, count: readCount)
            } else if readCount == 0 {
                break
            } else {
                if errno == EINTR {
                    continue
                }
                throw IpcError.readFailed(errno)
            }
        }

        let response = try JSONDecoder().decode(IpcResponse.self, from: responseData)
        return response
    }
}
