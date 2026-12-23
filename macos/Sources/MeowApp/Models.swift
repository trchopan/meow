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
    public let relayAuthEnabled: Bool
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
        case relayAuthEnabled = "relay_auth_enabled"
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.endpointId = try container.decode(String.self, forKey: .endpointId)
        self.relayUrl = try container.decodeIfPresent(String.self, forKey: .relayUrl)
        self.relayAuthEnabled = try container.decodeIfPresent(Bool.self, forKey: .relayAuthEnabled) ?? false
        self.active = try container.decode(ActiveTarget.self, forKey: .active)
        self.pointerMode = try container.decode(RemotePointerMode.self, forKey: .pointerMode)
        self.attached = try container.decode([Side].self, forKey: .attached)
        self.paths = try container.decode([String: ConnectionPath].self, forKey: .paths)
        self.capturedEvents = try container.decode(UInt64.self, forKey: .capturedEvents)
        self.normalizedEvents = try container.decode(UInt64.self, forKey: .normalizedEvents)
        self.replayFailures = try container.decode(UInt64.self, forKey: .replayFailures)
        self.captureTapUserDisabled = try container.decode(UInt64.self, forKey: .captureTapUserDisabled)
        self.recoveryEvents = try container.decode(UInt64.self, forKey: .recoveryEvents)
        self.capturedQueueFullMouseDropped = try container.decode(UInt64.self, forKey: .capturedQueueFullMouseDropped)
        self.capturedQueueFullNonMouseDropped = try container.decode(UInt64.self, forKey: .capturedQueueFullNonMouseDropped)
        self.writerQueueFullDropped = try container.decode(UInt64.self, forKey: .writerQueueFullDropped)
        self.writerQueueFullForcedLocal = try container.decode(UInt64.self, forKey: .writerQueueFullForcedLocal)
        self.pointerLockActive = try container.decode(Bool.self, forKey: .pointerLockActive)
        self.pointerTapHealthy = try container.decode(Bool.self, forKey: .pointerTapHealthy)
        self.captureTapStopped = try container.decode(UInt64.self, forKey: .captureTapStopped)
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

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case endpointId = "endpoint_id"
        case attachSecret = "attach_secret"
    }

    public func attachCommand(for side: Side) -> String {
        MeowCliArguments.attachCommandString(
            endpointId: endpointId,
            secret: attachSecret,
            side: side
        )
    }
}

public struct RelayConfig: Codable, Equatable {
    public var url: String?
    public var token: String?

    public init(url: String? = nil, token: String? = nil) {
        self.url = url
        self.token = token
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.token = try container.decodeIfPresent(String.self, forKey: .token)
    }

    public var normalizedUrl: String? {
        RelayUrlValidator.normalizedOptional(url)
    }

    public var normalizedToken: String? {
        RelayTokenValidator.normalizedOptional(token)
    }
}

public struct HostConfig: Codable, Equatable {
    public var edgeZonePx: UInt32
    public var edgeDwellMs: UInt64
    public var pointerMode: RemotePointerMode
    public var detachKey: String
    public var pasteKey: String
    public var copyFileKey: String
    public var upKey: String
    public var downKey: String
    public var leftKey: String
    public var rightKey: String

    enum CodingKeys: String, CodingKey {
        case edgeZonePx = "edge_zone_px"
        case edgeDwellMs = "edge_dwell_ms"
        case pointerMode = "pointer_mode"
        case detachKey = "detach_key"
        case pasteKey = "paste_key"
        case copyFileKey = "copy_file_key"
        case upKey = "up_key"
        case downKey = "down_key"
        case leftKey = "left_key"
        case rightKey = "right_key"
    }

    public init(
        edgeZonePx: UInt32 = 12,
        edgeDwellMs: UInt64 = 150,
        pointerMode: RemotePointerMode = .edgeToEdge,
        detachKey: String = "ctrl+alt+cmd+u",
        pasteKey: String = "ctrl+alt+cmd+p",
        copyFileKey: String = "ctrl+alt+cmd+y",
        upKey: String = "ctrl+alt+cmd+k",
        downKey: String = "ctrl+alt+cmd+j",
        leftKey: String = "ctrl+alt+cmd+h",
        rightKey: String = "ctrl+alt+cmd+l"
    ) {
        self.edgeZonePx = edgeZonePx
        self.edgeDwellMs = edgeDwellMs
        self.pointerMode = pointerMode
        self.detachKey = detachKey
        self.pasteKey = pasteKey
        self.copyFileKey = copyFileKey
        self.upKey = upKey
        self.downKey = downKey
        self.leftKey = leftKey
        self.rightKey = rightKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.edgeZonePx = try container.decodeIfPresent(UInt32.self, forKey: .edgeZonePx) ?? 12
        self.edgeDwellMs = try container.decodeIfPresent(UInt64.self, forKey: .edgeDwellMs) ?? 150
        self.pointerMode = try container.decodeIfPresent(RemotePointerMode.self, forKey: .pointerMode) ?? .edgeToEdge
        self.detachKey = try container.decodeIfPresent(String.self, forKey: .detachKey) ?? "ctrl+alt+cmd+u"
        self.pasteKey = try container.decodeIfPresent(String.self, forKey: .pasteKey) ?? "ctrl+alt+cmd+p"
        self.copyFileKey = try container.decodeIfPresent(String.self, forKey: .copyFileKey) ?? "ctrl+alt+cmd+y"
        self.upKey = try container.decodeIfPresent(String.self, forKey: .upKey) ?? "ctrl+alt+cmd+k"
        self.downKey = try container.decodeIfPresent(String.self, forKey: .downKey) ?? "ctrl+alt+cmd+j"
        self.leftKey = try container.decodeIfPresent(String.self, forKey: .leftKey) ?? "ctrl+alt+cmd+h"
        self.rightKey = try container.decodeIfPresent(String.self, forKey: .rightKey) ?? "ctrl+alt+cmd+l"
    }
}

