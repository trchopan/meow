# meow

macOS-first keyboard and mouse sharing over iroh.

## Install

### Homebrew

```sh
brew tap trchopan/tap

# Install the macOS status bar app (Meow.app)
brew install --cask meow

# Or install the standalone CLI binary
brew install meow
```

### GitHub Releases

#### macOS Status Bar App (`Meow.app`)

Download the matching app archive from the latest release:

- Apple Silicon: `Meow-vX.Y.Z-aarch64-apple-darwin.app.zip`
- Intel Mac: `Meow-vX.Y.Z-x86_64-apple-darwin.app.zip`

Extract and move `Meow.app` to `/Applications` (or `~/Applications`), then remove the macOS quarantine attribute if needed:

```sh
unzip -q Meow-vX.Y.Z-<target>.app.zip
mv Meow.app /Applications/
xattr -dr com.apple.quarantine /Applications/Meow.app
open /Applications/Meow.app
```

#### CLI Binary (`meow`)

Download the matching CLI archive from the latest release:

- Apple Silicon: `meow-vX.Y.Z-aarch64-apple-darwin.tar.gz`
- Intel Mac: `meow-vX.Y.Z-x86_64-apple-darwin.tar.gz`

Then install:

```sh
tar -xzf meow-vX.Y.Z-<target>.tar.gz
chmod +x meow-vX.Y.Z-<target>/meow
mv meow-vX.Y.Z-<target>/meow ~/.local/bin/
```

Verify:

```sh
meow --version
```

Unsigned binaries may be quarantined by macOS. If needed:

```sh
xattr -dr com.apple.quarantine ~/.local/bin/meow
```

## Development Status

`meow` is currently in the **development** stage.

- APIs, CLI behavior, and wire protocol details may change between releases.
- Stability and ergonomics are still being improved.
- `meow` is macOS-first today; other platforms are unsupported for now.

## What It Does

