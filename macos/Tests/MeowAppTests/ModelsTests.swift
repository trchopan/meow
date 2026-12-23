import Combine
import Darwin
import Foundation
import XCTest
@testable import MeowApp

final class ModelsTests: XCTestCase {
    func testIpcCommandEncodingMatchesRustTaggedEnum() throws {
        let encoder = JSONEncoder()

        let statusJson = try JSONSerialization.jsonObject(
            with: encoder.encode(IpcCommand.status)
        ) as? [String: String]
        XCTAssertEqual(statusJson, ["cmd": "status"])

        let stopJson = try JSONSerialization.jsonObject(
            with: encoder.encode(IpcCommand.stop)
        ) as? [String: String]
        XCTAssertEqual(stopJson, ["cmd": "stop"])

        let switchJson = try JSONSerialization.jsonObject(
            with: encoder.encode(IpcCommand.switchTarget(.right))
        ) as? [String: String]
        XCTAssertEqual(switchJson, ["cmd": "switch", "target": "right"])

        let modeJson = try JSONSerialization.jsonObject(
            with: encoder.encode(IpcCommand.pointerMode(.edgeToEdge))
        ) as? [String: String]
        XCTAssertEqual(modeJson, ["cmd": "pointer_mode", "mode": "edge_to_edge"])
    }

