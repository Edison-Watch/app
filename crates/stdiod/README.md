<h1 align="center">stdiod</h1>

<p align="center">
<b>Bridge local stdio MCP servers to a remote backend over a single outbound WebSocket - no inbound ports, and your processes, files, and credentials never leave the machine.</b>
</p>

<p align="center">
  <a href="#how-it-works">How it works</a> •
  <a href="#install">Install</a> •
  <a href="#quickstart">Quickstart</a> •
  <a href="#configuration">Configuration</a> •
  <a href="#architecture">Architecture</a> •
  <a href="#development">Development</a> •
  <a href="#credits">Credits</a>
</p>

<p align="center">
  <a href="https://github.com/Edison-Watch/stdiod/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/Edison-Watch/stdiod/actions/workflows/ci.yml/badge.svg"></a>
  <img alt="Version" src="https://img.shields.io/badge/dynamic/toml?url=https%3A%2F%2Fraw.githubusercontent.com%2FEdison-Watch%2Fstdiod%2Fmain%2FCargo.toml&query=%24.workspace.package.version&label=version&color=blue">
  <a href="./LICENSE"><img alt="License: AGPL v3" src="https://img.shields.io/badge/License-AGPL_v3-blue.svg"></a>
  <img alt="Repo size" src="https://img.shields.io/github/repo-size/Edison-Watch/stdiod">
</p>

---

**stdiod** is a small Rust daemon that bridges local [stdio MCP servers](https://modelcontextprotocol.io/) to the SealGate backend over one outbound WebSocket tunnel. It runs on a user's machine, dials out to the backend (no inbound ports), and lets the backend drive locally-spawned MCP server subprocesses - forwarding MCP frames in both directions. An AI client talking to the backend's gateway reaches these local servers as if they were hosted remotely, while the processes (and their filesystem and credentials) stay on the user's device.

<p align="center">
  <img src="docs/architecture.svg" alt="An AI client reaches the SealGate backend gateway, which drives the stdiod daemon over a single outbound WebSocket tunnel; the daemon spawns and supervises local stdio MCP servers on the user's machine." width="760">
</p>

> [!WARNING]
> **Experimental (v0.0.1).** Early software under active development; expect bugs. It has **not** had an independent security audit. The wire protocol, CLI surface, and on-disk formats may change without notice before a 1.0 release. The daemon runs as a supervised service on **macOS** (LaunchAgent) and **Windows** (per-user Scheduled Task); Linux (systemd `--user`) is experimental, and the CLI will tell you when a step is unsupported on your platform.

## How it works

- **Outbound-only.** The daemon opens one WebSocket to `<backend>/api/v1/stdio-tunnel/ws` and authenticates with a scoped Bearer client credential. There are no inbound listening ports.
- **Reverse RPC.** A single symmetric `mcp_frame` envelope carries every MCP interaction (requests, responses, server-initiated sampling, notifications, errors) in both directions over the one connection.
- **Child supervision.** The backend pushes a desired set of servers; the daemon spawns/stops the matching subprocesses and pumps their stdio.
- **Survival.** It reconnects with backoff across network blips and machine sleep/resume, and reconciles desired state on every (re)connect.

See [`ARCHITECTURE.md`](./ARCHITECTURE.md) for the full design and [`schema/tunnel-protocol.json`](./schema/tunnel-protocol.json) for the wire protocol - the single source of truth for the frame types.

## Install

### One-liner (Beeper connector)

The fastest path is the Beeper installer, which downloads a prebuilt, checksum-verified `sealgate-stdiod` from the app's GitHub release, authorizes the device, registers the supervisor unit and submits the Beeper connector. No Rust toolchain and no checkout needed. Both scripts take the same commands and flags (`install`, `doctor`, `status`, `preauth`, `uninstall`, `tags`; `--demo`, `--no-open`, `--dry-run`, ...).

macOS (Linux experimental):

```sh
curl -fsSL https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.sh | bash -s -- install --install-deps --yes
```

Windows (PowerShell 5.1+, no admin; Node and the daemon land under `%LOCALAPPDATA%\Programs\sealgate-stdiod`), typed into PowerShell. Not via `powershell -ExecutionPolicy Bypass -Command "..."`: Defender flags that command line.

```powershell
irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.ps1 | iex
```

A SealGate dashboard serves both scripts aimed at itself, so no backend flag is needed: `curl -fsSL https://beeper.sealgate.ai/install.sh | bash` or `irm https://beeper.sealgate.ai/install.ps1 | iex`. The route lives in the product repo (`src/api/installer_scripts.py`); the values it fills in are `BAKED_BACKEND` / `BAKED_SCRIPT_URL` in both scripts.

To pass a command or flags on Windows, use the scriptblock form (or the matching `UPPER_SNAKE` environment variables):

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.ps1))) install --demo --no-open
```

### Updating

The daemon has the same version as the desktop app, always: every app release carries `sealgate-stdiod` at the same number, on two separate channels (stable `vX.Y.Z`, demo `vX.Y.Z-beta.N`). To move a one-liner install to the newest release on its channel, run the same script with `update`. It downloads and verifies the new binary, replaces it and restarts the daemon. Running `install` again does the same as part of its normal steps. An update only ever moves to a NEWER release: a daemon at or ahead of the newest release is left as is. Moving to an older release is deliberate and only in the binary: `sealgate-stdiod update --tag <tag> --allow-downgrade`.

```sh
curl -fsSL https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.sh | bash -s -- update
```

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.ps1))) update
```

