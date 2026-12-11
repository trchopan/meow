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
            "detach_key": "ctrl+alt+cmd+l",
            "remote_pointer_mode": "edge_to_edge",
            "paste_key": "ctrl+alt+cmd+v",
            "copy_file_key": "ctrl+alt+cmd+c",
            "up_key": "ctrl+alt+cmd+up",
            "down_key": "ctrl+alt+cmd+down",
            "left_key": "ctrl+alt+cmd+left",
            "right_key": "ctrl+alt+cmd+right"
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

    func testAttachCommandParserHandlesFullCommandAndRawTokens() {
        let full = AttachCommandParser.parse(
            "  meow attach 0123456789abcdef mySecret123 --side left  "
        )
        XCTAssertEqual(full?.hostId, "0123456789abcdef")
        XCTAssertEqual(full?.secret, "mySecret123")
        XCTAssertEqual(full?.side, .left)

        let equalsFlag = AttachCommandParser.parse(
            "/usr/local/bin/meow attach --side=up hostXYZ secretABC --input-overlay"
        )
        XCTAssertEqual(equalsFlag?.hostId, "hostXYZ")
        XCTAssertEqual(equalsFlag?.secret, "secretABC")
        XCTAssertEqual(equalsFlag?.side, .up)

        let rawPair = AttachCommandParser.parse("hostOnly secretOnly")
        XCTAssertEqual(rawPair?.hostId, "hostOnly")
        XCTAssertEqual(rawPair?.secret, "secretOnly")
        XCTAssertNil(rawPair?.side)

        XCTAssertNil(AttachCommandParser.parse("meow attach onlyOneToken"))
    }
}