    func testStatusPayloadDecodingMatchesRustSchema() throws {
        let rawJson = """
        {
            "ok": true,
            "message": "host daemon is running",
            "status": {
                "endpoint_id": "abc123endpoint",
                "active": "right",
                "pointer_mode": "confine",
                "attached": ["left", "right"],
                "paths": {
                    "left": "relay",
                    "right": "direct"
                },
                "captured_events": 10,
                "normalized_events": 20,
                "replay_failures": 0,
                "capture_tap_user_disabled": 0,
                "recovery_events": 1,
                "captured_queue_full_mouse_dropped": 2,
                "captured_queue_full_non_mouse_dropped": 0,
                "writer_queue_full_dropped": 0,
                "writer_queue_full_forced_local": 0,
                "pointer_lock_active": true,
                "pointer_tap_healthy": true,
                "capture_tap_stopped": 0
            }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(IpcResponse.self, from: rawJson)
        XCTAssertTrue(decoded.ok)
        let status = try XCTUnwrap(decoded.status)
        XCTAssertEqual(status.endpointId, "abc123endpoint")
        XCTAssertNil(status.relayUrl)
        XCTAssertEqual(status.active, .right)
        XCTAssertEqual(status.pointerMode, .confine)
        XCTAssertEqual(status.attached, [.left, .right])
        XCTAssertEqual(status.connectionPath(for: .left), .relay)
        XCTAssertEqual(status.connectionPath(for: .right), .direct)
        XCTAssertEqual(status.connectionPath(for: .up), .unknown)
        XCTAssertTrue(status.pointerLockActive)
        XCTAssertTrue(status.pointerTapHealthy)
    }

    func testPersistedHostStateDecoding() throws {
        let rawJson = """
        {
            "schema_version": 1,
            "endpoint_id": "host-endpoint-id",
            "attach_secret": "super-secret-token",
            "detach_key": "ctrl+alt+cmd+l"
        }
        """.data(using: .utf8)!

        let state = try JSONDecoder().decode(PersistedHostState.self, from: rawJson)
        XCTAssertEqual(state.endpointId, "host-endpoint-id")
        XCTAssertEqual(state.attachSecret, "super-secret-token")
        XCTAssertEqual(
            state.attachCommand(for: .left),
            "meow attach host-endpoint-id super-secret-token --side left"
        )
    }

    func testStatusPayloadDecodesCustomRelayUrlWhenPresent() throws {
        let rawJson = """
        {
            "ok": true,
            "message": "host daemon is running",
            "status": {
                "endpoint_id": "abc123endpoint",
                "relay_url": "https://aps1-1.relay.n0.iroh.link",
                "active": "local",
                "pointer_mode": "edge_to_edge",
                "attached": [],
                "paths": {},
                "captured_events": 0,
                "normalized_events": 0,
                "replay_failures": 0,
                "capture_tap_user_disabled": 0,
                "recovery_events": 0,
                "captured_queue_full_mouse_dropped": 0,
                "captured_queue_full_non_mouse_dropped": 0,
                "writer_queue_full_dropped": 0,
                "writer_queue_full_forced_local": 0,
                "pointer_lock_active": false,
                "pointer_tap_healthy": true,
                "capture_tap_stopped": 0
            }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(IpcResponse.self, from: rawJson)
        XCTAssertEqual(decoded.status?.relayUrl, "https://aps1-1.relay.n0.iroh.link")
    }

    func testAppConfigDefaultsAndRoundTripsWithRestrictivePermissions() throws {
        let minimalJson = """
        {
            "relay": {
                "url": "https://relay.example.com",
                "token": "secret-tok"
            },
            "host": {
                "pointer_mode": "confine"
            },
            "attach": {
                "host_id": "host-1",
                "secret": "sec-1",
                "side": "left"
            }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(AppConfig.self, from: minimalJson)
        XCTAssertEqual(decoded.relay.url, "https://relay.example.com")
        XCTAssertEqual(decoded.relay.token, "secret-tok")
        XCTAssertEqual(decoded.host.pointerMode, .confine)
        XCTAssertEqual(decoded.host.edgeZonePx, 12)
        XCTAssertEqual(decoded.host.detachKey, "ctrl+alt+cmd+u")
        XCTAssertEqual(decoded.attach.hostId, "host-1")
        XCTAssertEqual(decoded.attach.secret, "sec-1")
        XCTAssertEqual(decoded.attach.side, .left)
        XCTAssertEqual(decoded.attach.overlayPosition, .topRight)
        XCTAssertEqual(decoded.attach.inputOverlayIdleMs, 1500)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meow-config-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let configURL = tempDir.appendingPathComponent("config.json")

        try MeowPaths.saveConfig(decoded, to: configURL)
        let reloaded = MeowPaths.loadConfig(at: configURL)
        XCTAssertEqual(reloaded, decoded)

        let attrs = try FileManager.default.attributesOfItem(atPath: configURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
    }

    func testRelayUrlValidatorAcceptsValidAndRejectsInvalidUrls() {
        XCTAssertNil(RelayUrlValidator.validate(""))
        XCTAssertNil(RelayUrlValidator.validate("   "))
        XCTAssertNil(RelayUrlValidator.validate("https://relay.example.com"))
        XCTAssertNil(RelayUrlValidator.validate("https://relay.example.com:8443/"))
        XCTAssertNil(RelayUrlValidator.validate("http://127.0.0.1:3340"))
        XCTAssertNil(RelayUrlValidator.validate("https://aps1-1.relay.n0.iroh.link"))
        XCTAssertNil(RelayUrlValidator.validate("https://aps1-1.relay.n0.iroh.link."))

        XCTAssertEqual(
            RelayUrlValidator.canonical("  https://relay.example.com/  "),
            "https://relay.example.com"
        )
        XCTAssertEqual(
            RelayUrlValidator.canonical("https://aps1-1.relay.n0.iroh.link."),
            "https://aps1-1.relay.n0.iroh.link."
        )
        XCTAssertEqual(
            RelayUrlValidator.displayHost("https://relay.example.com:8443"),
            "relay.example.com:8443"
        )

        for invalid in [
            "relay.example.com",
            "wss://relay.example.com",
            "ftp://relay.example.com",
            "https://",
            "https://user:pass@relay.example.com",
            "https://relay.example.com/relay",
            "https://relay.example.com?a=1",
            "https://relay.example.com#frag"
        ] {
            XCTAssertNotNil(
                RelayUrlValidator.validate(invalid),
                "Expected invalid relay URL to fail validation: \(invalid)"
            )
        }
    }

    func testCliArgumentBuildersUseSharedConfigFile() {
        XCTAssertEqual(MeowCliArguments.hostArguments(), ["host"])

        let profile = AttachProfile(
            hostId: "host1",
            secret: "sec1",
            side: .left,
            inputOverlay: true,
            overlayPosition: .bottomRight
        )
        XCTAssertEqual(
            MeowCliArguments.attachArguments(profile: profile),
            ["attach", "host1", "sec1", "--side", "left"]
        )
        XCTAssertEqual(
            MeowCliArguments.attachCommandString(endpointId: "host1", secret: "sec1", side: .right),
            "meow attach host1 sec1 --side right"
        )
    }

    func testAttachCommandParserHandlesFullCommandAndRawTokens() {
        let full = AttachCommandParser.parse(
            "  meow attach 0123456789abcdef mySecret123 --side left  "
        )
        XCTAssertEqual(full?.hostId, "0123456789abcdef")
        XCTAssertEqual(full?.secret, "mySecret123")
        XCTAssertEqual(full?.side, .left)
        XCTAssertNil(full?.relayUrl)
        XCTAssertEqual(full?.isFullCommand, true)

        let withRelay = AttachCommandParser.parse(
            "meow attach 0123456789abcdef mySecret123 --side right --relay-url https://relay.example.com"
        )
        XCTAssertEqual(withRelay?.hostId, "0123456789abcdef")
        XCTAssertEqual(withRelay?.secret, "mySecret123")
        XCTAssertEqual(withRelay?.side, .right)
        XCTAssertEqual(withRelay?.relayUrl, "https://relay.example.com")
        XCTAssertEqual(withRelay?.isFullCommand, true)

        let equalsFlag = AttachCommandParser.parse(
            "/usr/local/bin/meow attach --relay-url=https://aps1-1.relay.n0.iroh.link --side=up hostXYZ secretABC --input-overlay-position top-left --input-overlay"
        )
        XCTAssertEqual(equalsFlag?.hostId, "hostXYZ")
        XCTAssertEqual(equalsFlag?.secret, "secretABC")
        XCTAssertEqual(equalsFlag?.side, .up)
        XCTAssertEqual(equalsFlag?.relayUrl, "https://aps1-1.relay.n0.iroh.link")
        XCTAssertEqual(equalsFlag?.isFullCommand, true)

        let rawPair = AttachCommandParser.parse("hostOnly secretOnly")
        XCTAssertEqual(rawPair?.hostId, "hostOnly")
        XCTAssertEqual(rawPair?.secret, "secretOnly")
        XCTAssertNil(rawPair?.side)
        XCTAssertNil(rawPair?.relayUrl)
        XCTAssertEqual(rawPair?.isFullCommand, false)

        XCTAssertNil(AttachCommandParser.parse("meow attach onlyOneToken"))
    }

    @MainActor
    func testAppStateRefreshAllEmitsZeroNotificationsWhenUnchanged() throws {
        let tempStateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meow-appstate-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempStateDir, withIntermediateDirectories: true)
        let prevStateDir = getenv("MEOW_STATE_DIR").map { String(cString: $0) }
        setenv("MEOW_STATE_DIR", tempStateDir.path, 1)
        defer {
            if let prevStateDir {
                setenv("MEOW_STATE_DIR", prevStateDir, 1)
            } else {
                unsetenv("MEOW_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: tempStateDir)
        }

        let appState = AppState()
        defer { appState.shutdownAllOnTerminate() }
        appState.refreshAll(force: true)

        var notifications = 0
        let cancellable = appState.objectWillChange.sink { _ in
            notifications += 1
        }
        defer { cancellable.cancel() }

        for _ in 0..<50 {
            appState.refreshAll()
        }

        XCTAssertEqual(notifications, 0, "Unchanged refreshAll() ticks must emit 0 objectWillChange notifications")
    }

    @MainActor
    func testAppStateHostStateCacheTracksCreateModifyAndDelete() throws {
        let tempStateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meow-cache-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempStateDir, withIntermediateDirectories: true)
        let prevStateDir = getenv("MEOW_STATE_DIR").map { String(cString: $0) }
        setenv("MEOW_STATE_DIR", tempStateDir.path, 1)
        defer {
            if let prevStateDir {
                setenv("MEOW_STATE_DIR", prevStateDir, 1)
            } else {
                unsetenv("MEOW_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: tempStateDir)
        }

        let appState = AppState()
        defer { appState.shutdownAllOnTerminate() }
        XCTAssertNil(appState.persistedHostState)

        let stateURL = tempStateDir.appendingPathComponent("host_state.json")
        let firstJSON = """
        {
            "schema_version": 1,
            "endpoint_id": "endpoint-one",
            "attach_secret": "secret-aaaa",
            "detach_key": "ctrl+alt+cmd+l"
        }
        """
        try firstJSON.write(to: stateURL, atomically: true, encoding: .utf8)
        appState.refreshAll()
        XCTAssertEqual(appState.persistedHostState?.attachSecret, "secret-aaaa")

        // Atomic overwrite with identical byte length should still invalidate via inode/mtime.
        let secondJSON = """
        {
            "schema_version": 1,
            "endpoint_id": "endpoint-one",
            "attach_secret": "secret-bbbb",
            "detach_key": "ctrl+alt+cmd+l"
        }
        """
        try secondJSON.write(to: stateURL, atomically: true, encoding: .utf8)
        appState.refreshAll()
        XCTAssertEqual(appState.persistedHostState?.attachSecret, "secret-bbbb")

        try FileManager.default.removeItem(at: stateURL)
        appState.refreshAll()
        XCTAssertNil(appState.persistedHostState)
    }

    func testProcessControllerHandlesEarlyEOFWithoutSpinOrFDLeak() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meow-proc-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let script = tempDir.appendingPathComponent("early_eof.sh")
        try """
        #!/bin/sh
        echo "hello"
        exec 1>&- 2>&-
        sleep 0.5
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let prevMeowBin = getenv("MEOW_BIN").map { String(cString: $0) }
        setenv("MEOW_BIN", script.path, 1)
        defer {
            if let prevMeowBin {
                setenv("MEOW_BIN", prevMeowBin, 1)
            } else {
                unsetenv("MEOW_BIN")
            }
        }

        func openFDCount() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        }

        func processCpuSecs() -> Double {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0.0 }
            let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
            let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
            return user + sys
        }

