import Foundation

public enum OperatingMode: String, CaseIterable, Codable, Identifiable {
    case host
    case attach

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .host: return "Host"
        case .attach: return "Attach"
        }
    }
}

public enum Side: String, CaseIterable, Codable, Identifiable, Hashable {
    case left
    case right
    case up
    case down

    public var id: String { rawValue }

    public var label: String {
        rawValue.capitalized
    }

    public var arrowSymbol: String {
        switch self {
        case .left: return "←"
        case .right: return "→"
        case .up: return "↑"
        case .down: return "↓"
        }
    }

    public var systemImage: String {
        switch self {
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        }
    }
}

public enum ActiveTarget: String, CaseIterable, Codable, Identifiable, Hashable {
    case local
    case left
    case right
    case up
    case down

    public var id: String { rawValue }

    public var label: String {
        rawValue.capitalized
    }

    public var side: Side? {
        switch self {
        case .local: return nil
        case .left: return .left
        case .right: return .right
        case .up: return .up
        case .down: return .down
        }
    }
}

public enum RemotePointerMode: String, CaseIterable, Codable, Identifiable {
    case edgeToEdge = "edge_to_edge"
    case confine = "confine"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .edgeToEdge: return "Edge-to-Edge"
        case .confine: return "Confine"
        }
    }

    public var cliValue: String {
        switch self {
        case .edgeToEdge: return "edge-to-edge"
        case .confine: return "confine"
        }
    }
}

public enum ConnectionPath: String, Codable, Equatable {
    case direct
    case relay
    case unknown

    public var label: String {
        rawValue.capitalized
    }
}

public enum OverlayPosition: String, CaseIterable, Codable, Identifiable {
    case topRight = "top-right"
    case topLeft = "top-left"
    case bottomRight = "bottom-right"
    case bottomLeft = "bottom-left"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .topRight: return "Top Right"
        case .topLeft: return "Top Left"
        case .bottomRight: return "Bottom Right"
        case .bottomLeft: return "Bottom Left"
        }
    }
}

public enum IpcCommand: Encodable, Equatable {
    case switchTarget(ActiveTarget)
    case pointerMode(RemotePointerMode)
    case status
    case stop

    private enum CodingKeys: String, CodingKey {
        case cmd
        case target
        case mode
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .switchTarget(let target):
            try container.encode("switch", forKey: .cmd)
            try container.encode(target, forKey: .target)
        case .pointerMode(let mode):
            try container.encode("pointer_mode", forKey: .cmd)
            try container.encode(mode, forKey: .mode)
        case .status:
            try container.encode("status", forKey: .cmd)
        case .stop:
            try container.encode("stop", forKey: .cmd)
        }
    }
}

public struct StatusPayload: Codable, Equatable {
    public let endpointId: String
    public let active: ActiveTarget
    public let pointerMode: RemotePointerMode
    public let attached: [Side]
    public let paths: [String: ConnectionPath]
    public let capturedEvents: UInt64
    public let normalizedEvents: UInt64
    public let replayFailures: UInt64
    public let captureTapUserDisabled: UInt64
    public let recoveryEvents: UInt64
    public let capturedQueueFullMouseDropped: UInt64
    public let capturedQueueFullNonMouseDropped: UInt64
    public let writerQueueFullDropped: UInt64
    public let writerQueueFullForcedLocal: UInt64
    public let pointerLockActive: Bool
    public let pointerTapHealthy: Bool
    public let captureTapStopped: UInt64

    enum CodingKeys: String, CodingKey {
        case endpointId = "endpoint_id"
        case active
        case pointerMode = "pointer_mode"
        case attached
        case paths
        case capturedEvents = "captured_events"
        case normalizedEvents = "normalized_events"
        case replayFailures = "replay_failures"
        case captureTapUserDisabled = "capture_tap_user_disabled"
        case recoveryEvents = "recovery_events"
        case capturedQueueFullMouseDropped = "captured_queue_full_mouse_dropped"
        case capturedQueueFullNonMouseDropped = "captured_queue_full_non_mouse_dropped"
        case writerQueueFullDropped = "writer_queue_full_dropped"
        case writerQueueFullForcedLocal = "writer_queue_full_forced_local"
        case pointerLockActive = "pointer_lock_active"
        case pointerTapHealthy = "pointer_tap_healthy"
        case captureTapStopped = "capture_tap_stopped"
    }