`meow` runs a host daemon on the machine with your physical keyboard/mouse, then forwards input to attached machines over [iroh](https://www.iroh.computer).

You can switch active targets from the host with directional commands (`meow right`, `meow left`, etc.) or return to local control (`meow local`).

## Features

- Keyboard and mouse forwarding over iroh.
- Directional target switching (`left`, `right`, `up`, `down`).
- Two remote pointer modes: `edge-to-edge` and `confine`.
- Local detach chord for fast return to host input.
- Persistent host identity and attach secret.
- Local control socket for status and runtime control commands.
- Optional remote input overlay for displaying pressed keys and buttons.
- Clipboard paste between host and client machines with `ctrl+alt+cmd+p`.
- Directional target shortcuts with Vim motion keys `ctrl+alt+cmd+h/j/k/l`.

## Requirements

- macOS host and client machines.
- Rust toolchain (`cargo`, `rustc`) to build from source.
- Accessibility permission for the app launching `meow` (Terminal, iTerm, etc.).
- Input Monitoring permission may also be required, depending on setup.

## Install From Source

Build a release binary:

```sh
cargo build --release
```

Binary path:

```text
target/release/meow
```

You can also run directly with Cargo during development:

```sh
cargo run -- host
```

### macOS Status Bar App (`Meow.app`)

You can also build and install the standalone macOS status bar app (`Meow.app`), which embeds the `meow` CLI inside the app bundle so macOS Accessibility and Input Monitoring permissions are granted directly to `Meow.app`:

```sh
# Build target/release/bundle/Meow.app
make app

# Install to ~/Applications/Meow.app
make install-app

# Build and launch Meow.app directly
make run-app
```

`Meow.app` runs in the macOS menu bar (with no Dock icon) and supports:

- **Host Mode**: Start/stop the host daemon, switch active target (`Local`, `Left`, `Right`, `Up`, `Down`), toggle pointer mode (`Edge-to-Edge` vs `Confine`), configure an optional custom iroh relay URL, view connected peers and network paths (`Direct` vs `Relay`), copy the `meow attach` command, rotate the attach secret, or reset host identity.
- **Attach Mode**: Connect to a remote host (with one-click clipboard parsing for `meow attach <id> <secret> --side <side> [--relay-url <url>]`), choose the relative side, configure an optional custom iroh relay URL, and toggle the remote input overlay.
- **Guided Permissions**: Check and grant macOS Accessibility and Input Monitoring permissions and view recent process logs.

## Quick Start

1. On the machine with the physical keyboard/mouse (host), start the daemon:

   ```sh
   meow host
   ```

2. Copy the printed `Host endpoint id` and `Session secret`.

3. On a remote machine, attach to the host:

   ```sh
   meow attach <host-id> <secret> --side right
   ```

   Supported side values: `left`, `right`, `up`, `down`.

4. On the host, switch where input is sent:

   ```sh
   meow local
   meow right
   meow left
   meow up
   meow down
   ```

5. Optionally switch pointer mode while the host daemon is running:

   ```sh
   meow pointer-mode edge-to-edge
   meow pointer-mode confine
   ```

## Commands

Daemon and control commands:

```sh
meow host
# Optional: customize host edge activation.
meow host --edge-zone-px 12 --edge-dwell-ms 150
# Optional: use a custom iroh relay server.
meow host --relay-url https://relay.example.com
meow status
meow stop
meow local
meow right
meow left
meow up
meow down
meow pointer-mode <edge-to-edge|confine>
meow reset-identity
meow rotate-secret
```

Attach command:

```sh
meow attach <host-id> <secret> --side <left|right|up|down>
# Optional: use the same custom iroh relay server as the host.
meow attach <host-id> <secret> --side right --relay-url https://relay.example.com
```

The optional input overlay can be enabled on the attached machine:

```sh
meow attach <host-id> <secret> --side right --input-overlay
```

Use `--input-overlay-position top-left|top-right|bottom-left|bottom-right` and
`--input-overlay-idle-ms <milliseconds>` to configure its position and idle timeout.

## Configuration (`config.json`)

User settings for both the CLI and `Meow.app` live in a single shared config file under `$MEOW_STATE_DIR` (default `~/.local/share/meow/config.json`, written with `0600` permissions on Unix). Every section and field is optional and defaults to the values shown below:

```json
{
  "relay": {
    "url": "https://relay.example.com",
    "token": "your-secret-token"
  },
  "host": {
    "edge_zone_px": 12,
    "edge_dwell_ms": 150,
    "pointer_mode": "edge_to_edge",
    "detach_key": "ctrl+alt+cmd+u",
    "paste_key": "ctrl+alt+cmd+p",
    "copy_file_key": "ctrl+alt+cmd+y",
    "up_key": "ctrl+alt+cmd+k",
    "down_key": "ctrl+alt+cmd+j",
    "left_key": "ctrl+alt+cmd+h",
    "right_key": "ctrl+alt+cmd+l"
  },
  "attach": {
    "host_id": "",
    "secret": "",
    "side": "right",
    "input_overlay": false,
    "input_overlay_position": "top-right",
    "input_overlay_idle_ms": 1500
  }
}
```

Identity and runtime state remain separate in `host.key`, `host_state.json` (`endpoint_id`, `attach_secret`), and `client.id`, so `meow reset-identity` and `meow rotate-secret` never overwrite your settings in `config.json`.

## Custom iroh Relay

By default, `meow` uses iroh's default public relay servers. If public relays are blocked or unreachable on your network (for example, behind a corporate proxy or firewall), configure your custom relay (and optional bearer auth token) in `config.json` or via environment variables:

```sh
# Option 1: shared config.json (~/.local/share/meow/config.json)
# {
#   "relay": {
#     "url": "https://relay.example.com",
#     "token": "your-secret-token"
#   }
# }

# Option 2: environment variables (override config.json per run)
MEOW_RELAY_URL=https://relay.example.com MEOW_RELAY_TOKEN=your-secret-token meow host
MEOW_RELAY_URL=https://relay.example.com MEOW_RELAY_TOKEN=your-secret-token meow attach <host-id> <secret> --side right
```

In `Meow.app`, **Custom Relay URL** and **Relay Token** under **Host Setup** and **Attach Connection** read and write the shared `config.json` directly.

Notes:

- **Precedence**: `MEOW_RELAY_URL` / `MEOW_RELAY_TOKEN` override `config.json`. If `MEOW_RELAY_URL` overrides `relay.url` to a different origin without `MEOW_RELAY_TOKEN` set, the token from `config.json` is not sent to the overridden URL.
- **Empty env values clear the setting**: Setting `MEOW_RELAY_URL=""` clears the relay URL (and drops any token from `config.json`); setting `MEOW_RELAY_TOKEN=""` clears the auth token while keeping the URL.
- **Token rules**: Requires a relay URL, must contain only printable ASCII characters with no whitespace or control characters (sent as `Authorization: Bearer <token>` on native targets), and is never echoed in errors, logs, IPC status, or copied `meow attach` commands.
- **Status output**: `meow status` displays the active `relay:` URL (and `(auth token configured)` when a token is active).
- **Direct connections stay enabled**: Configuring a custom relay only replaces the relay transport. Meow still attempts direct peer-to-peer connections and upgrades to direct when reachable, falling back to your custom relay when direct connections are unavailable.
- **Host identity is preserved**: Adding, changing, or clearing the relay settings does not modify `host.key` or `host_state.json`, so your Host Endpoint ID and pairing secret stay unchanged.
- **Host discovery still uses `dns.iroh.link`**: A custom relay does **not** replace `dns.iroh.link` for endpoint discovery. Both machines still need access to `dns.iroh.link` so the host can publish its endpoint record and the attach client can resolve the Host Endpoint ID. Support for connecting without public discovery is planned as a separate follow-up.
- **URL format**: Use the base `https://` (or `http://` for local/internal relays) origin without a path, query string, or credentials (for example, `https://relay.example.com` or `https://relay.example.com:8443`). The hostname is preserved verbatim (no trailing dot is added or removed).

## Pointer Modes

`meow` supports two remote pointer behaviors:

- `edge-to-edge` (default): moving to a host edge switches control to the connected client on that side; reaching the client edge facing back toward the host returns control to local host input.
- `confine`: keeps control on the remote even at client edges; use the host detach chord to return to local.

Host edge switching uses a configurable activation zone and dwell time. The defaults
are a 12-pixel zone and 150 milliseconds. The pointer must enter and remain in the
zone; it switches once per edge entry and re-arms after leaving the zone. After
returning from a remote edge, the pointer must move at least twice the zone width
inward before that same host edge can activate again, capped by the available
display distance for unusually large zones.

Set mode while the host daemon is running:

```sh
meow pointer-mode edge-to-edge
meow pointer-mode confine
```

## Escape Chord

When input is forwarded to a remote machine, press `ctrl+alt+cmd+u` on the host to force control back to local.

You can customize this by editing `detach_key` in `host_state.json`.

Directional target switching is available with these default shortcuts:

- `ctrl+alt+cmd+k` switches to `meow up`.
- `ctrl+alt+cmd+j` switches to `meow down`.
- `ctrl+alt+cmd+h` switches to `meow left`.
- `ctrl+alt+cmd+l` switches to `meow right`.

When targeting a remote, pressing the opposite direction returns to local control. For example,
`ctrl+alt+cmd+l` switches from local to the right remote, and `ctrl+alt+cmd+h` returns to local.

Customize them with `up_key`, `down_key`, `left_key`, and `right_key` in
`host_state.json`.

## State Files

`meow` stores host state in:

```text
~/.local/share/meow/
```

Override this location for development/testing:

```sh
MEOW_STATE_DIR=/tmp/meow-dev meow host
```

- `host.key`: persistent host private key (keeps host endpoint id stable).
- `host_state.json`: persisted metadata, including attach secret and detach key chord.
- `meow.sock`: local Unix socket used for host daemon control.

Example `host_state.json`:

```json
{
  "schema_version": 1,
  "endpoint_id": "...",
  "attach_secret": "...",
  "detach_key": "ctrl+alt+cmd+u",
  "paste_key": "ctrl+alt+cmd+p",
  "copy_file_key": "ctrl+alt+cmd+y",
  "up_key": "ctrl+alt+cmd+k",
  "down_key": "ctrl+alt+cmd+j",
  "left_key": "ctrl+alt+cmd+h",
  "right_key": "ctrl+alt+cmd+l",
  "remote_pointer_mode": "edge_to_edge"
}
```

Shortcut format is `modifier+modifier+key` (case-insensitive). Supported modifiers: `ctrl`, `alt`, `cmd` (or `meta`, `super`, `win`), `shift`. Supported keys: `a-z`, `0-9`, `space`, `tab`, `enter`, `escape`, `up`, `down`, `left`, `right`.

## Clipboard Paste And File Commands

Press `ctrl+alt+cmd+p` to transfer clipboard text to the currently focused machine. This is also
how a generated file receive command is pasted into a target terminal.

On the host, copy one file to the local macOS clipboard and press `ctrl+alt+cmd+y`. Meow publishes
the file through iroh-blobs and replaces the host clipboard with:

```sh
meow receive 'meow1-...'
```

Use `ctrl+alt+cmd+p` while targeting a remote machine to paste that command into its focused
application, then run it in the terminal. The source host must remain online until the command
finishes.

With no destination, the file is saved in the receiver's current directory using the sanitized
source filename:

```sh
meow receive '<reference>'
```

An optional destination can be a directory or an explicit file path:

```sh
meow receive '<reference>' ~/Downloads
meow receive '<reference>' ~/Documents/report.pdf
```

Existing destination files are not overwritten. The file is downloaded through a temporary file
and finalized after iroh verifies its content. References expire after 24 hours. The `y` shortcut
can be customized with `copy_file_key`; the `p` shortcut can be customized with `paste_key`.
Existing state files using `clipboard_key` are accepted as a legacy alias for `paste_key`.
Clipboard text supports approximately 900 KiB and files are limited to 100 MiB.

Transfer references are bearer capabilities. They are short-lived and are not logged by meow. A
transfer may be retried up to three times within a two-minute retry window after an interrupted
attempt, but is revoked immediately after successful destination finalization. The source host
validates the capability, expiry, blob hash, and size over a dedicated authenticated iroh protocol.
Keep the reference private because clipboard managers and other local applications may be able to
read it. Published transfer blobs are garbage-collected after their active capability expires.

Use `meow reset-identity` (while daemon is stopped) to remove identity files and force a new host id on the next `meow host` run.

Use `meow rotate-secret` (while daemon is stopped) to keep the same host id and generate a new attach secret.

## Troubleshooting

- `host daemon is not running`: start host with `meow host`.
- Attach rejected: verify host id and secret are current.
- Input injection issues: re-check Accessibility and Input Monitoring permissions.
- Verbose logs:

  ```sh
  RUST_LOG=meow=debug meow host
  ```

## Development

Fast local gate:

```sh
make check
```

Individual steps:

```sh
make fmt
make lint
make test
make build
```

Local one-machine smoke test:

```sh
cargo run -- dev-smoke --duration-secs 5 --side right
```

This runs a host + attach probe on the same machine with a temporary isolated state directory.

## Developer Diagnostics

These commands and flags are intentionally hidden from default CLI help, but remain available for debugging:

```sh
meow test-inject
meow probe-pointer-lock --duration-secs 10
meow attach <host-id> <secret> --side right --probe-received --probe-duration-secs 10
meow attach <host-id> <secret> --side right --no-inject
meow dev-smoke --duration-secs 5 --side right
```

## Security And Privacy

`meow` is an input-forwarding tool and interacts with privileged OS APIs.

- It captures local keyboard and mouse input on the host while forwarding is active.
- It can inject input events on attached machines.
- Run it only on machines and networks you trust.
- Keep your session secret private.

## License

This project is licensed under the MIT License. See `LICENSE`.