public struct AppConfig: Codable, Equatable {
    public var relay: RelayConfig
    public var host: HostConfig
    public var attach: AttachProfile

    public init(
        relay: RelayConfig = RelayConfig(),
        host: HostConfig = HostConfig(),
        attach: AttachProfile = AttachProfile()
    ) {
        self.relay = relay
        self.host = host
        self.attach = attach
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.relay = try container.decodeIfPresent(RelayConfig.self, forKey: .relay) ?? RelayConfig()
        self.host = try container.decodeIfPresent(HostConfig.self, forKey: .host) ?? HostConfig()
        self.attach = try container.decodeIfPresent(AttachProfile.self, forKey: .attach) ?? AttachProfile()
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

public enum RelayTokenValidator {
    public static func canonical(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func normalizedOptional(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = canonical(raw)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns a human-readable validation error (never echoing the token), or `nil` when valid.
    public static func validate(_ raw: String, relayUrl: String) -> String? {
        let trimmed = canonical(raw)
        guard !trimmed.isEmpty else { return nil }

        if RelayUrlValidator.normalizedOptional(relayUrl) == nil {
            return "Relay token requires a Custom Relay URL"
        }

        for scalar in trimmed.unicodeScalars {
            if !scalar.isASCII {
                return "Relay token must contain only printable ASCII characters"
            }
            let value = scalar.value
            if value <= 0x20 || value == 0x7F {
                return "Relay token must not contain whitespace or control characters"
            }
        }

        return nil
    }
}

public enum MeowCliArguments {
    public static func hostArguments() -> [String] {
        ["host"]
    }

    public static func attachArguments(profile: AttachProfile) -> [String] {
        [
            "attach",
            profile.hostId.trimmingCharacters(in: .whitespacesAndNewlines),
            profile.secret.trimmingCharacters(in: .whitespacesAndNewlines),
            "--side",
            profile.side.rawValue
        ]
    }

    public static func attachCommandString(
        endpointId: String,
        secret: String,
        side: Side
    ) -> String {
        "meow attach \(endpointId) \(secret) --side \(side.rawValue)"
    }
}

public struct AttachProfile: Codable, Equatable {
    public var hostId: String
    public var secret: String
    public var side: Side
    public var inputOverlay: Bool
    public var overlayPosition: OverlayPosition
    public var inputOverlayIdleMs: UInt64

    public init(
        hostId: String = "",
        secret: String = "",
        side: Side = .right,
        inputOverlay: Bool = false,
        overlayPosition: OverlayPosition = .topRight,
        inputOverlayIdleMs: UInt64 = 1500
    ) {
        self.hostId = hostId
        self.secret = secret
        self.side = side
        self.inputOverlay = inputOverlay
        self.overlayPosition = overlayPosition
        self.inputOverlayIdleMs = inputOverlayIdleMs
    }

    enum CodingKeys: String, CodingKey {
        case hostId = "host_id"
        case secret
        case side
        case inputOverlay = "input_overlay"
        case overlayPosition = "input_overlay_position"
        case inputOverlayIdleMs = "input_overlay_idle_ms"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hostId = try container.decodeIfPresent(String.self, forKey: .hostId) ?? ""
        self.secret = try container.decodeIfPresent(String.self, forKey: .secret) ?? ""
        self.side = try container.decodeIfPresent(Side.self, forKey: .side) ?? .right
        self.inputOverlay = try container.decodeIfPresent(Bool.self, forKey: .inputOverlay) ?? false
        self.overlayPosition = try container.decodeIfPresent(OverlayPosition.self, forKey: .overlayPosition) ?? .topRight
        self.inputOverlayIdleMs = try container.decodeIfPresent(UInt64.self, forKey: .inputOverlayIdleMs) ?? 1500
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
