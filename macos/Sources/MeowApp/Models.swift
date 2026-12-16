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
    public let relayUrl: String?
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
        case relayUrl = "relay_url"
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

    public func attachCommand(for side: Side, relayUrl: String? = nil) -> String {
        MeowCliArguments.attachCommandString(
            endpointId: endpointId,
            secret: attachSecret,
            side: side,
            relayUrl: relayUrl
        )
    }
}

public enum RelayUrlValidator {
    public static func canonical(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if validate(trimmed) == nil {
            return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        }
        return trimmed
    }

    public static func normalizedOptional(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = canonical(raw)
        return value.isEmpty ? nil : value
    }

    public static func validate(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return nil
        }

        let lower = trimmed.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://") else {
            return "Relay URL must start with https:// or http://"
        }

        if trimmed.contains("?") || trimmed.contains("#") {
            return "Relay URL must not include a query string or fragment"
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty else {
            return "Enter a valid relay URL such as https://relay.example.com"
        }

        if components.user != nil || components.password != nil {
            return "Relay URL must not include credentials"
        }

        if !components.path.isEmpty && components.path != "/" {
            return "Relay URL must not include a path; use the base origin (e.g. https://relay.example.com)"
        }

        return nil
    }

    public static func displayHost(_ raw: String) -> String {
        let trimmed = canonical(raw)
        guard let components = URLComponents(string: trimmed),
              let host = components.host,
              !host.isEmpty else {
            return trimmed
        }
        if let port = components.port {
            return "\(host):\(port)"
        }
        return host
    }
}

public enum MeowCliArguments {
    public static func hostArguments(relayUrl: String) -> [String] {
        var args = ["host"]
        if let normalized = RelayUrlValidator.normalizedOptional(relayUrl) {
            args.append("--relay-url")
            args.append(normalized)
        }
        return args
    }

    public static func attachArguments(profile: AttachProfile) -> [String] {
        var args = [
            "attach",
            profile.hostId.trimmingCharacters(in: .whitespacesAndNewlines),
            profile.secret.trimmingCharacters(in: .whitespacesAndNewlines),
            "--side",
            profile.side.rawValue
        ]
        if let relayUrl = profile.normalizedRelayUrl {
            args.append("--relay-url")
            args.append(relayUrl)
        }
        if profile.inputOverlay {
            args.append("--input-overlay")
            args.append("--input-overlay-position")
            args.append(profile.overlayPosition.rawValue)
        }
        return args
    }

    public static func attachCommandString(
        endpointId: String,
        secret: String,
        side: Side,
        relayUrl: String? = nil
    ) -> String {
        var command = "meow attach \(endpointId) \(secret) --side \(side.rawValue)"
        if let normalized = RelayUrlValidator.normalizedOptional(relayUrl) {
            command += " --relay-url \(normalized)"
        }
        return command
    }
}

public struct AttachProfile: Codable, Equatable {
    public var hostId: String
    public var secret: String
    public var side: Side
    public var inputOverlay: Bool
    public var overlayPosition: OverlayPosition
    public var relayUrl: String

    public init(
        hostId: String = "",
        secret: String = "",
        side: Side = .right,
        inputOverlay: Bool = false,
        overlayPosition: OverlayPosition = .topRight,
        relayUrl: String = ""
    ) {
        self.hostId = hostId
        self.secret = secret
        self.side = side
        self.inputOverlay = inputOverlay
        self.overlayPosition = overlayPosition
        self.relayUrl = relayUrl
    }

    enum CodingKeys: String, CodingKey {
        case hostId
        case secret
        case side
        case inputOverlay
        case overlayPosition
        case relayUrl
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hostId = try container.decodeIfPresent(String.self, forKey: .hostId) ?? ""
        self.secret = try container.decodeIfPresent(String.self, forKey: .secret) ?? ""
        self.side = try container.decodeIfPresent(Side.self, forKey: .side) ?? .right
        self.inputOverlay = try container.decodeIfPresent(Bool.self, forKey: .inputOverlay) ?? false
        self.overlayPosition = try container.decodeIfPresent(OverlayPosition.self, forKey: .overlayPosition) ?? .topRight
        self.relayUrl = try container.decodeIfPresent(String.self, forKey: .relayUrl) ?? ""
    }

    public var normalizedRelayUrl: String? {
        RelayUrlValidator.normalizedOptional(relayUrl)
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

public struct ParsedAttachCommand: Equatable {
    public let hostId: String
    public let secret: String
    public let side: Side?
    public let relayUrl: String?
    public let isFullCommand: Bool
}

public enum AttachCommandParser {
    private static let skippedValueFlags: Set<String> = [
        "--input-overlay-position",
        "--input-overlay-idle-ms",
        "--probe-duration-secs",
        "--test-drop-sequence"
    ]

    /// Parses a CLI command like `meow attach <host_id> <secret> --side right [--relay-url https://...]`
    /// or raw `<host_id> <secret>` tokens from clipboard text.
    public static func parse(_ raw: String) -> ParsedAttachCommand? {
        let tokens = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !tokens.isEmpty else { return nil }

        var positional: [String] = []
        var parsedSide: Side?
        var parsedRelayUrl: String?
        var isFullCommand = false
        var idx = 0

        // Skip leading `meow` and `attach` if present
        if idx < tokens.count && (tokens[idx] == "meow" || tokens[idx].hasSuffix("/meow")) {
            isFullCommand = true
            idx += 1
        }
        if idx < tokens.count && tokens[idx] == "attach" {
            isFullCommand = true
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
            } else if token == "--relay-url" {
                if idx + 1 < tokens.count {
                    parsedRelayUrl = stripQuotes(tokens[idx + 1])
                    idx += 2
                    continue
                }
            } else if token.hasPrefix("--relay-url=") {
                let value = String(token.dropFirst("--relay-url=".count))
                parsedRelayUrl = stripQuotes(value)
                idx += 1
                continue
            } else if skippedValueFlags.contains(token) {
                idx += (idx + 1 < tokens.count) ? 2 : 1
                continue
            } else if token.hasPrefix("-") {
                // Skip other boolean or `--flag=value` flags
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
        return ParsedAttachCommand(
            hostId: hostId,
            secret: secret,
            side: parsedSide,
            relayUrl: parsedRelayUrl,
            isFullCommand: isFullCommand
        )
    }

    private static func stripQuotes(_ value: String) -> String {
        if value.count >= 2,
           (value.hasPrefix("'") && value.hasSuffix("'"))
            || (value.hasPrefix("\"") && value.hasSuffix("\"")) {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}

public enum WindowTab: String, CaseIterable, Identifiable {
    case host
    case attach
    case permissions

    public var id: String { rawValue }
}