        let controller = ProcessController()
        let startFDs = openFDCount()
        let startCpu = processCpuSecs()

        for _ in 0..<3 {
            let exited = expectation(description: "early-eof child exited")
            controller.onLogLine = { _ in }
            controller.onProcessExit = { _ in
                exited.fulfill()
            }
            try controller.startLongRunning(arguments: [])
            wait(for: [exited], timeout: 5.0)
        }

        let cpuDelta = processCpuSecs() - startCpu
        let fdDelta = openFDCount() - startFDs
        XCTAssertLessThan(cpuDelta, 0.3, "Early pipe EOF must not spin CPU")
        XCTAssertLessThanOrEqual(fdDelta, 2, "Repeated child exits must not leak pipe FDs")
    }

    func testRelayTokenValidatorRejectsInvalidValuesWithoutLeaking() throws {
        XCTAssertNil(RelayTokenValidator.validate("", relayUrl: ""))
        XCTAssertNil(RelayTokenValidator.validate("   ", relayUrl: ""))
        XCTAssertNil(RelayTokenValidator.validate("abc-123_XYZ.=", relayUrl: "https://relay.example.com"))
        XCTAssertEqual(RelayTokenValidator.normalizedOptional("  tok-1  "), "tok-1")
        XCTAssertNil(RelayTokenValidator.normalizedOptional("   "))

        XCTAssertNotNil(RelayTokenValidator.validate("secret-tok", relayUrl: ""))
        for invalid in ["bad token", "bad\ttoken", "bad\r\nheader", "non-ascii-é"] {
            let err = try XCTUnwrap(RelayTokenValidator.validate(invalid, relayUrl: "https://relay.example.com"))
            XCTAssertFalse(err.contains(invalid), "validation error must not leak token value")
        }
    }

    func testStatusPayloadRelayAuthEnabledDefaultsFalseAndDecodesTrue() throws {
        let baseJSON = """
        {
            "endpoint_id": "endpoint",
            "relay_url": "https://relay.example.com",
            "active": "local",
            "pointer_mode": "edge_to_edge",
            "attached": [],
            "paths": {},
            "captured_events": 0,
            "normalized_events": 0,
            "replay_failures": 0,
            "capture_tap_user_disabled": 0,
            "recovery_events": 0,
            "captured_queue_full_mouse_dropped": 0,
            "captured_queue_full_non_mouse_dropped": 0,
            "writer_queue_full_dropped": 0,
            "writer_queue_full_forced_local": 0,
            "pointer_lock_active": false,
            "pointer_tap_healthy": true,
            "capture_tap_stopped": 0
        }
        """.data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(StatusPayload.self, from: baseJSON)
        XCTAssertFalse(legacyDecoded.relayAuthEnabled)

        let authJSON = """
        {
            "endpoint_id": "endpoint",
            "relay_url": "https://relay.example.com",
            "relay_auth_enabled": true,
            "active": "local",
            "pointer_mode": "edge_to_edge",
            "attached": [],
            "paths": {},
            "captured_events": 0,
            "normalized_events": 0,
            "replay_failures": 0,
            "capture_tap_user_disabled": 0,
            "recovery_events": 0,
            "captured_queue_full_mouse_dropped": 0,
            "captured_queue_full_non_mouse_dropped": 0,
            "writer_queue_full_dropped": 0,
            "writer_queue_full_forced_local": 0,
            "pointer_lock_active": false,
            "pointer_tap_healthy": true,
            "capture_tap_stopped": 0
        }
        """.data(using: .utf8)!
        let authDecoded = try JSONDecoder().decode(StatusPayload.self, from: authJSON)
        XCTAssertTrue(authDecoded.relayAuthEnabled)
    }
}