    public func connectionPath(for side: Side) -> ConnectionPath {
        paths[side.rawValue] ?? .unknown
    }
}

public struct IpcResponse: Codable, Equatable {
    public let ok: Bool
    public let message: String
    public let status: StatusPayload?
}

public struct PersistedHostState: Codable, Equatable {
    public let schemaVersion: UInt8
    public let endpointId: String
    public let attachSecret: String
    public let detachKey: String
    public let remotePointerMode: RemotePointerMode?
    public let pasteKey: String?
    public let copyFileKey: String?
    public let upKey: String?
    public let downKey: String?
    public let leftKey: String?
    public let rightKey: String?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case endpointId = "endpoint_id"
        case attachSecret = "attach_secret"
        case detachKey = "detach_key"
        case remotePointerMode = "remote_pointer_mode"
        case pasteKey = "paste_key"
        case copyFileKey = "copy_file_key"
        case upKey = "up_key"
        case downKey = "down_key"
        case leftKey = "left_key"
        case rightKey = "right_key"
    }

    public func attachCommand(for side: Side) -> String {
        "meow attach \(endpointId) \(attachSecret) --side \(side.rawValue)"
    }
}

public struct AttachProfile: Codable, Equatable {
    public var hostId: String
    public var secret: String
    public var side: Side
    public var inputOverlay: Bool
    public var overlayPosition: OverlayPosition

    public init(
        hostId: String = "",
        secret: String = "",
        side: Side = .right,
        inputOverlay: Bool = false,
        overlayPosition: OverlayPosition = .topRight
    ) {
        self.hostId = hostId
        self.secret = secret
        self.side = side
        self.inputOverlay = inputOverlay
        self.overlayPosition = overlayPosition
    }

    public var isConfigured: Bool {
        !hostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var shortHostId: String {
        let trimmed = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 12 else { return trimmed }
        return "\(trimmed.prefix(6))…\(trimmed.suffix(6))"
    }
}

public enum AttachCommandParser {
    /// Parses a CLI command like `meow attach <host_id> <secret> --side right`
    /// or raw `<host_id> <secret>` tokens from clipboard text.
    public static func parse(_ raw: String) -> (hostId: String, secret: String, side: Side?)? {
        let tokens = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !tokens.isEmpty else { return nil }

        var positional: [String] = []
        var parsedSide: Side?
        var idx = 0

        // Skip leading `meow` and `attach` if present
        if idx < tokens.count && (tokens[idx] == "meow" || tokens[idx].hasSuffix("/meow")) {
            idx += 1
        }
        if idx < tokens.count && tokens[idx] == "attach" {
            idx += 1
        }

        while idx < tokens.count {
            let token = tokens[idx]
            if token == "--side" {
                if idx + 1 < tokens.count {
                    parsedSide = Side(rawValue: tokens[idx + 1].lowercased())
                    idx += 2
                    continue
                }
            } else if token.hasPrefix("--side=") {
                let value = String(token.dropFirst("--side=".count)).lowercased()
                parsedSide = Side(rawValue: value)
                idx += 1
                continue
            } else if token.hasPrefix("-") {
                // Skip other flags
                idx += 1
                continue
            }

            positional.append(token)
            idx += 1
        }

        guard positional.count >= 2 else { return nil }
        let hostId = positional[0]
        let secret = positional[1]
        guard !hostId.isEmpty, !secret.isEmpty else { return nil }
        return (hostId: hostId, secret: secret, side: parsedSide)
    }
}

public enum WindowTab: String, CaseIterable, Identifiable {
    case host
    case attach
    case permissions

    public var id: String { rawValue }
}