Releases from now on also carry `sealgate-stdiod update`, which does the same without the script. Older releases lack it, so the first update onto one that has it goes through the script. The daemon sends `User-Agent: sealgate-stdiod/<version> (<os>; <arch>; <channel>; <source>)`; the backend answers with an update hint (`X-SealGate-Update` on REST responses, `update` in `server_hello`), which the daemon keeps in `state.json` and CLI commands print once.

`update --check` only reports: exit 0 when current, 10 when an update is available (`--json` for a machine-readable line). `doctor` reports the version too. The scripts and `sealgate-stdiod update` replace a daemon in the scripts' folder (`~/.local/bin`, or `%LOCALAPPDATA%\Programs\sealgate-stdiod` on Windows), whoever put it there: the Windows setup program installs to the same folder, and a newer setup program can update a daemon the scripts installed too. The desktop app's copy is left alone: it ships at the app's version and is updated by updating the app. Each install or update writes `install-receipt.json` next to `config.toml`, recording who did it last (`source`: `oneliner`, `windows-installer` or `self-update`), the tag and the channel.

### Windows setup program (Beeper connector)

A wizard alternative to the PowerShell one-liner: installs the daemon and Node, then walks through approving the PC, Beeper and Allow. See [`installer/windows/`](./installer/windows/README.md).

### One-liner (Messages connector)

`install-messages.sh` / `install-messages.ps1` wire [message-mcp](https://github.com/Edison-Watch/message-mcp) into the gateway: an MCP server, run on the user's own computer, that reads and replies to WhatsApp, Telegram, Google Messages, Messenger, Instagram, LinkedIn, X DMs and LINE. They download the same prebuilt `sealgate-stdiod` as the Beeper installer plus the newest message-mcp release binary (both sha256-verified against the release's checksums), authorize the device, supervise the daemon and submit the `messages` server. No Beeper, Node or Rust is needed. Accounts are linked afterwards from the agent ("link my WhatsApp"), which answers with a QR code or a sign-in page.

```sh
curl -fsSL https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-messages.sh | bash
```

```powershell
irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-messages.ps1 | iex
```

macOS and Windows; Linux is experimental and untested, like the daemon. On Windows the daemon must be sealgate-stdiod 0.6.29 or newer, the first that searches `runtimes\message-mcp`: with an older one the script installs everything but warns that the daemon cannot start message-mcp yet, and `doctor` fails until `update` brings a newer daemon.

Commands: `install` (the default), `update`, `doctor`, `status`, `tags`, `mcp-url`, `uninstall`. Flags are the Beeper installer's generic ones (`--demo`, `--sg-profile`, `--no-open`, `--relogin`, `--no-skills`, `--dry-run`, `--stdiod-tag`, ...), plus `--mcp-tag vX.Y.Z` (`MESSAGE_MCP_TAG`) to pin a message-mcp release, and `uninstall --purge`.

- **Binary.** message-mcp goes to one fixed path, `${XDG_DATA_HOME:-~/.local/share}/sealgate/message-mcp/message-mcp` (`%LOCALAPPDATA%\Programs\sealgate-stdiod\runtimes\message-mcp\message-mcp.exe` on Windows, a folder the daemon searches for child programs), with a `VERSION` file beside it, and `~/.local/bin/message-mcp` links to it. The server is registered as the bare command `message-mcp` with no args, the launch the marketplace entry names, so a dashboard can auto-approve it; the daemon's PATH holds `~/.local/bin`. When `~/.local/bin/message-mcp` is a file the script did not put there, it is left alone and the server is registered by the absolute path, which an admin approves by hand. `doctor` and `status` say which `message-mcp` the daemon's PATH finds and warn when another copy (a Homebrew one, say) comes first. `update` replaces the binary (download, verify, rename) and restarts the daemon without touching the registration. On a re-run, a 409 for `messages` that is this device's own pending request (from an earlier run, perhaps with an older command) is withdrawn and submitted again. Updates never move to an older release; `update --check` exits 10 when the daemon or message-mcp has a newer release.
- **Shared daemon.** The daemon may also run the Beeper connector or other servers. The script records its own install (`install --installer messages-<profile>`), and `uninstall` withdraws only the `messages` server and removes the binary, and the `~/.local/bin` link when it points at that binary. It removes the supervisor unit only through `uninstall --installer messages-<profile>`, which keeps the service while another SealGate install remains, and it leaves the daemon running when the device still has servers no install record accounts for.
- **Data.** message-mcp keeps linked accounts and messages in its own folder (`~/Library/Application Support/message-mcp`, `~/.config/message-mcp` on Linux, `%AppData%\message-mcp` on Windows). Only `uninstall --purge` deletes it, after a confirmation (`--yes` non-interactively).
- **Agent skill.** It installs through npx. The scripts do not install Node for it: without npx the step is skipped, and `sealgate-stdiod setup install-skills` adds it later.

A deployment serves both scripts aimed at itself through the same `BAKED_BACKEND` / `BAKED_SCRIPT_URL` / `BAKED_PROFILE` substitution as the Beeper ones. `scripts/test-install-messages.sh` checks the shell script offline against a stub daemon and a local fake release.

### From source

Requires a [Rust toolchain](https://rustup.rs/) (the pinned channel is in [`rust-toolchain.toml`](./rust-toolchain.toml)). Build and install the `sealgate-stdiod` binary straight from a checkout:

```sh
cargo install --path crates/sealgate-stdiod
```

The repository is a Cargo workspace; the `sealgate-stdiod` binary is the daemon **and** the control CLI.

<details>
<summary>⚙️ Building in place (without installing)</summary>

```sh
git clone https://github.com/Edison-Watch/stdiod.git
cd stdiod
cargo build --release   # binary at target/release/sealgate-stdiod
```

</details>

## Quickstart

```sh
# 1. Authorize this installation in a browser. The credential and backend URL
#    are stored in ~/.config/sealgate-stdiod/config.toml (mode 0600).
sealgate-stdiod login --backend https://dashboard.sealgate.ai

# 2. Register the OS supervisor unit (LaunchAgent / Scheduled Task) so the daemon
#    starts at login and is restarted on crash. Requires `login` first.
sealgate-stdiod install

# 3. Check connection + per-child health at any time.
sealgate-stdiod status

# 4. Tail the logs (-f to follow).
sealgate-stdiod logs -f
```

On a headless machine, pass `--no-open` and open the printed HTTP(S) URL on
another device. Run `sealgate-stdiod logout` to remove the local credential
immediately and then best-effort revoke it remotely. The backend URL and local
display preferences are retained.

To run the daemon in the foreground without installing a service unit (useful for development):

```sh
sealgate-stdiod run --backend http://localhost:3001 --api-key <KEY>
# …or rely on the persisted config from `login`:
sealgate-stdiod run
```

### Registering a local MCP server

```sh
# Submit a local stdio MCP server for admin approval. Once approved, tool calls
# appear in the gateway namespaced as `<name>_<tool>`.
sealgate-stdiod server add filesystem \
  --command npx \
  --arg -y --arg @modelcontextprotocol/server-filesystem --arg "$HOME"

sealgate-stdiod server list
sealgate-stdiod server remove filesystem
```

## CLI Commands

TLDR: `sealgate-stdiod --help` (and `sealgate-stdiod <command> --help` for any subcommand).

<details>
<summary>Expand</summary>

| Command | What it does |
| --- | --- |
| `login` | Start browser/device authorization and persist the resulting scoped client credential in `~/.config/sealgate-stdiod/config.toml` (mode `0600`). Use `--no-open` for headless login. `--utm-campaign` / `--utm-content` (or `SEALGATE_UTM_CAMPAIGN` / `SEALGATE_UTM_CONTENT`) add attribution tags to the approval URL. The deprecated `--api-key` path remains for existing desktop clients. |
| `logout` | Atomically remove local credentials and account/device bindings, then best-effort revoke the prior client credential. Retains the backend URL and unrelated preferences. |
| `install` | Register the OS supervisor unit (macOS LaunchAgent, Windows per-user Scheduled Task, Linux systemd `--user` unit) so the daemon starts at login and restarts on crash. Requires `login` first. |
| `uninstall` | Stop and remove the supervisor unit. Pass `--purge` to also delete the persisted config and logs. |
| `run` | Run the daemon in the foreground (normally invoked by the service unit). Reads the client credential from config. `--backend` may only canonically match the saved credential's backend unless an explicit legacy `--api-key` is supplied. Legacy device/secret overrides are not inherited across that boundary. |
| `status` | Print a one-shot summary of supervisor-unit status, connection state, and currently-running child servers. Its `Version` line shows the backend's update hint when a newer release exists. |
| `update` | Replace this binary with the newest release on its channel (stable, or beta for a `-beta.N` build; `--channel` overrides, `--tag` pins), only when that release is newer. It never downgrades unless given `--tag <tag> --allow-downgrade`. The new binary (`sealgate-stdiod-<platform>-<arch>`, with `.exe` on Windows) is verified against that release's `SHA256SUMS-<platform>-<arch>` asset, where `<platform>-<arch>` is `macos-arm64`, `linux-x64`, `linux-arm64`, `windows-x64` or `windows-arm64`; and the supervised daemon is restarted if its unit runs this exact file. Refuses a copy inside the desktop app (update the app) or a cargo build. `--check` only reports: exit 0 current, 10 update available; `--json` for one JSON line. |
| `logs` | Print the daemon log. `-f`/`--follow` to tail in real time; `-n`/`--lines N` to set the backscroll (default 200). |
| `server add <name>` | Submit a stdio request and print its pending or auto-approved status. Browser auth uses the exact-device-scoped client request endpoint; legacy API keys use `/api/v1/mcp-requests` with the local hostname. `--command <exe>`, repeatable `--arg <a>`, and optional `--display-name` are supported. `--working-dir` is rejected because requests cannot persist it. |
| `server list` | With browser auth, list only approved stdio_tunnel servers bound to this exact client device. `--json` for raw output. Legacy API keys retain the compatibility listing flow. |
| `server remove <name>` | With browser auth, withdraw your pending request by name. Approved server removal requires dashboard/admin action. Legacy API keys retain direct server deletion. |
| `setup status` / `install-beeper` / `approve` / `register` | The Beeper setup steps, one per command, for the Windows installer and the install scripts: report Beeper's state, install Beeper's native build (Windows; the installer must be signed by Beeper), wait for Beeper's Allow, and register the `beeper` connector. `--json` prints one event per line; exit 0 = done, 2 = needs the person first, 3 = not on this platform. Source: `crates/sealgate-stdiod/src/setup/`. |
| `setup install-skills` / `remove-skills` | Install SealGate's agent skill for the AI agents on this machine (exit 2 when none is found), or remove it if SealGate installed it. `install-skills --skip` records the opt-out instead; `--force` installs again. See [Agent skill](#agent-skill). |

</details>

## Configuration

TLDR: `sealgate-stdiod login` writes everything to `~/.config/sealgate-stdiod/config.toml` (mode `0600`).

<details>
<summary>Expand</summary>

Settings resolve in two layers, highest precedence first:

1. **CLI flags / environment variables** - handy for development overrides.
2. **`~/.config/sealgate-stdiod/config.toml`** - written by `sealgate-stdiod login`; this is what the OS supervisor unit reads (service units don't carry secrets in their environment).

```toml
# ~/.config/sealgate-stdiod/config.toml  (mode 0600)
backend_url      = "https://dashboard.sealgate.ai"  # Backend base URL (http://localhost:3001 for dev)
client_access_token = "…"                             # Long-lived opaque Bearer client token (plaintext, 0600)
client_installation_id = "…"                          # Account/install namespace issued by the backend
authenticated_user_id = "…"
authenticated_org_id = "…"
scopes = ["tunnel:connect", "mcp_requests:create", "mcp_requests:read", "servers:self:read"]
device_id        = "…"                                 # Server-issued device identifier
device_label     = "My Laptop"                         # Human-readable label shown in the dashboard
```

| Field (`config.toml`) | Env var | Description |
| --- | --- | --- |
| `backend_url` | `SEALGATE_BACKEND_URL` | Backend base URL (`http://localhost:3001` for dev, `https://dashboard.sealgate.ai` for prod). |
| `client_access_token` | - | Opaque client Bearer token issued by browser/device authorization. Stored in plaintext at mode `0600`; no refresh token is used in the MVP. |
| `client_installation_id` | - | Backend-issued installation/account namespace. Local per-server environment values are isolated by this ID. |
| `api_key` | `SEALGATE_API_KEY` | Deprecated legacy API key. Explicit flag/env values still override persisted client auth. |
| `device_id` | `SEALGATE_DEVICE_ID` | Stable device identifier; defaults to the machine hostname. |
| `device_label` | `SEALGATE_DEVICE_LABEL` | Human-readable label shown in the dashboard. |

Re-run `sealgate-stdiod login` to switch accounts or replace an invalid client
credential. `logout` removes authentication while retaining preferences;
`uninstall --purge` removes all stdiod files.

</details>

## Connect to multiple backends

Keep your existing sign-in and add a named profile for each additional backend.
One daemon opens a separate WebSocket for each signed-in profile. Each profile
has its own credentials, connection state, and MCP server processes.

```sh
sealgate-stdiod login --profile staging --backend https://staging.example.com
sealgate-stdiod status --profile staging
sealgate-stdiod logout --profile staging
```

Complete browser authorization for each new backend once. A running daemon
discovers new profiles automatically. If the service is not installed, run
`sealgate-stdiod install` once after signing in. Commands without `--profile`
continue to use your existing default sign-in. Named profiles are stored under
`~/.config/sealgate-stdiod/profiles/<name>/`. Use `--profile` with `server` commands
to manage MCP servers for that backend. `uninstall --purge` removes all named
profiles. Add `--keep-profiles` to preserve their sign-ins and preferences.

## Files on disk

TLDR: the daemon keeps almost nothing durable - the backend is the source of truth.

<details>
<summary>Expand</summary>

```
~/.config/sealgate-stdiod/
  config.toml                      # backend URL, account IDs, token, device ID, secret (mode 0600)
  server_envs.json                 # legacy-auth local server values (mode 0600)
  server_envs/<namespace>.json     # client-installation-isolated server values (mode 0600)
  state.json                       # default connection snapshot for the desktop tray
  skills.json                      # the last agent skill install (daemon or setup command), or the opt-out; one per machine
  profiles/<name>/                 # named backend
    config.toml                    # backend URL and credentials (mode 0600)
    state.json                     # connection and child snapshot
    server_envs.json               # legacy-auth server values (mode 0600)
    server_envs/<namespace>.json   # client-installation server values (mode 0600)
~/Library/Logs/sealgate-stdiod/      # macOS - platform-equivalent paths elsewhere
  daemon.log                       # rotated daily
  child-<name>.log                 # per-child stdout/stderr capture
```

The supervisor unit lives at `~/Library/LaunchAgents/com.sealgate.stdiod.plist` on macOS (`KeepAlive=true`, `RunAtLoad=true`, no admin privileges needed). See [`ARCHITECTURE.md`](./ARCHITECTURE.md#persistence-and-survival) for Linux/Windows equivalents and the `state.json` schema.

</details>

## Agent skill

SealGate publishes one agent skill, `sealgate-gateway` ([`Edison-Watch/sealgate-mcp`](https://github.com/Edison-Watch/sealgate-mcp/tree/main/skills/sealgate-gateway)), which tells an AI agent to route data integrations through the `sealgate` MCP server. The daemon installs it for the user's AI agents: on start (`run`), in the background and without delaying the tunnel, it runs

```sh
npx -y skills@1.10.1 add Edison-Watch/sealgate-mcp --skill sealgate-gateway -g -y
```

through the same Node lookup as its child servers. `-g` installs into the user-level skills folders (`~/.agents/skills/sealgate-gateway`, linked into the folders of agents that do not read that one, such as `~/.claude/skills`); `-y` never prompts and targets the agents the skills CLI detects. With no agent detected, `-y` would target every agent the CLI knows, so the daemon installs nothing unless one of Claude Code, Codex, Cursor, Gemini CLI, GitHub Copilot, Windsurf, Cline, OpenCode or Goose is present. It checks once per start: with none found, it tries again on a later start. Unless `DISABLE_TELEMETRY` or `DO_NOT_TRACK` is set, the skills CLI sends its anonymous install telemetry to skills.sh.

After a successful install the daemon writes `skills.json` (source, skill and CLI version) and does not run it again until a release changes those. A failure (no Node, no network) is logged and retried on the next start. `sealgate-stdiod setup install-skills` does the same in the foreground; the install scripts run it at the end of `install`.

To opt out: `SEALGATE_SKIP_SKILLS=1`, `sealgate-stdiod setup install-skills --skip` (kept in `skills.json`; a later `setup install-skills` turns the install back on), or `--no-skills` on the install scripts (they also honor `SEALGATE_SKIP_SKILLS`), which record it before they first start or restart the daemon. The Windows setup program has no switch for it: there, run `--skip` after setup, then `remove-skills` if the daemon has already installed the skill. `sealgate-stdiod setup remove-skills` removes the skill (`npx -y skills@1.10.1 remove sealgate-gateway -g -y`) if SealGate installed it; the scripts' `uninstall` and the Windows uninstaller run it after `sealgate-stdiod uninstall` has stopped the daemon, so the daemon cannot add it back. `sealgate-stdiod uninstall` does not remove the skill, because the desktop app runs it to stop the daemon on sign-out. A manual `remove-skills` while the daemon is still installed lasts only until the daemon next starts, unless `install-skills --skip` recorded the opt-out.

## Architecture

TLDR: one outbound WebSocket carries a symmetric, MCP-agnostic frame protocol; the backend is the source of truth and the daemon reconciles local children against it. Full design in [`ARCHITECTURE.md`](./ARCHITECTURE.md).

<details>
<summary>Expand</summary>

```
                          user's machine
   ┌───────────────────────────────────────────────────────────┐
   │                                                             │
   │   ┌──────────────┐   spawn / stdio   ┌────────────────────┐│
   │   │ sealgate-stdiod │◀────────────────▶│ stdio MCP server(s) ││
   │   │   (daemon)    │   pumps          │  (child processes)  ││
   │   └──────┬───────┘                   └────────────────────┘│
   │          │                                                  │
   └──────────┼──────────────────────────────────────────────────┘
              │  one outbound WebSocket (TLS:443, Bearer auth)
              │  ▲ client_hello / device_status / announce_server
              │  ▼ server_hello / desired_state_update / mcp_frame
              ▼
   ┌────────────────────────┐        ┌──────────────┐
   │ SealGate backend gateway  │◀──────▶│  AI client    │
   │ (source of truth)       │  MCP   │              │
   └────────────────────────┘        └──────────────┘
```

- **Outbound-only & reverse RPC.** The daemon dials out; the backend drives it. Server-initiated frames (desired-state pushes, sampling requests, credential invalidations) are natural over the single long-lived connection.
- **MCP-agnostic transport.** The `tunnel` module treats each `frame` field as opaque bytes - MCP version bumps and new methods need no daemon changes.
- **Reconcile on (re)connect.** `client_hello` → `server_hello` (full desired-state snapshot) → diff and start/stop/restart children; steady-state changes arrive as `desired_state_update` deltas.

</details>

## Development

TLDR: `cargo build --workspace` then `cargo test --workspace`.

<details>
<summary>Expand</summary>

```sh
cargo build --workspace      # build
cargo test --workspace       # run tests
cargo fmt --all --check      # formatting
cargo clippy --workspace --all-targets -- -D warnings   # lints
```

The `sealgate-tunnel-protocol` crate's Rust types are generated from [`schema/tunnel-protocol.json`](./schema/tunnel-protocol.json) - keep the schema and the generated types in lock-step.

[`dev/spike/`](./dev/spike/) holds a throwaway v0 Python prototype that validated the wire protocol before the Rust daemon was written; it is kept as a historical record and is not part of the build.

See [`CONTRIBUTING.md`](../../CONTRIBUTING.md) for the contribution workflow and [`SECURITY.md`](../../SECURITY.md) for how to report vulnerabilities.

</details>

## Credits

This software is built with:

- [Tokio](https://tokio.rs/) - async runtime
- [tokio-tungstenite](https://github.com/snapview/tokio-tungstenite) - WebSocket transport
- [reqwest](https://github.com/seanmonstar/reqwest) - HTTP client for the backend REST surface
- [clap](https://github.com/clap-rs/clap) - CLI parsing
- [serde](https://serde.rs/) + [serde_json](https://github.com/serde-rs/json) - serialization
- [tracing](https://github.com/tokio-rs/tracing) - structured logging

## License

Licensed under the [GNU Affero General Public License v3.0](./LICENSE).

## Contributors

<a href="https://github.com/Edison-Watch/stdiod/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=Edison-Watch/stdiod" />
</a>

Made with [contrib.rocks](https://contrib.rocks).
