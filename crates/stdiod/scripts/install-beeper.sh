#!/usr/bin/env bash
#
# install-beeper.sh - wire Beeper into the SealGate MCP gateway on macOS.
#
# Windows has a sibling with the same commands, flags and env vars:
# install-beeper.ps1 (PowerShell 5.1+, no admin). This script detects a Windows
# shell (Git Bash, MSYS, Cygwin, WSL) and points at it; see
# require_supported_platform.
#
# Reality check (2026-08): Beeper's local Client API (127.0.0.1:23373-23378)
# now ships a built-in Streamable HTTP MCP server, and `@beeper/mcp-remote` is
# a thin stdio proxy to it. That API is served by either the Beeper Desktop app
# OR a headless `beeper` server (`beeper setup --server`). Full automation
# still stops at the human-gated steps below (device approval, server
# approval, Beeper login).
#
# Auth model: `@beeper/mcp-remote` authenticates with the MCP OAuth flow. On
# first connect Beeper raises an approve/deny prompt (in the Desktop app; a
# headless server prints an approval URL instead) and caches the grant
# locally, so there is no token to mint, discover, or paste. (The earlier
# static-token flow around `@beeper/desktop-mcp`, with its `token` and
# `bind-token` subcommands and its Deno prerequisite, is gone; see git
# history.)
#
# What it automates:
#   1. Install prerequisites (node/npx, `sealgate-stdiod` as a prebuilt
#      checksum-verified release binary, and on macOS the Beeper Desktop app
#      itself via the Homebrew cask), each behind the --install-deps consent
#      gate. NO Rust toolchain and no checkout are needed on this path: the
#      daemon is downloaded from the app's own GitHub release, whose version it
#      matches. `--from-source` opts into a cargo build instead, and is the only
#      way to reach one.
#   2. Authorize this device to SealGate via the stdiod browser/device flow
#      (`sealgate-stdiod login`; no API key paste, no step-up dance).
#   3. Supervise the tunnel daemon (`sealgate-stdiod install`).
#   4. Submit Beeper's stdio MCP proxy (`npx @beeper/mcp-remote`) as a tunnel
#      server (`sealgate-stdiod server add`, which requests admin approval).
#   5. Prime the Beeper OAuth grant by driving one MCP handshake through the
#      proxy, so the approval prompt fires now instead of at first daemon spawn.
#   6. Install SealGate's agent skill for the AI agents on this machine
#      (`sealgate-stdiod setup install-skills`; skip it with --no-skills).
#
# What still needs a human (each one printed with the exact action):
#   A. Sign in to Beeper, enable MCP (Settings > Developers > MCP) so :23373
#      answers, and link WhatsApp / Telegram / etc. in the Beeper app.
#   B. Approve the submitted `beeper` server in the SealGate dashboard, if the
#      deployment queues submissions. One that auto-approves says so instead.
#   C. Approve the Beeper OAuth prompt when step 5 raises it.
#
# End-to-end topology once those are done:
#   AI client --MCP--> SealGate Gateway --WS tunnel--> sealgate-stdiod
#     --stdio--> npx @beeper/mcp-remote --HTTP+OAuth :23373--> Beeper Client API
#     --> WhatsApp / Telegram / LinkedIn / ...
#
# Built to be driven by an agent or a human: every input is a flag or an
# UPPER_SNAKE env var, nothing blocks on a prompt unless you pass --interactive,
# and missing inputs fail fast with the exact command to fix them.
#
# SEALGATE_UTM_CAMPAIGN / SEALGATE_UTM_CONTENT, when set, pass straight through
# to `sealgate-stdiod login`, which adds them to the browser approval URL so a
# signup made there is credited to the page that handed out this command.

set -euo pipefail

# Keep sealgate-stdiod (anyhow) from spilling a Rust backtrace on expected
# failures; we translate its exit codes into actionable messages ourselves.
export RUST_BACKTRACE="${RUST_BACKTRACE:-0}"
export RUST_LIB_BACKTRACE="${RUST_LIB_BACKTRACE:-0}"

# Keep `brew install` from dumping its auto-update wall and env hints. Respected
# only by Homebrew; harmless elsewhere.
export HOMEBREW_NO_AUTO_UPDATE="${HOMEBREW_NO_AUTO_UPDATE:-1}"
export HOMEBREW_NO_ENV_HINTS="${HOMEBREW_NO_ENV_HINTS:-1}"

# ---------------------------------------------------------------------------
# Defaults (every one overridable by flag or environment variable)
# ---------------------------------------------------------------------------
# A SealGate deployment serving this script (GET <dashboard>/install.sh) fills
# these in with its own address and stdiod profile name, so that copy installs
# for it with no flags. The copy on GitHub keeps them unfilled and the
# defaults below apply.
BAKED_BACKEND='__SEALGATE_BACKEND__'
BAKED_SCRIPT_URL='__SEALGATE_SCRIPT_URL__'
BAKED_PROFILE='__SEALGATE_PROFILE__'
case "$BAKED_BACKEND" in __*) BAKED_BACKEND=""; BAKED_SCRIPT_URL="" ;; esac
case "$BAKED_PROFILE" in __*) BAKED_PROFILE="" ;; esac
# The stdiod profile this script signs in to: every backend has its own, so
# installing for one backend never replaces the sign-in of another. Empty
# until resolve_profile asks sealgate-stdiod for the backend's profile.
SG_PROFILE="${SG_PROFILE:-$BAKED_PROFILE}"
# An SG_BACKEND supplied through the environment is an explicit choice, exactly
# like passing --sg-backend, so resolve_backend must not override it with the
# device's saved session. So is fetching the script from a deployment.
# Capture that before applying the release default.
if [ -n "${SG_BACKEND:-}" ] || [ -n "$BAKED_BACKEND" ]; then SG_BACKEND_SET=1; else SG_BACKEND_SET=0; fi
# What chose the backend, for messages that tell the user how to undo it.
if [ -n "${SG_BACKEND:-}" ]; then SG_BACKEND_FROM="SG_BACKEND"
elif [ -n "$BAKED_BACKEND" ]; then SG_BACKEND_FROM="baked"
else SG_BACKEND_FROM=""; fi
# sealgate.ai is the canonical host: the old edison.watch domains answer with a
# 308 the login client will not re-POST across.
SG_BACKEND="${SG_BACKEND:-${BAKED_BACKEND:-https://dashboard.sealgate.ai}}"  # --sg-backend/--demo/--release also set SG_BACKEND_SET
SG_API_KEY="${SG_API_KEY:-}"                       # only for the mcp-url client snippet
SERVER_NAME="${SERVER_NAME:-beeper}"               # tunnel server name / gateway prefix
# Display label for this script's own output only. It does NOT set the stdiod
# device record: `sealgate-stdiod login` issues the device identity server-side.
DEVICE_LABEL="${DEVICE_LABEL:-$(hostname -s 2>/dev/null || echo my-mac)}"
MCP_PKG="${MCP_PKG:-@beeper/mcp-remote}"           # the stdio->HTTP OAuth proxy npx package
NODE_VERSION="${NODE_VERSION:-}"                   # pin the userspace Node build, e.g. v24.20.0 (default: newest LTS)
NODE_VERSION_FALLBACK="v24.20.0"                   # used when nodejs.org's version listing is unreachable
OAUTH_WAIT="${OAUTH_WAIT:-120}"                    # seconds to wait for the Beeper OAuth approval
BEEPER_WAIT="${BEEPER_WAIT:-30}"                   # seconds to wait for Beeper's client API after opening the app (0 = skip)
CONNECT_WAIT="${CONNECT_WAIT:-45}"                 # seconds to wait for the daemon to register with the backend
STDIOD_REPO="${STDIOD_REPO:-Edison-Watch/app}"     # GitHub repo whose releases carry stdiod binaries
STDIOD_TAG="${STDIOD_TAG:-}"                       # pin an app release tag, e.g. v0.6.6 (default: newest)
# Daemon channel. Left UNSET, it follows the backend: the demo backend gets the
# demo (-beta) daemon, everything else gets stable - so `--demo` and `--release`
# each pull the matching daemon without a second flag. Setting it explicitly
# (env, --stdiod-prerelease, --stdiod-release) pins it and stops that
# inference; --stdiod-tag overrides both, since a pinned tag names its own
# channel. See resolve_stdiod_channel.
if [ -n "${STDIOD_PRERELEASE:-}" ]; then STDIOD_CHANNEL_SET=1; else STDIOD_CHANNEL_SET=0; fi
STDIOD_PRERELEASE="${STDIOD_PRERELEASE:-0}"        # 1 = demo channel (-beta tags), 0 = stable

DRY_RUN=0
# Installing prerequisites is the default: this is delivered as a curl|bash
# one-liner, so the gate only ever fired after the user had already committed,
# and every extra flag is one an agent can drop. Only cmd_install reaches
# ensure_deps, so this cannot act anywhere else. Invert with --no-install-deps;
# --dry-run still previews without acting.
INSTALL_DEPS=1
# Not prompting is defaulted by cmd_install, NOT here: confirm() is also what
# guards `uninstall`, which withdraws the server and removes the supervisor
# unit. A global default would auto-approve that too.
ASSUME_YES=0
YES_SET=0        # 1 once --yes or --interactive has spoken for it
INTERACTIVE=0
JSON=0
VERBOSE=0
NO_COLOR_FLAG=0
NO_OPEN=0            # pass through to `sealgate-stdiod login --no-open` for headless auth
RELOGIN=0           # force a fresh `sealgate-stdiod login` even if already authorized
NEW_DEVICE=0        # register as a new device instead of re-binding to this machine's record
NO_PREAUTH=0        # skip the OAuth-grant priming step during install
NO_SKILLS=0         # do not install SealGate's agent skill, and keep the daemon from it
# SEALGATE_SKIP_SKILLS asks the same, read as the daemon reads it. The script
# must still record it (record_skill_opt_out): the supervised daemon does not
# inherit this environment.
case "$(printf '%s' "${SEALGATE_SKIP_SKILLS:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
  ''|0|false) ;;
  *) NO_SKILLS=1;;
esac
BEEPER_READY=0      # set by ensure_beeper_desktop when Beeper's client API answers
PREAUTH_RETRIED=0   # prime_oauth_grant restarts Beeper and asks again at most once
STDIOD_CONNECTED=0  # set by ensure_stdiod_supervised once the daemon registers
FROM_SOURCE=0       # cargo-build sealgate-stdiod instead of downloading the release binary
CHECK_ONLY=0        # update --check: report whether an update exists, change nothing

# How to run this script again, printed in every "re-run: ..." hint. Run
# from a file it is that file; piped from curl, $0 is just "bash", so the
# hint has to be the full one-liner or it is not a command anyone can run.
SCRIPT_URL="${BAKED_SCRIPT_URL:-https://raw.githubusercontent.com/$STDIOD_REPO/main/crates/stdiod/scripts/install-beeper.sh}"
if [ -f "$0" ]; then PROG="bash $0"; else PROG="curl -fsSL $SCRIPT_URL | bash -s --"; fi
# The user's PATH as we found it, before this script prepends ~/.local/bin or
# ~/.cargo/bin for its own run; used to decide whether to print a PATH todo.
PATH_AT_LAUNCH="$PATH"

# ---------------------------------------------------------------------------
# Colors (auto-off when stderr is not a TTY, when NO_COLOR is set, or with
# --no-color, so piped and agent output stays a clean, parseable stream)
# ---------------------------------------------------------------------------
C_RESET=; C_BOLD=; C_DIM=; C_RED=; C_GREEN=; C_YELLOW=; C_BLUE=; C_CYAN=; C_GREY=
init_colors() {
  if [ "$NO_COLOR_FLAG" -eq 1 ] || [ -n "${NO_COLOR:-}" ] || [ ! -t 2 ] || [ "${TERM:-}" = "dumb" ]; then
    return 0
  fi
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'; C_GREY=$'\033[90m'
}

# ---------------------------------------------------------------------------
# Output helpers (data to stdout, diagnostics + progress to stderr)
# ---------------------------------------------------------------------------
log()  { printf '%s\n' "$*" >&2; }
step() { printf '%s%s>>%s %s%s\n' "$C_BOLD" "$C_BLUE" "$C_RESET" "$C_BOLD" "$*$C_RESET" >&2; }
ok()   { printf '   %s+%s %s\n' "$C_GREEN" "$C_RESET" "$*" >&2; }
info() { printf '   %s-%s %s%s%s\n' "$C_GREY" "$C_RESET" "$C_DIM" "$*" "$C_RESET" >&2; }
warn() { printf '   %s!%s %s%s%s\n' "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$*" "$C_RESET" >&2; }
todo() { printf '   %saction:%s %s\n' "$C_CYAN" "$C_RESET" "$*" >&2; }
vlog() { [ "$VERBOSE" -eq 1 ] && printf '   %sdebug: %s%s\n' "$C_GREY" "$*" "$C_RESET" >&2 || true; }
die()  {
  printf '%s%sx error:%s %s\n' "$C_BOLD" "$C_RED" "$C_RESET" "$1" >&2
  [ -n "${2:-}" ] && printf '     %sfix:%s %s\n' "$C_CYAN" "$C_RESET" "$2" >&2
  exit "${3:-1}"
}

# run CMD... - previews under --dry-run instead of executing.
run() {
  if [ "$DRY_RUN" -eq 1 ]; then printf '   %swould run:%s %s%s%s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$*" "$C_RESET" >&2; return 0; fi
  vlog "run: $*"
  "$@"
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command '$1' not found" "${2:-install $1 and retry}"
}

confirm() {
  local ans
  [ "$DRY_RUN" -eq 1 ] && return 0   # dry-run mutates nothing; let its previews through
  [ "$ASSUME_YES" -eq 1 ] && return 0
  [ "$INTERACTIVE" -eq 0 ] && die "refusing to run a confirming action non-interactively: $1" \
    "pass --yes to proceed, or --dry-run to preview"
  printf '%s [y/N] ' "$1" >&2; read -r ans; [ "$ans" = "y" ] || [ "$ans" = "Y" ]
}

# macOS is the primary target. stdiod also carries a Linux (systemd --user)
# supervisor path, so we allow Linux with a warning and let `sealgate-stdiod
# install` report any gap. Windows has its own installer: this script cannot
# work there even under Git Bash (no launchd/systemd, no ~/.local/bin on the
# daemon's PATH, and the release exe is a different asset), and under WSL the
# daemon would land inside the VM where Beeper's loopback API on the Windows
# side is out of reach. Both cases hand over to install-beeper.ps1.
# Typed into PowerShell itself: wrapping it in `powershell -ExecutionPolicy
# Bypass -Command "..."` starts a process whose command line Defender flags.
if [ -n "$BAKED_BACKEND" ]; then
  WINDOWS_ONE_LINER="irm $BAKED_BACKEND/install.ps1 | iex"
else
  WINDOWS_ONE_LINER="irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.ps1 | iex"
fi
require_supported_platform() {
  case "$(uname -s)" in
    Darwin) ;;
    Linux)
      if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
        die "this looks like WSL: the daemon would run inside the Linux VM, where Beeper's local API on the Windows side is not reachable" \
          "run the Windows installer from PowerShell instead: $WINDOWS_ONE_LINER"
      fi
      warn "Linux is experimental: the stdiod supervisor needs a systemd --user session, and Beeper's MCP endpoint comes from the Desktop app, so the child has nothing to reach without one";;
    MINGW*|MSYS*|CYGWIN*)
      die "this is the macOS/Linux installer; on Windows use the PowerShell one" \
        "open PowerShell and run: $WINDOWS_ONE_LINER";;
    *)      die "unsupported platform: $(uname -s)" "macOS, Linux and Windows (install-beeper.ps1) are supported; see stdiod/README.md";;
  esac
}

# ---------------------------------------------------------------------------
# Flag parsing (shared across subcommands; unknown flags fail fast)
# ---------------------------------------------------------------------------
# Guard a value-taking flag before dereferencing its value. Args: remaining
# count ($#), the flag, and the candidate value. Routes through die() (our error
# contract) instead of `set -u`'s raw "unbound variable" when the value is
# missing (`install --sg-backend`), and rejects a flag-looking value so a
# forgotten argument does not silently swallow the next flag
# (`install --sg-backend --no-open`).
needval() {
  local n="$1" flag="$2" val="${3:-}"
  { [ "$n" -ge 2 ] && [ "${val#-}" = "$val" ]; } \
    || die "flag '$flag' needs a value" "example: $flag <value>"
}

parse_flags() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --sg-backend)   needval $# "$1" "${2:-}"; SG_BACKEND="$2"; SG_BACKEND_SET=1; SG_BACKEND_FROM="--sg-backend"; shift 2;;
      --sg-profile)   needval $# "$1" "${2:-}"; SG_PROFILE="$2"; shift 2;;
      --demo)         SG_BACKEND="https://demo-dashboard.sealgate.ai"; SG_BACKEND_SET=1; SG_BACKEND_FROM="--demo"; shift;;
      --release)      SG_BACKEND="https://dashboard.sealgate.ai"; SG_BACKEND_SET=1; SG_BACKEND_FROM="--release"; shift;;
      # A backend run from a checkout of the product repo (make dev / the
      # cloud-sandbox skill) listens on 3001; the device login opens the
      # approval page on that same localhost dashboard.
      --local)        SG_BACKEND="http://127.0.0.1:3001"; SG_BACKEND_SET=1; SG_BACKEND_FROM="--local"; shift;;
      --sg-api-key)   needval $# "$1" "${2:-}"; SG_API_KEY="$2"; shift 2;;
      --server-name)  needval $# "$1" "${2:-}"; SERVER_NAME="$2"; shift 2;;
      --device-label) needval $# "$1" "${2:-}"; DEVICE_LABEL="$2"; shift 2;;
      --node-version) needval $# "$1" "${2:-}"; NODE_VERSION="$2"; shift 2;;
      --oauth-wait)   needval $# "$1" "${2:-}"; OAUTH_WAIT="$2"; shift 2;;
      --beeper-wait)  needval $# "$1" "${2:-}"; BEEPER_WAIT="$2"; shift 2;;
      --no-open)      NO_OPEN=1; shift;;
      --relogin)      RELOGIN=1; shift;;
      # Implies --relogin: a new device record is pointless without a new login.
      --new-device)   NEW_DEVICE=1; RELOGIN=1; shift;;
      --no-preauth)   NO_PREAUTH=1; shift;;
      --no-skills)    NO_SKILLS=1; shift;;
      --stdiod-tag)   needval $# "$1" "${2:-}"; STDIOD_TAG="$2"; shift 2;;
      --stdiod-prerelease) STDIOD_PRERELEASE=1; STDIOD_CHANNEL_SET=1; shift;;
      --stdiod-release)    STDIOD_PRERELEASE=0; STDIOD_CHANNEL_SET=1; shift;;
      # --build-from-source is the pre-rename spelling, kept so existing
      # invocations and docs do not break.
      --from-source|--build-from-source) FROM_SOURCE=1; shift;;
      --check)        CHECK_ONLY=1; shift;;
      --dry-run)      DRY_RUN=1; shift;;
      -y|--yes)       ASSUME_YES=1; YES_SET=1; shift;;
      --interactive)  INTERACTIVE=1; ASSUME_YES=0; YES_SET=1; shift;;
      --install-deps) INSTALL_DEPS=1; shift;;
      --no-install-deps) INSTALL_DEPS=0; shift;;
      --no-color)     NO_COLOR_FLAG=1; shift;;
      --json)         JSON=1; shift;;
      --verbose)      VERBOSE=1; shift;;
      -h|--help)      return 10;;
      --) shift; break;;
      -*) die "unknown flag: $1" "run '$PROG <command> --help' for accepted flags";;
      *)  ARGS+=("$1"); shift;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Step 1: prerequisites
# ---------------------------------------------------------------------------
#
# node/npx is installed WITHOUT a package manager or sudo: the official Node.js
# prebuilt tarball is downloaded into ~/.local and its binaries linked onto PATH.
# This is deliberate - it keeps the common "no Homebrew" macOS case off the
# admin-password path entirely (node lands in the user's home, nothing touches
# /opt or /usr/local), so an agent run needs no interactive password. Homebrew
# is only a fallback here, and stays required just for the Beeper cask later.

# Map this machine to the Node.js dist os/arch tokens. Echoes "<os> <arch>",
# or returns 1 when nodejs.org publishes no build for it.
node_dist_platform() {
  local os arch
  case "$(uname -s)" in
    Darwin) os="darwin";;
    Linux)  os="linux";;
    *) return 1;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) arch="arm64";;
    x86_64|amd64)  arch="x64";;
    *) return 1;;
  esac
  printf '%s %s' "$os" "$arch"
}

# Newest Node.js LTS version tag (e.g. v24.20.0), from the dist listing. The tab
# table is one release per line, newest first; column 10 is the LTS codename
# ("-" for non-LTS lines), so the first row whose column 10 is not "-" is the
# current LTS. Empty on any failure; the caller falls back to a pinned version.
latest_node_lts() {
  curl -fsSL -m 15 "https://nodejs.org/dist/index.tab" 2>/dev/null \
    | awk -F'\t' 'NR>1 && $10 != "-" && $10 != "" { print $1; exit }'
}

# Download + verify + link the official Node.js build into ~/.local. Returns 1 on
# any recoverable miss (unsupported platform, download/listing failure) so the
# caller can fall back to Homebrew or a manual step. A checksum MISMATCH is never
# recoverable and dies on the spot, matching install_stdiod_prebuilt.
install_node_userspace() {
  local plat os arch ver dir base tarball want got name
  local libdir="$HOME/.local/lib/nodejs" bindir="$HOME/.local/bin"
  plat="$(node_dist_platform)" \
    || { info "no official Node.js build for $(uname -s)/$(uname -m)"; return 1; }
  os="${plat%% *}"; arch="${plat##* }"
  # || true: under `set -e` a failed command substitution (latest_node_lts when
  # nodejs.org is unreachable) would abort here, before the fallback below.
  ver="${NODE_VERSION:-$(latest_node_lts || true)}"; [ -n "$ver" ] || ver="$NODE_VERSION_FALLBACK"
  name="node-${ver}-${os}-${arch}"
  tarball="${name}.tar.gz"
  base="https://nodejs.org/dist/${ver}"
  step "downloading Node.js ${ver} (${os}-${arch}, userspace - no sudo)"
  dir="$(mktemp -d)"
  if ! curl_quiet -m 300 -o "$dir/$tarball" "$base/$tarball"; then
    warn "could not download $tarball from nodejs.org"
    rm -rf "$dir"; return 1
  fi
  if ! curl_quiet -m 60 -o "$dir/SHASUMS256.txt" "$base/SHASUMS256.txt"; then
    warn "could not download Node's SHASUMS256.txt; refusing the unverified tarball"
    rm -rf "$dir"; return 1
  fi
  # || true: a no-match grep exits 1, which under `set -e` + pipefail would abort
  # here before the empty-`want` check below turns it into the checksum die.
  want="$(grep -E "[[:space:]]\*?${tarball}\$" "$dir/SHASUMS256.txt" | awk '{print $1}' | head -n1 || true)"
  got="$(sha256_of "$dir/$tarball")"
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    rm -rf "$dir"
    die "checksum mismatch for $tarball (expected ${want:-<absent>}, got $got)" \
      "retry, or install Node yourself from https://nodejs.org and re-run: $PROG install"
  fi
  if ! tar -xzf "$dir/$tarball" -C "$dir" 2>/dev/null; then
    warn "could not extract $tarball"; rm -rf "$dir"; return 1
  fi
  mkdir -p "$libdir" "$bindir"
  # ${name:?} guards against a wipe of the whole nodejs dir if name ever resolved
  # empty (it never should - ver has a non-empty fallback - but rm -rf earns the belt).
  rm -rf "${libdir:?}/${name:?}"
  mv "$dir/$name" "$libdir/$name"
  rm -rf "$dir"
  # Link the entry points into ~/.local/bin (already this script's PATH dir for
  # stdiod). npm/npx in the dist are symlinks to ../lib/node_modules/... resolved
  # from the dist's own bin/, so linking the dist bin/ files keeps them working,
  # and their `#!/usr/bin/env node` shebang finds the node we just linked.
  local f
  for f in node npm npx; do
    ln -sf "$libdir/$name/bin/$f" "$bindir/$f"
  done
  PATH="$bindir:$PATH"
  command -v npx >/dev/null 2>&1 || { warn "Node linked but npx is still not on PATH"; return 1; }
  ok "installed Node.js ${ver} -> $libdir/$name (node/npm/npx linked into $bindir)"
  case ":$PATH_AT_LAUNCH:" in
    *":$bindir:"*) ;;
    *) todo "add $bindir to your PATH (e.g. append 'export PATH=\"\$HOME/.local/bin:\$PATH\"' to your shell profile)";;
  esac
  return 0
}

# One entry point for getting node/npx, honoring the shared consent model
# (--install-deps or --interactive to attempt, confirmed unless --yes; --dry-run
# previews). Userspace download first; an existing Homebrew is only a fallback.
ensure_node() {
  command -v npx >/dev/null 2>&1 && return 0
  local fix="install Node from https://nodejs.org (userspace, no sudo), then re-run: $PROG install"
  if [ "$DRY_RUN" -eq 1 ]; then
    info "dep 'npx' missing; would download the official Node.js LTS build into ~/.local (userspace, no sudo)"
    return 0
  fi
  if [ "$INSTALL_DEPS" -eq 0 ] && [ "$INTERACTIVE" -eq 0 ]; then
    die "'npx' is not installed" "$fix, or re-run with --install-deps to fetch a userspace Node automatically"
  fi
  confirm "Node (npx) is missing. Download the official Node.js LTS build into ~/.local now (no sudo)?" \
    || die "declined; 'npx' not installed" "$fix"
  install_node_userspace && return 0
  # Only if the download could not be had: an existing brew can still provide
  # node. Never bootstrap brew for this - that would reintroduce the password
  # gate the userspace path exists to avoid.
  if command -v brew >/dev/null 2>&1; then
    warn "userspace Node download failed; falling back to 'brew install node'"
    step "installing node via: brew install --quiet node"
    brew install --quiet node && command -v npx >/dev/null 2>&1 \
      && { ok "installed node via Homebrew"; return 0; }
  fi
  die "could not install Node (npx)" \
    "$fix, or pin a version with NODE_VERSION=vX.Y.Z (e.g. $NODE_VERSION_FALLBACK) and re-run"
}

# Homebrew is needed only for the Beeper Desktop cask now (node/npx comes from a
# userspace download, see ensure_node), but macOS does not ship brew. Bootstrap
# it under the shared consent model, mirroring ensure_rust:
#   - a brew already sitting in the standard prefix but not yet on this shell's
#     PATH counts as present (common in a non-login shell) - just add it;
#   - otherwise offer the official installer, gated on --install-deps or
#     --interactive and confirmed unless --yes.
#
# The catch that rustup does not have: the Homebrew installer runs `sudo` to
# create its prefix and, on a fresh Mac, to install the Command Line Tools, so
# it needs an admin PASSWORD entered at a terminal. That shapes the two paths
# below - an --interactive human answers the prompts, while a --yes agent run
# has nobody to type a password, so it only proceeds when sudo is already usable
# without one (cached or passwordless) and otherwise stops with the manual step.
#
# NON-FATAL by contract: it returns non-zero instead of dying so the caller can
# fall back to a manual action (install Beeper from https://www.beeper.com/download)
# rather than aborting the whole run.
ensure_homebrew() {
  command -v brew >/dev/null 2>&1 && return 0
  # Apple silicon installs to /opt/homebrew, Intel to /usr/local; either may hold
  # a brew the current (non-login) shell just has not put on PATH yet.
  local b
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -x "$b" ]; then
      PATH="$(dirname "$b"):$PATH"
      command -v brew >/dev/null 2>&1 \
        && { ok "found Homebrew at $b (added to PATH for this run)"; return 0; }
    fi
  done
  # Homebrew is macOS-first here; on Linux the caller's manual-fix path is better
  # than pulling in linuxbrew, so do not offer to install it there.
  [ "$(uname -s)" = "Darwin" ] || return 1
  local manual="install Homebrew yourself from https://brew.sh (it asks for your macOS admin password), then re-run: $PROG install"
  if [ "$DRY_RUN" -eq 1 ]; then
    info "Homebrew missing; would offer the official installer (https://brew.sh), which needs your macOS admin password"
    return 0
  fi
  if [ "$INSTALL_DEPS" -eq 0 ] && [ "$INTERACTIVE" -eq 0 ]; then
    return 1
  fi
  warn "the Homebrew installer needs your macOS admin password (it runs sudo to create its prefix)"
  confirm "Homebrew is missing. Install it now via the official installer (https://brew.sh)?" \
    || { todo "$manual"; return 1; }
  local installer="https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh"
  if [ "$INTERACTIVE" -eq 1 ]; then
    # A human is watching: let the installer prompt for RETURN and the sudo
    # password on the terminal, and let them answer.
    step "installing Homebrew (https://brew.sh; enter your password when asked)"
    /bin/bash -c "$(curl -fsSL "$installer")" \
      || { warn "Homebrew install failed"; todo "$manual"; return 1; }
  else
    # Agent flow (--yes with no --interactive): nobody can type a password, so
    # the install can only work if sudo is already usable without one. Probe for
    # that first (`sudo -n` never prompts) and stop with the manual step when it
    # is not, instead of letting the installer stall or die deep in its run.
    if ! sudo -n true 2>/dev/null; then
      warn "cannot auto-install Homebrew non-interactively: sudo needs a password and none can be entered here"
      todo "$manual"
      todo "or, at a terminal, re-run with --interactive so you can enter the password"
      return 1
    fi
    step "installing Homebrew (https://brew.sh; non-interactive)"
    # NONINTERACTIVE skips the installer's "press RETURN" gate; sudo is already
    # usable per the probe above.
    NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL "$installer")" \
      || { warn "Homebrew install failed"; todo "$manual"; return 1; }
  fi
  # The installer does not touch this shell's PATH (and, unless the user opts in,
  # not their profile either), so a freshly installed brew is on disk but not yet
  # resolvable. Find it in the standard prefixes and add it for this run, then
  # tell the user how to make future shells see it.
  local bdir=""
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    [ -x "$b" ] && { bdir="$(dirname "$b")"; PATH="$bdir:$PATH"; break; }
  done
  command -v brew >/dev/null 2>&1 || { warn "Homebrew installed but 'brew' is still not on PATH"; return 1; }
  ok "installed Homebrew (${bdir}/brew, added to PATH for this run)"
  case ":$PATH_AT_LAUNCH:" in
    *":$bdir:"*) ;;
    *) todo "add Homebrew to future shells: append 'eval \"\$(${bdir}/brew shellenv)\"' to your shell profile";;
  esac
  return 0
}

# Rust toolchain, needed only to build sealgate-stdiod. rustup is the
# canonical installer; --no-modify-path leaves the user's shell files alone
# and we extend PATH for this process ourselves. Same shared consent model
# (--install-deps or --interactive, confirmed unless --yes), with one extra
# grace: a rustup already sitting in ~/.cargo/bin that just is not on PATH
# counts as installed.
ensure_rust() {
  command -v cargo >/dev/null 2>&1 && return 0
  if [ -x "$HOME/.cargo/bin/cargo" ]; then
    PATH="$HOME/.cargo/bin:$PATH"
    ok "found cargo in ~/.cargo/bin (added to PATH for this run)"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    info "dep 'cargo' missing; would install Rust via rustup (https://sh.rustup.rs)"
    return 0
  fi
  if [ "$INSTALL_DEPS" -eq 0 ] && [ "$INTERACTIVE" -eq 0 ]; then
    die "'cargo' is not installed (needed to build sealgate-stdiod)" \
      "install Rust: https://rustup.rs   (or re-run with --install-deps)"
  fi
  confirm "'cargo' is missing. Install Rust now via rustup (curl https://sh.rustup.rs | sh)?" \
    || die "declined; 'cargo' not installed" "install Rust: https://rustup.rs"
  step "installing Rust via rustup"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path \
    || die "rustup install failed" "install Rust manually: https://rustup.rs, then re-run: $PROG install"
  PATH="$HOME/.cargo/bin:$PATH"
  command -v cargo >/dev/null 2>&1 || die "'cargo' still not on PATH after rustup" \
    "open a new terminal and re-run: $PROG install"
  ok "installed Rust (rustup; ~/.cargo/bin on PATH for this run)"
}

# ---------------------------------------------------------------------------
# sealgate-stdiod binary: download the prebuilt release binary
# ---------------------------------------------------------------------------
# The DEFAULT path needs no Rust toolchain and no checkout: the desktop app's
# release workflow (.github/workflows/desktop-release.yml) publishes a
# per-platform sealgate-stdiod binary onto the app's own `v<version>` release,
# so we just download and checksum-verify one. Building from source is the
# opt-in power-user path (--from-source) and is never entered automatically -
# a silent multi-minute cargo build after a failed download is exactly the
# surprise this one-liner exists to avoid.
#
# The daemon version follows the app version (npm run version:sync), so there
# is no separate stdiod-v* tag to discover: the app's newest release IS the
# newest daemon.

# Map this machine to a published asset. Echoes "<asset> <checksums-file>".
# Names and the per-platform-arch checksum split match the upload steps in
# desktop-release.yml; a shared SHA256SUMS would race across its five build legs.
stdiod_release_asset() {
  case "$(uname -s)/$(uname -m)" in
    Darwin/arm64)              printf 'sealgate-stdiod-macos-arm64 SHA256SUMS-macos-arm64';;
    Linux/x86_64)              printf 'sealgate-stdiod-linux-x64 SHA256SUMS-linux-x64';;
    Linux/aarch64|Linux/arm64) printf 'sealgate-stdiod-linux-arm64 SHA256SUMS-linux-arm64';;
    *) return 1;;
  esac
}

# Newest app release tag carrying the daemon assets, for the requested channel.
#
# The two channels are separate LINEAGES, not two points on one line, so this
# never mixes them:
#
#   stable (default)      `v<major>.<minor>.<patch>`, built from the release
#                         branch by desktop-release.yml.
#   demo (--stdiod-prerelease)
#                         `v<version>-beta.<n>`, built from main by
#                         desktop-release-demo.yml.
#
# So --stdiod-prerelease selects the newest BETA specifically - not "the newest
# release of any kind". Those differ whenever a stable was cut more recently
# than the last demo build, and picking the stable there would silently hand a
# main-tracking tester a release-branch daemon.
#
# When the API is unreachable (proxy, unauthenticated rate limit), fall back to
# git tag listing over the same endpoint cloning uses, version-sorted
# client-side and filtered to the same channel's tags.
latest_stdiod_tag() {
  local tag tag_re='^v[0-9]+\.[0-9]+\.[0-9]+$'
  if [ "$STDIOD_PRERELEASE" = "1" ]; then
    # Betas only, exactly vX.Y.Z-beta.N: another prerelease (-rc.1,
    # -alpha.1) is not this channel, even with a higher version.
    tag_re='^v[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]+$'
    # The list endpoint carries prereleases (and, unauthenticated, no drafts),
    # but it is ordered by the release's created_at - the TAG date, not the
    # publish date - so its order does not track "newest" at all: this repo
    # currently lists v0.6.4-beta.9, then beta.8, then beta.10. Sort the tags
    # ourselves instead of trusting the order.
    tag="$(curl -fsSL -m 15 "https://api.github.com/repos/$STDIOD_REPO/releases?per_page=100" 2>/dev/null \
      | grep -oE '"tag_name": *"[^"]*"' \
      | sed -E 's/.*"([^"]*)"$/\1/' \
      | grep -E "$tag_re" \
      | sort -uV 2>/dev/null | tail -n 1 || true)"
  else
    # A single authoritative value - GitHub's own "Latest" pointer - so there is
    # nothing to sort and no chance of picking up a prerelease.
    tag="$(curl -fsSL -m 15 "https://api.github.com/repos/$STDIOD_REPO/releases/latest" 2>/dev/null \
      | grep -oE '"tag_name": *"[^"]*"' \
      | sed -E 's/.*"([^"]*)"$/\1/' \
      | head -n 1 || true)"
  fi
  if [ -n "$tag" ]; then printf '%s' "$tag"; return 0; fi
  command -v git >/dev/null 2>&1 || return 1
  git ls-remote --tags "https://github.com/$STDIOD_REPO" 'v*' 2>/dev/null \
    | sed -E 's#.*refs/tags/##; s#\^\{\}$##' \
    | grep -E "$tag_re" \
    | sort -uV 2>/dev/null | tail -n 1
}

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else sha256sum "$1" | awk '{print $1}'; fi
}

# curl for release downloads: fail on HTTP errors, follow redirects, and keep
# curl's own error line off stderr unless --verbose asked for it.
curl_quiet() {
  if [ "$VERBOSE" -eq 1 ]; then curl -fsSL "$@"; else curl -fsSL "$@" 2>/dev/null; fi
}

# Download + verify + install the prebuilt binary into ~/.local/bin.
# Returns 1 on any recoverable miss (unsupported platform, no tag, missing asset
# or checksums, binary that will not run here); the caller turns that into a
# clear failure naming --from-source, rather than silently starting a build.
# A checksum MISMATCH is never recoverable; that dies loudly on the spot.
install_stdiod_prebuilt() {
  local pair asset sums tag base dir want got dest="$HOME/.local/bin"
  pair="$(stdiod_release_asset)" \
    || { info "no prebuilt sealgate-stdiod for $(uname -s)/$(uname -m)"; return 1; }
  asset="${pair%% *}"; sums="${pair##* }"
  resolve_stdiod_target_tag
  tag="$STDIOD_TARGET_TAG"
  [ -n "$tag" ] \
    || { warn "no $(stdiod_channel_name) release found on $STDIOD_REPO (or the GitHub API is unreachable)"; return 1; }
  base="https://github.com/$STDIOD_REPO/releases/download/$tag"
  step "downloading prebuilt sealgate-stdiod ($tag)"
  dir="$(mktemp -d)"
  # curl's own stderr is suppressed unless --verbose: a bare "curl: (56) ..."
  # printed above our warn() line reads like the real diagnosis when it is not.
  # The warn lines below say what actually went wrong; -v recovers the detail.
  if ! curl_quiet -m 300 -o "$dir/$asset" "$base/$asset"; then
    warn "release $tag has no asset '$asset' (or the download failed)"
    rm -rf "$dir"; return 1
  fi
  if ! curl_quiet -m 60 -o "$dir/sums" "$base/$sums"; then
    warn "release $tag has no checksums file '$sums'; refusing the unverified binary"
    rm -rf "$dir"; return 1
  fi
  want="$(grep -E "[[:space:]]\*?$asset\$" "$dir/sums" | awk '{print $1}' | head -n 1)"
  got="$(sha256_of "$dir/$asset")"
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    rm -rf "$dir"
    die "checksum mismatch for $asset from $tag (expected ${want:-<absent>}, got $got)" \
      "the release assets may be corrupt or tampered with; retry, or build locally: $PROG install --from-source"
  fi
  chmod +x "$dir/$asset"
  if ! "$dir/$asset" --version >/dev/null 2>&1; then
    warn "downloaded $asset does not run on this machine ('--version' failed)"
    rm -rf "$dir"; return 1
  fi
  # Copy the verified file into $dest under a temporary name, then rename it
  # over the old one. The temp dir is usually another filesystem, where `mv`
  # is a copy that can fail halfway. A rename inside $dest is atomic, so
  # $dest/sealgate-stdiod is always the old binary or the new one, never
  # missing or half-written. The rename also gives the path a new inode.
  # Writing over a signed Mach-O in place keeps the inode, the kernel's cached
  # signing state for it goes stale, and the binary then dies with SIGKILL.
  local staged="$dest/.sealgate-stdiod.new.$$"
  # mv onto a directory (or a symlink to one) moves the file INTO it and
  # still succeeds, leaving no runnable binary at the path; portable mv has
  # no flag against that (GNU -T is not on macOS), so refuse such a target.
  if [ -d "$dest/sealgate-stdiod" ]; then
    rm -rf "$dir"
    warn "$dest/sealgate-stdiod is a directory, not the daemon binary; move it out of the way and re-run"
    return 1
  fi
  if ! mkdir -p "$dest" || ! cp "$dir/$asset" "$staged" || ! chmod +x "$staged" \
      || ! mv -f "$staged" "$dest/sealgate-stdiod" || [ ! -x "$dest/sealgate-stdiod" ]; then
    rm -f "$staged"; rm -rf "$dir"
    warn "could not put the new sealgate-stdiod in $dest (disk full or not writable?)"
    return 1
  fi
  rm -rf "$dir"
  PATH="$dest:$PATH"
  ok "installed prebuilt sealgate-stdiod $tag -> $dest/sealgate-stdiod (sha256 verified)"
  write_install_receipt "$tag" "$dest/sealgate-stdiod"
  case ":$PATH_AT_LAUNCH:" in
    *":$dest:"*) ;;
    *) todo "add $dest to your PATH (e.g. append 'export PATH=\"\$HOME/.local/bin:\$PATH\"' to your shell profile)";;
  esac
  return 0
}

# ---------------------------------------------------------------------------
# Updates
# ---------------------------------------------------------------------------
# The app, sealgate-stdiod and sealgate-detectord ship as ONE version: every
# app release carries the daemon at the same number. An update moves the
# daemon to the newest release on this device's channel whenever that release
# is NEWER; there is deliberately no checksum shortcut that keeps an older
# binary because its bytes did not change. Nothing here ever moves a daemon to
# an OLDER version: a daemon at or ahead of the newest release is current. A
# deliberate downgrade is 'sealgate-stdiod update --tag <tag> --allow-downgrade'.
#
# Who updates the daemon depends on who installed it (stdiod_owner):
#   oneliner  this script, into ~/.local/bin   -> 'update' / re-running 'install'
#   desktop   the SealGate desktop app bundle  -> updating the desktop app
#   source    cargo, into ~/.cargo/bin         -> rebuilding with --from-source
#   other     anything else on PATH            -> whoever put it there
# This script only ever replaces the binary it owns.

stdiod_channel_name() {
  if [ "$STDIOD_PRERELEASE" = "1" ]; then printf 'demo (-beta)'; else printf 'stable'; fi
}

# Sets STDIOD_TARGET_TAG once per run: the pinned --stdiod-tag, else the newest
# release on the channel. Empty when neither is known (GitHub unreachable).
# Cached so install, the version check and the download agree on one tag even
# if a release is published mid-run.
STDIOD_TARGET_TAG=""
STDIOD_TARGET_RESOLVED=0
resolve_stdiod_target_tag() {
  [ "$STDIOD_TARGET_RESOLVED" -eq 1 ] && return 0
  STDIOD_TARGET_TAG="${STDIOD_TAG:-$(latest_stdiod_tag || true)}"
  STDIOD_TARGET_RESOLVED=1
}

# The version the installed daemon reports ('sealgate-stdiod 0.6.23' -> 0.6.23).
# Builds before the version stamp report 0.0.1, which never matches a release,
# so they always count as outdated - correctly. Asks the binary that actually
# runs (stdiod_active_bin), the same one stdiod_owner judges, not whichever
# copy happens to be first on PATH.
stdiod_installed_version() {
  local bin
  bin="$(stdiod_active_bin)"
  # A unit can name a file that is gone; that daemon has no version.
  [ -n "$bin" ] && [ -x "$bin" ] || return 0
  "$bin" --version 2>/dev/null | awk 'NR == 1 { print $NF }'
}

# v0.6.23 -> 0.6.23; v0.6.23-beta.4 -> 0.6.23-beta.4
tag_version() { printf '%s' "${1#v}"; }

# version_cmp A B prints -1, 0 or 1 in SemVer order: X.Y.Z numerically, then
# a release above its own prereleases (0.6.23-beta.4 < 0.6.23), then the
# prerelease parts, numeric ones numerically (beta.9 < beta.10). Something
# that is not a version sorts below every version, so a broken or missing
# daemon always counts as older.
version_cmp() {
  # Build metadata (+...) never takes part in the order (SemVer).
  local a="${1#v}" b="${2#v}"
  awk -v a="${a%%+*}" -v b="${b%%+*}" '
    function valid(v) { return v ~ /^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$/ }
    function num(s) { return s ~ /^[0-9]+$/ }
    function cmp(a, b,   ia, ib, ca, cb, pa, pb, A, B, n, i, x, y) {
      if (!valid(a) || !valid(b)) return valid(a) - valid(b)
      ia = index(a, "-"); ib = index(b, "-")
      ca = ia ? substr(a, 1, ia - 1) : a; pa = ia ? substr(a, ia + 1) : ""
      cb = ib ? substr(b, 1, ib - 1) : b; pb = ib ? substr(b, ib + 1) : ""
      split(ca, A, "."); split(cb, B, ".")
      for (i = 1; i <= 3; i++) if (A[i] + 0 != B[i] + 0) return (A[i] + 0 > B[i] + 0) ? 1 : -1
      if (pa == pb) return 0
      if (pa == "") return 1
      if (pb == "") return -1
      na = split(pa, A, "."); nb = split(pb, B, ".")
      for (i = 1; i <= na && i <= nb; i++) {
        x = A[i]; y = B[i]
        if (num(x) && num(y)) { if (x + 0 != y + 0) return (x + 0 > y + 0) ? 1 : -1 }
        else if (x != y) return (x > y) ? 1 : -1
      }
      return (na == nb) ? 0 : ((na > nb) ? 1 : -1)
    }
    BEGIN { print cmp(a, b) }'
}

# True when release B is newer than installed A: the only case that is an
# update. Equal or older is "current" - this script never downgrades; a
# deliberate downgrade is 'sealgate-stdiod update --tag <tag> --allow-downgrade'.
version_newer() { [ "$(version_cmp "$2" "$1")" = "1" ]; }

# The binary the supervisor unit (launchd plist / systemd user unit) runs, or
# empty when there is no unit. Written by 'sealgate-stdiod install' from its own
# path, so this names whichever copy last registered the daemon.
stdiod_supervised_bin() {
  case "$(uname -s)" in
    Darwin)
      local plist="$HOME/Library/LaunchAgents/com.sealgate.stdiod.plist"
      [ -f "$plist" ] || return 0
      # The first <string> inside ProgramArguments is the binary, with the
      # XML references a path can carry (&amp;, &#38;, &#x26; ...) decoded in
      # one pass, so a decoded & is never read as the start of another.
      awk 'function hexval(h,  i, v) {
             v = 0; h = tolower(h)
             for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
             return v
           }
           function xmldecode(s,  out, i, j, ent) {
             out = ""
             while ((i = index(s, "&")) > 0) {
               out = out substr(s, 1, i - 1); s = substr(s, i)
               j = index(s, ";"); ent = (j > 0) ? substr(s, 2, j - 2) : ""
               if (ent == "amp") out = out "&"
               else if (ent == "lt") out = out "<"
               else if (ent == "gt") out = out ">"
               else if (ent == "quot") out = out "\""
               else if (ent == "apos") out = out "\047"
               else if (ent ~ /^#[0-9]+$/) out = out sprintf("%c", substr(ent, 2) + 0)
               else if (ent ~ /^#[xX][0-9a-fA-F]+$/) out = out sprintf("%c", hexval(substr(ent, 3)))
               else { out = out "&"; s = substr(s, 2); continue }
               s = substr(s, j + 1)
             }
             return out s
           }
           /<key>ProgramArguments<\/key>/ { f = 1; next }
           f && /<string>/ { sub(/.*<string>/, ""); sub(/<\/string>.*/, ""); print xmldecode($0); exit }' "$plist"
      ;;
    Linux)
      local unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/sealgate-stdiod.service"
      [ -f "$unit" ] || return 0
      # Quoted ("/path with spaces/sealgate-stdiod" run) or bare.
      sed -n -e 's/^ExecStart="\([^"]*\)".*/\1/p' -e 't' -e 's/^ExecStart=\([^ ]*\).*/\1/p' "$unit" | head -n 1
      ;;
  esac
}

# The daemon binary that matters: the one the supervisor unit runs when there
# is a unit (even one whose file is gone: that unit is still in charge),
# else the first on PATH, else empty. Owner and version both come from this
# binary, so another copy earlier on PATH cannot hide an outdated daemon.
stdiod_active_bin() {
  local bin
  bin="$(stdiod_supervised_bin)"
  [ -n "$bin" ] || bin="$(command -v sealgate-stdiod 2>/dev/null || true)"
  printf '%s' "$bin"
}

# Every place a sealgate-stdiod binary can be on this machine, most
# authoritative first, one path per line (unchecked; some may not exist):
#   1. the binary the supervisor unit runs: that daemon is the one in charge
#   2. the first one on PATH
#   3. the install records stdiod keeps (installs/*.json, the desktop app's
#      first, then each profile's install-receipt.json)
#   4. the desktop app: SealGate.app in /Applications or ~/Applications
#      (macOS; Spotlight is asked later, see find_stdiod); its stable copy (Linux)
#   5. this script's own (~/.local/bin) and a cargo build (~/.cargo/bin)
# The desktop app keeps its daemon inside its bundle, never on PATH, so a
# PATH-only lookup missed it: install then downloaded a second daemon, pointed
# the supervisor unit at it and signed the machine in as a new device.
stdiod_candidates() {
  local root f app
  stdiod_supervised_bin
  echo
  command -v sealgate-stdiod 2>/dev/null || true
  root="$(stdiod_root)"
  for f in "$root/installs/desktop.json" "$root"/installs/*.json \
           "$root"/profiles/*/install-receipt.json "$root/install-receipt.json"; do
    [ -f "$f" ] || continue
    sed -n 's/.*"bin"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | head -n 1
  done
  case "$(uname -s)" in
    Darwin)
      # SEALGATE_APP_PATHS (colon-separated .app bundles) replaces both the
      # usual folders and Spotlight: for tests, and an app kept elsewhere.
      if [ -n "${SEALGATE_APP_PATHS+set}" ]; then
        printf '%s\n' "$SEALGATE_APP_PATHS" | tr ':' '\n'
      else
        printf '%s\n' "/Applications/SealGate.app" "$HOME/Applications/SealGate.app"
      fi | while IFS= read -r app; do
        [ -n "$app" ] && printf '%s\n' "$app/Contents/Resources/bin/sealgate-stdiod"
      done
      ;;
    Linux)
      printf '%s\n' "$HOME/.local/share/sealgate/bin/sealgate-stdiod"
      ;;
  esac
  printf '%s\n' "$HOME/.local/bin/sealgate-stdiod" "$HOME/.cargo/bin/sealgate-stdiod"
}

# SealGate.app wherever Spotlight knows it (macOS; nothing when
# SEALGATE_APP_PATHS is set, or without mdfind).
stdiod_spotlight_candidates() {
  [ "$(uname -s)" = Darwin ] && [ -z "${SEALGATE_APP_PATHS+set}" ] || return 0
  command -v mdfind >/dev/null 2>&1 || return 0
  mdfind "kMDItemCFBundleIdentifier == 'com.sealgate.desktop'" 2>/dev/null \
    | while IFS= read -r app; do
        [ -n "$app" ] && printf '%s\n' "$app/Contents/Resources/bin/sealgate-stdiod"
      done
}

# The first candidate that is an executable file, or empty. Spotlight is only
# asked when none of the others is there, so most runs never wait on it.
find_stdiod() {
  local c list
  for list in stdiod_candidates stdiod_spotlight_candidates; do
    while IFS= read -r c; do
      [ -n "$c" ] && [ -f "$c" ] && [ -x "$c" ] && { printf '%s' "$c"; return 0; }
    done < <("$list")
  done
  return 0
}

# Put the daemon find_stdiod picked first on PATH, so every 'sealgate-stdiod'
# this script runs (and command -v, for owner and version) is that one.
adopt_stdiod() {
  local bin dir
  bin="$(find_stdiod)"
  [ -n "$bin" ] || return 0
  [ "$(command -v sealgate-stdiod 2>/dev/null || true)" = "$bin" ] && return 0
  dir="$(dirname "$bin")"
  PATH="$dir:$PATH"
  vlog "using the daemon at $bin"
}

stdiod_owner() {
  local mine="$HOME/.local/bin/sealgate-stdiod" cargo_bin="$HOME/.cargo/bin/sealgate-stdiod"
  local bin
  bin="$(stdiod_active_bin)"
  case "$bin" in
    "")             printf 'none';;
    "$mine")        printf 'oneliner';;
    "$cargo_bin")   printf 'source';;
    # macOS: inside the app bundle. Linux: the AppImage copies it out to a
    # stable path (packages/desktop/src/main/runtime/stdiodBinary.ts).
    *.app/Contents/*|"$HOME/.local/share/sealgate/bin/"*) printf 'desktop';;
    *)              printf 'other';;
  esac
}

# The fix line for an outdated daemon this script does not own.
stdiod_update_hint() {
  case "$1" in
    oneliner) printf 'run: %s update' "$PROG";;
    desktop)  printf 'update the SealGate desktop app (menu bar > Check for Updates); it ships the daemon at the same version';;
    source)   printf 'rebuild it from an up-to-date checkout: %s install --from-source' "$PROG";;
    *)        printf 'it is not managed by this script (%s); update it the way it was installed' "$(stdiod_active_bin)";;
  esac
}

# Records how the daemon got here, next to its config. The channel is the
# tag's own (a pinned -beta tag is beta whatever the channel flags say). Read by later runs and
# by the daemon itself (it reports the install source to the backend, so the
# dashboard can tell an outdated device how to update).
write_install_receipt() {
  local tag="$1" bin="$2" dir channel=stable
  [ "$DRY_RUN" -eq 1 ] && return 0
  # Not inline in a $( ): macOS bash 3.2 cannot parse a case pattern's lone ')'
  # inside a command substitution, and the receipt was then never written.
  case "$tag" in *-beta.*) channel=beta ;; esac
  dir="$(dirname "$(stdiod_config)")"
  mkdir -p "$dir" 2>/dev/null || return 0
  printf '{"source":"oneliner","tag":"%s","version":"%s","channel":"%s","repo":"%s","bin":"%s","script_url":"%s","installed_at":"%s"}\n' \
    "$(json_escape "$tag")" "$(json_escape "$(tag_version "$tag")")" \
    "$channel" \
    "$(json_escape "$STDIOD_REPO")" "$(json_escape "$bin")" "$(json_escape "$SCRIPT_URL")" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$dir/install-receipt.json" 2>/dev/null || true
}

# Called by ensure_stdiod_bin when a daemon is already installed: brings one
# this script owns to the target release, and only reports on the others.
# A failed version lookup keeps the installed daemon; 'install' is not the
# place to fail on a GitHub outage.
STDIOD_UPGRADED=0
ensure_stdiod_current() {
  local owner installed want
  owner="$(stdiod_owner)"
  installed="$(stdiod_installed_version)"
  if [ "$FROM_SOURCE" -eq 1 ]; then
    # --from-source is how a cargo-built daemon updates (stdiod_update_hint
    # says so): rebuild it from this checkout. The copy any other installer
    # owns is not this flag's to replace.
    if [ "$owner" != "source" ]; then
      ok "sealgate-stdiod ${installed:-?} (${owner} install; --from-source only rebuilds a cargo-built daemon, so this one is left as is)"
      return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      info "would rebuild sealgate-stdiod ${installed:-?} from this checkout (cargo install)"
      return 0
    fi
    info "rebuilding sealgate-stdiod ${installed:-?} from this checkout"
    build_stdiod_from_source
    STDIOD_UPGRADED=1
    return 0
  fi
  if [ "$owner" != "oneliner" ]; then
    ok "sealgate-stdiod ${installed:-?} (${owner} install; this script leaves it as is)"
    return 0
  fi
  resolve_stdiod_target_tag
  if [ -z "$STDIOD_TARGET_TAG" ]; then
    warn "could not look up the newest $(stdiod_channel_name) release; keeping sealgate-stdiod ${installed:-?}"
    return 0
  fi
  want="$(tag_version "$STDIOD_TARGET_TAG")"
  if ! version_newer "$installed" "$want"; then
    ok "$(stdiod_current_line "$installed" "$want")"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    info "would update sealgate-stdiod ${installed:-?} -> $want"
    return 0
  fi
  info "updating sealgate-stdiod ${installed:-?} -> $want"
  install_stdiod_prebuilt \
    || die "could not update sealgate-stdiod to $STDIOD_TARGET_TAG (see the warnings above); ${installed:-the old version} is still installed" \
           "retry, or pin a release with --stdiod-tag <tag> (list them: $PROG tags)"
  STDIOD_UPGRADED=1
}

# "is current", or, for a local build ahead of every release, says so: the
# script never moves a daemon to an older version.
stdiod_current_line() {
  if [ "$1" = "$2" ]; then
    printf 'sealgate-stdiod %s is current' "$1"
  else
    printf 'sealgate-stdiod %s is newer than the newest %s release (%s); left as is' "$1" "$(stdiod_channel_name)" "$2"
  fi
}

# Restart the supervised daemon onto a freshly swapped binary, if it is
# supervised at all. The unit runs ~/.local/bin/sealgate-stdiod by path, so the
# new file is picked up on restart without re-registering anything.
restart_stdiod_if_supervised() {
  local st
  sealgate-stdiod status >/dev/null 2>&1 && st=0 || st=$?
  [ "$st" -eq 4 ] && { info "no supervisor unit yet; 'install' registers one"; return 1; }
  [ "$DRY_RUN" -eq 0 ] && rm -f "$(stdiod_state)"
  run sealgate-stdiod restart || die "sealgate-stdiod restart failed" "check: sealgate-stdiod logs --follow"
  ok "daemon restarted"
  return 0
}

# Build sealgate-stdiod locally. Only ever reached via --from-source: this is
# the path with real prerequisites (Rust, a C toolchain for `ring`'s crypto, and
# a checkout of this repo), so it must never happen to someone who just ran the
# one-liner.
build_stdiod_from_source() {
  local fix="drop --from-source to download the prebuilt binary instead"
  local stdiod_src; stdiod_src="$(dirname "$0")/../crates/sealgate-stdiod"
  [ -f "$stdiod_src/Cargo.toml" ] \
    || die "--from-source needs a checkout, and there is none at $stdiod_src" \
           "clone it and run the script from there: git clone https://github.com/$STDIOD_REPO && bash app/crates/stdiod/scripts/install-beeper.sh install --from-source"
  # `ring` compiles C, which rustup does not provide a compiler for. Checking
  # here turns a confusing linker error minutes into the build into an
  # actionable message before cargo starts.
  if [ "$(uname -s)" = "Darwin" ] && ! xcrun --find cc >/dev/null 2>&1; then
    die "--from-source needs a C toolchain (the 'ring' crate compiles C) and the Xcode Command Line Tools are missing" \
      "install them: xcode-select --install"
  fi
  ensure_rust
  step "building sealgate-stdiod from source (cargo install; takes a few minutes)"
  cargo install --path "$stdiod_src" || die "cargo install failed" "$fix"
  command -v sealgate-stdiod >/dev/null 2>&1 \
    || die "'sealgate-stdiod' still not on PATH after cargo install" \
           "ensure ~/.cargo/bin is on PATH, then re-run: $PROG install"
  ok "built and installed sealgate-stdiod from source"
}

# One entry point for getting the binary, honoring the shared consent model.
#
# Download-only by default. A failed download does NOT fall through to a build:
# the whole point of the one-liner is that it needs no Rust and no checkout, so
# an automatic fallback would spring a multi-minute toolchain install on someone
# who never asked for one. It fails instead, naming --from-source.
ensure_stdiod_bin() {
  if command -v sealgate-stdiod >/dev/null 2>&1; then
    ensure_stdiod_current
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ "$FROM_SOURCE" -eq 1 ]; then
      info "dep 'sealgate-stdiod' missing; would build it from source (needs Rust + a C toolchain + a checkout)"
    else
      info "dep 'sealgate-stdiod' missing; would download the prebuilt release binary (no Rust needed)"
    fi
    return 0
  fi
  local fix="re-run with --install-deps"
  if [ "$INSTALL_DEPS" -eq 0 ] && [ "$INTERACTIVE" -eq 0 ]; then
    die "'sealgate-stdiod' is not installed" "$fix"
  fi
  if [ "$FROM_SOURCE" -eq 1 ]; then
    confirm "sealgate-stdiod is missing. Build it from source now (needs Rust and a few minutes)?" \
      || die "declined; 'sealgate-stdiod' not installed" "$fix"
    build_stdiod_from_source
    return 0
  fi
  confirm "sealgate-stdiod is missing. Download the prebuilt release binary now?" \
    || die "declined; 'sealgate-stdiod' not installed" "$fix"
  install_stdiod_prebuilt && return 0
  die "could not install a prebuilt sealgate-stdiod (see the warnings above)" \
    "check https://github.com/$STDIOD_REPO/releases for an asset matching $(uname -s)/$(uname -m), pin one with --stdiod-tag <tag>, or build locally: $PROG install --install-deps --from-source"
}

ensure_deps() {
  step "Checking prerequisites"
  require_supported_platform
  # node/npx comes from a userspace Node.js download (no brew, no sudo, no
  # password), so a machine without Homebrew still gets the whole SealGate side
  # wired without a single admin prompt. brew is bootstrapped later only for the
  # Beeper cask, next to the Beeper steps that need a human anyway.
  ensure_node
  # No Deno: @beeper/mcp-remote only proxies to Beeper's built-in MCP server.
  # The Deno sandbox was a @beeper/desktop-mcp `execute` tool requirement.
  ensure_stdiod_bin
  if [ "$DRY_RUN" -eq 1 ]; then
    info "deps: preview only (nothing was installed)"
  else
    ok "npx and sealgate-stdiod present"
  fi
}

# ---------------------------------------------------------------------------
# Step A: Beeper Desktop app + its MCP endpoint
# ---------------------------------------------------------------------------
# The Beeper Client API is local-only, so every URL that later receives an
# Authorization: Bearer header (the API base and the userinfo endpoint) must
# resolve to a loopback host. This blocks a hostile BEEPER_API_URL or a
# userinfo_endpoint injected into the well-known document from turning token
# discovery into a leak of every scraped candidate to a remote server.
is_loopback_url() {
  local host
  host="$(printf '%s' "$1" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##; s#/.*$##; s#:[0-9]+$##')"
  case "$host" in
    127.0.0.1|localhost|"[::1]"|::1) return 0;;
    *) return 1;;
  esac
}

# Echo the first reachable Beeper Desktop API base URL, or nothing (exit 1).
# The app answers on 127.0.0.1:23373 by default; it may also bind IPv6 ([::1])
# or scan 23373-23378. BEEPER_API_URL overrides the probe (loopback only).
beeper_api_base() {
  local wk="/.well-known/oauth-authorization-server" code h p url
  if [ -n "${BEEPER_API_URL:-}" ]; then
    if is_loopback_url "$BEEPER_API_URL"; then
      code="$(curl -s -m 3 -o /dev/null -w '%{http_code}' "${BEEPER_API_URL}${wk}" 2>/dev/null || true)"
      [ -n "$code" ] && [ "$code" != "000" ] && { printf '%s' "$BEEPER_API_URL"; return 0; }
    else
      warn "ignoring non-loopback BEEPER_API_URL ($BEEPER_API_URL); the Beeper Client API is local-only"
    fi
  fi
  for h in 127.0.0.1 localhost "[::1]"; do
    for p in 23373 23374 23375 23376 23377 23378; do
      url="http://$h:$p"
      code="$(curl -s -m 2 -o /dev/null -w '%{http_code}' "${url}${wk}" 2>/dev/null || true)"
      [ -n "$code" ] && [ "$code" != "000" ] && { printf '%s' "$url"; return 0; }
    done
  done
  return 1
}

# Sets MCP_ENDPOINT (the full /v0/mcp URL) when Beeper answers on a base other
# than the proxy's built-in default (http://localhost:23373), so the proxy must
# be told where to connect; leaves it empty when the default works or Beeper is
# down. The headless `beeper` server commonly lands on 23374, which the probe
# finds but the proxy would never try on its own.
MCP_ENDPOINT=""
resolve_mcp_endpoint() {
  MCP_ENDPOINT=""
  local base
  base="$(beeper_api_base 2>/dev/null)" || return 0
  case "$base" in
    http://127.0.0.1:23373|http://localhost:23373) ;;
    *) MCP_ENDPOINT="$base/v0/mcp";;
  esac
}

# Echo the installed Beeper Desktop bundle path on macOS, or nothing (exit 1).
# The Homebrew cask installs "Beeper Desktop.app"; older manual installs may
# be named "Beeper.app".
beeper_desktop_app() {
  local d
  for d in "/Applications/Beeper Desktop.app" "$HOME/Applications/Beeper Desktop.app" \
           "/Applications/Beeper.app" "$HOME/Applications/Beeper.app"; do
    [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  done
  return 1
}

# Offer to install Beeper Desktop via the Homebrew cask (macOS only; the cask
# needs macOS 12+). Shared consent model (--install-deps or --interactive to
# attempt, confirmed unless --yes), but NON-FATAL throughout:
# install can still wire the whole SealGate side with Beeper absent, so every
# failure path prints the manual action and returns 1 instead of dying.
install_beeper_desktop() {
  local fix="install Beeper Desktop: brew install --cask beeper   (or https://www.beeper.com/download)"
  if ! { [ "$INSTALL_DEPS" -eq 1 ] || [ "$INTERACTIVE" -eq 1 ]; } \
     || ! { [ "$ASSUME_YES" -eq 1 ] || [ "$INTERACTIVE" -eq 1 ]; }; then
    todo "$fix, then re-run: $PROG install"
    return 1
  fi
  confirm "Beeper Desktop is not installed. Install it now via: brew install --cask beeper" \
    || { todo "$fix, then re-run: $PROG install"; return 1; }
  # Bootstrap Homebrew if it is missing (macOS), so a machine without brew can
  # still auto-install the cask instead of stopping here.
  ensure_homebrew \
    || { warn "Homebrew not available; cannot auto-install Beeper Desktop"; todo "$fix"; return 1; }
  step "installing Beeper Desktop via: brew install --cask beeper"
  if ! brew install --quiet --cask beeper; then
    warn "brew install --cask beeper failed (the cask needs macOS 12+)"
    todo "$fix"
    return 1
  fi
  # brew can exit 0 with the cask recorded but the .app never placed (a staged
  # or interrupted install leaves an empty Caskroom dir). Check the artifact,
  # not the exit code.
  local app
  if ! app="$(beeper_desktop_app)"; then
    warn "brew reported success but Beeper Desktop.app is not in /Applications"
    todo "reinstall it: brew reinstall --cask beeper   (or https://www.beeper.com/download)"
    return 1
  fi
  ok "installed Beeper Desktop: $app"
  return 0
}

# Non-fatal: if Beeper Desktop is not answering we still wire the automatable
# SealGate side and print the exact action, so `install` makes progress instead of
# stopping the operator at the first prerequisite. On macOS this also offers to
# install the app itself (consent-gated) and opens it so the operator can sign
# in; signing in and linking chats stay human steps by nature.
# Poll the Beeper client API for up to N seconds. Echoes the base URL when it
# comes up. beeper_api_base returns fast when nothing is listening.
wait_beeper_api() {
  local deadline=$(( SECONDS + $1 )) base
  while [ "$SECONDS" -lt "$deadline" ]; do
    base="$(beeper_api_base 2>/dev/null)" && { printf '%s' "$base"; return 0; }
    sleep 2
  done
  return 1
}

# A terminal to ask on. `curl ... | bash` gives the script the pipe as stdin,
# so questions go through /dev/tty, which a CI or agent run does not have.
have_tty() { [ "$DRY_RUN" -eq 0 ] && { : </dev/tty; } 2>/dev/null; }

# Quit Beeper Desktop ($1, the .app), wait for it to be gone, and open it
# again. A request made during Beeper's first-run setup never shows, and only
# a fresh start clears it. Waiting matters: Beeper refuses to start while the
# old instance is still exiting.
restart_beeper_app() {
  local app="$1" main i
  main="$app/Contents/MacOS/"
  info "restarting Beeper"
  osascript -e "quit app \"$(basename "$app" .app)\"" >/dev/null 2>&1 || true
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    pgrep -f "$main" >/dev/null 2>&1 || break
    # Asked politely for 5s; after that it is stuck (on a dialog, say).
    [ "$i" -eq 10 ] && pkill -f "$main" 2>/dev/null
    sleep 0.5
  done
  open "$app" 2>/dev/null
}

ensure_beeper_desktop() {
  step "Beeper Desktop"
  if [ "$DRY_RUN" -eq 1 ]; then
    info "would look for Beeper Desktop.app in /Applications and ~/Applications"
    info "would probe 127.0.0.1:23373-23378 for the Beeper Client API"
    info "if either is missing on macOS: would offer 'brew install --cask beeper' and open the app"
    return 0
  fi

  # Report the app and the API separately. They are independent: an installed
  # app says nothing about the API (MCP is off by default), and a headless
  # 'beeper' server answers the API with no app at all.
  local app="" base=""
  app="$(beeper_desktop_app)" || true
  if [ -n "$app" ]; then
    ok "app:        $app"
  else
    warn "app:        Beeper Desktop.app not found in /Applications or ~/Applications"
  fi

  base="$(beeper_api_base)" || true
  if [ -n "$base" ]; then
    ok "client API: responding at $base"
    BEEPER_READY=1
  else
    warn "client API: no response on 127.0.0.1:23373-23378"
  fi

  [ -n "$base" ] && return 0

  case "$(uname -s)" in
    Darwin)
      # Beeper creates this on its first start. Without it, this run is the
      # first, and Beeper's first-run setup will swallow SealGate's request.
      local fresh=0
      [ -d "$HOME/Library/Application Support/BeeperTexts" ] || fresh=1
      # Install first if needed, then re-read the path: opening by bundle name
      # fails silently if the cask ever ships a different display name.
      if [ -z "$app" ] && install_beeper_desktop; then
        app="$(beeper_desktop_app)" || app=""
      fi
      if [ -n "$app" ] && [ "$fresh" -eq 1 ] && have_tty; then
        info "opening $app"
        open "$app" 2>/dev/null
        todo "finish setting up Beeper: sign in, then turn on Settings > Developers > MCP"
        printf '   press Enter here when that is done (Beeper restarts once so it can show SealGate'"'"'s request) ' >/dev/tty
        read -r _ </dev/tty || true
        restart_beeper_app "$app"
        info "waiting up to 60s for the client API"
        if base="$(wait_beeper_api 60)"; then
          ok "client API: responding at $base"
          BEEPER_READY=1
          return 0
        fi
      elif [ -n "$app" ]; then
        info "opening $app"
        if open "$app" 2>/dev/null && [ "$BEEPER_WAIT" -gt 0 ]; then
          # An app that is already signed in with MCP on comes up in seconds.
          # Waiting here lets preauth run in this same pass.
          info "waiting up to ${BEEPER_WAIT}s for the client API"
          if base="$(wait_beeper_api "$BEEPER_WAIT")"; then
            ok "client API: responding at $base"
            BEEPER_READY=1
            return 0
          fi
        fi
      fi
      todo "in Beeper Desktop: sign in (create the account if needed), then enable Settings > Developers > MCP"
      todo "link the chats you want (WhatsApp / Telegram / ...) in Beeper"
      info "once MCP is enabled, re-run '$PROG install' (idempotent) or '$PROG preauth' to finish the Beeper side"
      ;;
    *)
      todo "start Beeper: the Desktop app (https://www.beeper.com/download), or a headless server via 'beeper setup --server --install'"
      todo "link the chats you want (WhatsApp / Telegram / ...) in Beeper"
      ;;
  esac
  info "@beeper/mcp-remote proxies this local Client API's MCP server, so either the Desktop app or a headless server works"
  warn "continuing to wire the SealGate side; the Beeper child stays idle until Beeper is reachable"
}

# Escape a value for safe interpolation into a JSON string literal. Covers the
# characters JSON forbids raw: backslash (first), double-quote, and the common
# controls. Keeps --json output valid even when a label or backend contains
# quotes or backslashes.
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# The daemon's 'beeper' child may have started while the approval below was
# pending. That child then defers to ours for the approval and freezes when
# ours exits, so every mount times out. Restarting the daemon gives it a fresh
# child that finds the approval already saved.
restart_daemon_after_grant() {
  command -v sealgate-stdiod >/dev/null 2>&1 || return 0
  # Skip only when no supervisor unit is installed (exit 4); `restart` copes
  # with a unit whose run state cannot be read.
  local st
  sealgate-stdiod status >/dev/null 2>&1 && st=0 || st=$?
  [ "$st" -eq 4 ] && return 0
  if sealgate-stdiod restart >/dev/null 2>&1; then
    ok "restarted the daemon so it connects to Beeper with the approval"
  else
    warn "could not restart the daemon"
    todo "run: sealgate-stdiod restart"
  fi
}

# Echo every descendant pid of $1 (children first, then theirs).
descendant_pids() {
  local c
  for c in $(pgrep -P "$1" 2>/dev/null || true); do
    echo "$c"
    descendant_pids "$c"
  done
}

# Stop the OAuth probe ($1, the npx proxy) and everything it spawned, and wait
# until they are gone. npx runs the proxy as a child, so killing $1 alone can
# leave it alive; a daemon restarted while it lives gets a child that defers
# to it for the approval and freezes when it exits. $2 is the feeder sleep
# holding the proxy's stdin; ending it gives the proxy EOF. Bounded: TERM,
# up to 5s to exit, then KILL.
stop_probe() {
  local pid="$1" feeder="$2" pids p i alive
  pids="$pid $(descendant_pids "$pid")"
  [ -n "$feeder" ] && kill "$feeder" 2>/dev/null || true
  # shellcheck disable=SC2086 # word splitting of the pid list is intended
  kill $pids 2>/dev/null || true
  for i in 1 2 3 4 5; do
    alive=0
    for p in $pids; do kill -0 "$p" 2>/dev/null && alive=1; done
    [ "$alive" -eq 0 ] && return 0
    sleep 1
  done
  # shellcheck disable=SC2086
  kill -9 $pids 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Step 5 / C: prime the Beeper OAuth grant
# ---------------------------------------------------------------------------
# @beeper/mcp-remote authenticates to Beeper's MCP server with the MCP OAuth
# flow: on first connect Beeper raises an approve/deny prompt (in the Desktop
# app; a headless server prints an approval URL) and caches the grant locally
# for later spawns (same $HOME, so the daemon's child reuses it). Priming here
# surfaces the prompt while a human is watching the install, instead of the
# daemon's first spawn stalling on an unseen dialog. Mechanism: spawn the
# proxy, send one MCP initialize over stdio, and poll for a reply; the proxy
# only answers once the grant exists.
# Ports browsers refuse to open (the Fetch spec's "bad ports") within the range
# the proxy picks its OAuth callback port from (3335-49150). The proxy derives
# the port from a hash of the Beeper URL, and http://127.0.0.1:23373/v0/mcp
# lands on 6669, so the browser never reaches the callback.
BLOCKED_PORTS=" 3659 4045 4190 5060 5061 6000 6566 6665 6666 6667 6668 6669 6679 6697 10080 "
# The proxy's own default; passing it explicitly keeps the same cached grant.
DEFAULT_MCP_URL="http://localhost:23373/v0/mcp"

port_blocked() { case "$BLOCKED_PORTS" in *" $1 "*) return 0 ;; esac; return 1; }
port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# The first port after $1 a browser opens and nothing listens on.
safe_callback_port() {
  local p=$(($1 + 1))
  while port_blocked "$p" || port_in_use "$p"; do p=$((p + 1)); done
  printf '%s' "$p"
}

# Start the proxy in the background with one MCP initialize on stdin; sets
# $pid. $1 is a callback port to force, or empty to let the proxy choose. The
# sleep holds stdin open while OAuth completes and its pid is recorded so
# teardown can end it. BEEPER_DESKTOP_BASE_URL is dropped: the daemon's child
# runs without it, and a grant cached for another URL would not reach it.
start_oauth_probe() {
  : >"$dir/out"; : >"$dir/err"
  if [ -n "$1" ]; then
    { printf '%s\n' "$init"; sleep "$OAUTH_WAIT" & echo $! >"$dir/feeder.pid"; wait; } 2>/dev/null \
      | env -u BEEPER_DESKTOP_BASE_URL npx -y "$MCP_PKG" "${MCP_ENDPOINT:-$DEFAULT_MCP_URL}" "$1" \
        >"$dir/out" 2>"$dir/err" &
  else
    # ${MCP_ENDPOINT:+...} expands to nothing when unset, so the proxy keeps its
    # built-in default; the guarded form stays safe under bash 3.2's set -u.
    { printf '%s\n' "$init"; sleep "$OAUTH_WAIT" & echo $! >"$dir/feeder.pid"; wait; } 2>/dev/null \
      | env -u BEEPER_DESKTOP_BASE_URL npx -y "$MCP_PKG" ${MCP_ENDPOINT:+"$MCP_ENDPOINT"} \
        >"$dir/out" 2>"$dir/err" &
  fi
  pid=$!
  # Out of the job table: teardown kills it, and bash would report each kill.
  disown 2>/dev/null || true
}

prime_oauth_grant() {
  step "Allow SealGate to use Beeper"
  if [ "$DRY_RUN" -eq 1 ]; then
    info "would run 'npx -y $MCP_PKG', send an MCP initialize, and wait up to ${OAUTH_WAIT}s for the grant"
    return 0
  fi
  if ! beeper_api_base >/dev/null 2>&1; then
    warn "skipping: the Beeper Client API is not reachable, so there is nothing to authorize yet"
    todo "once Beeper is running with MCP enabled, run: $PROG preauth"
    return 0
  fi
  resolve_mcp_endpoint
  [ -n "$MCP_ENDPOINT" ] && info "Beeper answers on a non-default port; pointing the proxy at $MCP_ENDPOINT"
  if [ -n "${BEEPER_DESKTOP_BASE_URL:-}" ]; then
    warn "ignoring BEEPER_DESKTOP_BASE_URL ($BEEPER_DESKTOP_BASE_URL): SealGate's background service does not see it"
    todo "remove it from your shell profile so other tools agree with SealGate"
  fi
  local dir init pid waited=0 auth_url="" port="" forced=""
  dir="$(mktemp -d "${TMPDIR:-/tmp}/install-beeper.XXXXXX")"
  init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"install-beeper","version":"1.0.0"}}}'
  start_oauth_probe ""
  todo "Beeper is opening a pop-up asking you to allow access. Click Allow."
  info "if you don't see the Beeper approval pop-up, check whether it is behind other windows"
  info "waiting up to ${OAUTH_WAIT}s"
  while [ "$waited" -lt "$OAUTH_WAIT" ]; do
    grep -q '"result"' "$dir/out" 2>/dev/null && break
    # A callback port the browser blocks fails every time, so restart on one it
    # opens. The proxy then drops its old registration and keeps the new port
    # for later runs, the daemon's included.
    if [ -z "$forced" ]; then
      port="$(sed -nE 's/.*(callback|client) port: ([0-9]+).*/\2/p' "$dir/err" 2>/dev/null | head -n1 || true)"
      if [ -n "$port" ] && port_blocked "$port"; then
        forced="$(safe_callback_port "$port")"
        warn "Beeper's sign-in picked port $port, which browsers block; retrying on port $forced"
        stop_probe "$pid" "$(cat "$dir/feeder.pid" 2>/dev/null || true)"
        start_oauth_probe "$forced"
        auth_url=""
      fi
    fi
    kill -0 "$pid" 2>/dev/null || break
    if [ "$waited" -gt 0 ] && [ $((waited % 30)) -eq 0 ]; then
      info "still waiting for you to click Allow in the Beeper pop-up ($((OAUTH_WAIT - waited))s left)"
    fi
    # Surface the authorization URL as soon as the proxy prints it: on a
    # headless server there is no Desktop dialog, so this URL is the only way
    # to approve. Print it once. The trailing || true keeps a no-match grep
    # (status 1) from killing the script under set -e + pipefail.
    if [ -z "$auth_url" ]; then
      auth_url="$(grep -oE 'https?://[^[:space:]"'\'']*authorize[^[:space:]"'\'']*' "$dir/err" 2>/dev/null | head -n1 || true)"
      [ -n "$auth_url" ] && todo "no prompt? open this URL in a browser to approve: $auth_url"
    fi
    sleep 1; waited=$((waited + 1))
  done
  stop_probe "$pid" "$(cat "$dir/feeder.pid" 2>/dev/null || true)"
  if grep -q '"result"' "$dir/out" 2>/dev/null; then
    if [ "$waited" -le 3 ] && [ -z "$forced" ]; then
      ok "MCP handshake completed immediately (grant already cached)"
    else
      ok "OAuth grant approved; the MCP handshake completed"
    fi
    rm -rf "$dir"
    restart_daemon_after_grant
    return 0
  fi
  # Beeper may have swallowed the request (its first-run setup does): a fresh
  # start shows it. Asked, not done: restarting closes the person's Beeper.
  local bapp="" ans=""
  if [ "$PREAUTH_RETRIED" -eq 0 ] && [ "$(uname -s)" = Darwin ] && bapp="$(beeper_desktop_app)" && have_tty; then
    printf '   Beeper did not show the request? Restart Beeper and ask again? [Y/n] ' >/dev/tty
    read -r ans </dev/tty || ans=n
    if [ "$ans" != "n" ] && [ "$ans" != "N" ]; then
      rm -rf "$dir"
      PREAUTH_RETRIED=1
      restart_beeper_app "$bapp"
      wait_beeper_api 60 >/dev/null || true
      prime_oauth_grant
      return $?
    fi
  fi
  warn "you didn't allow access in Beeper within ${OAUTH_WAIT}s, so SealGate can't read your Beeper chats yet"
  info "the pop-up was probably hidden behind your other windows"
  todo "to try again, run this and click Allow when the pop-up appears:"
  log ""
  log "    $PROG preauth"
  log ""
  # The proxy's stderr ends in a stack trace; show its error lines, not frames.
  local detail
  detail="$(grep -vE '^[[:space:]]*(at |\{|\}|[A-Za-z]+: undefined|$)' "$dir/err" 2>/dev/null | tail -n 2 | tr '\n' ' ' || true)"
  [ -n "$detail" ] && info "technical detail: $detail"
  rm -rf "$dir"
  return 0
}

# ---------------------------------------------------------------------------
# Shared: is SERVER_NAME already an approved server bound to this device?
# ---------------------------------------------------------------------------
# Single definition of the script's idempotency contract, used by install and
# doctor. Prefers a precise jq match on the server name; falls back to a raw
# substring grep when jq is absent.
server_registered() {
  command -v sealgate-stdiod >/dev/null 2>&1 || return 1
  local json; json="$(sd server list --json 2>/dev/null || true)"
  [ -n "$json" ] || return 1
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" | jq -e --arg n "$SERVER_NAME" 'any(.. | objects; .name? == $n)' >/dev/null 2>&1
  else
    printf '%s' "$json" | grep -q "\"$SERVER_NAME\""
  fi
}

# ---------------------------------------------------------------------------
# Step 2 + 3: authorize this device and supervise the daemon
# ---------------------------------------------------------------------------
stdiod_root() { printf '%s' "$HOME/.config/sealgate-stdiod"; }

# Set SG_PROFILE to the stdiod profile for SG_BACKEND: the one already signed
# in to it, or the fixed name for the backend (dashboard.sealgate.ai ->
# release, beeper.sealgate.ai -> beeper). stdiod owns that table. A daemon
# from before profiles cannot answer, and the script then uses the single
# sign-in in the config root as it always did.
PROFILE_OK=0
resolve_profile() {
  [ "$PROFILE_OK" -eq 1 ] && return 0
  # The profile asked for (baked, --sg-profile, SG_PROFILE), kept apart from
  # SG_PROFILE so a later call can still use it after a failed one.
  [ -n "${SG_PROFILE_WANTED+x}" ] || SG_PROFILE_WANTED="$SG_PROFILE"
  command -v sealgate-stdiod >/dev/null 2>&1 || return 0
  # Ask stdiod even when the profile is known: any of its commands first moves
  # a sign-in an older version left in the config root into its profile, so
  # the checks that read the files below find it there. A failure means a
  # stdiod from before profiles: it has only the root sign-in, and it rejects
  # --profile. Not cached, so the binary this script installs next is asked.
  local name
  if name="$(sealgate-stdiod profiles --name-for "$SG_BACKEND" 2>/dev/null)" && [ -n "$name" ]; then
    PROFILE_OK=1
    SG_PROFILE="${SG_PROFILE_WANTED:-$name}"
  else
    SG_PROFILE=""
  fi
}

# The folder of this script's sign-in: its profile, or the config root.
stdiod_dir() {
  resolve_profile
  if [ -n "$SG_PROFILE" ]; then printf '%s/profiles/%s' "$(stdiod_root)" "$SG_PROFILE"
  else stdiod_root; fi
}

# sealgate-stdiod for this script's profile. Before the subcommand: a global
# flag there cannot run into a subcommand's trailing arguments.
sd() {
  resolve_profile
  if [ -n "$SG_PROFILE" ]; then sealgate-stdiod --profile "$SG_PROFILE" "$@"
  else sealgate-stdiod "$@"; fi
}

stdiod_config() { printf '%s' "${SEALGATE_STDIOD_CONFIG:-$(stdiod_dir)/config.toml}"; }
stdiod_state() { printf '%s' "${SEALGATE_STDIOD_STATE:-$(stdiod_dir)/state.json}"; }

# True when config already holds a client credential from a prior browser login.
# Says nothing about whether that credential still WORKS - see
# stdiod_credential_state.
stdiod_logged_in() {
  local f; f="$(stdiod_config)"
  # A browser sign-in saves client_access_token; the desktop app signs the
  # daemon in with an API key (api_key). Either one is a sign-in.
  # An empty value is no credential (the daemon ignores one too). TOML keys
  # are case-sensitive; a string is "basic" or 'literal'.
  [ -f "$f" ] && grep -qE "^[[:space:]]*(client_access_token|api_key)[[:space:]]*=[[:space:]]*(\"[^\"]+\"|'[^']+')" "$f" 2>/dev/null
}

# Cached result of stdiod_credential_state. Cleared after a successful login so
# a re-probe reflects the new credential.
STDIOD_CRED_STATE=""

# Echo the real state of the saved credential, one of:
#
#   absent   no credential in config - never logged in, or config was wiped
#   live     the backend accepted it
#   dead     the backend rejected it (401): expired, revoked, or the device was
#            removed by an admin
#   unknown  the check itself could not run (backend unreachable, no binary) -
#            NOT evidence of anything about the credential
#
# `dead` is the state that used to be invisible. Presence of the token in
# config.toml was treated as proof of authorization, so a revoked credential
# reported as authorized while every backend call 401'd, and the failure
# surfaced downstream as "server not approved yet" - pointing at the dashboard
# instead of at `--relogin`, which is the only thing that fixes it.
#
# `unknown` is deliberately distinct from `dead`: an offline machine must not be
# told its credential was revoked, and must not be pushed into a browser login
# that cannot succeed either.
stdiod_credential_state() {
  if [ -n "$STDIOD_CRED_STATE" ]; then printf '%s' "$STDIOD_CRED_STATE"; return 0; fi
  local out
  if ! stdiod_logged_in; then
    STDIOD_CRED_STATE="absent"
  elif ! command -v sealgate-stdiod >/dev/null 2>&1; then
    STDIOD_CRED_STATE="unknown"
  elif out="$(sd server list --json 2>&1)"; then
    STDIOD_CRED_STATE="live"
  elif printf '%s' "$out" | grep -qiE '\b401\b|unauthorized|invalid[-_ ]?token|token (expired|revoked)'; then
    STDIOD_CRED_STATE="dead"
  else
    # Some other failure - DNS, TLS, proxy, backend 5xx. Report it under
    # --verbose; the step that actually needs the backend will fail with a
    # better message than a guess made here.
    vlog "credential check inconclusive: $(printf '%s' "$out" | tail -n 1)"
    STDIOD_CRED_STATE="unknown"
  fi
  printf '%s' "$STDIOD_CRED_STATE"
}

# Echo the backend_url persisted in config (trailing slash stripped), or nothing.
# Before the profile is known (resolve_backend, at startup): the only profile
# when there is exactly one, else a sign-in still in the config root.
stdiod_saved_backend() {
  local f
  if [ -n "$SG_PROFILE" ] || [ -n "${SEALGATE_STDIOD_CONFIG:-}" ]; then
    f="$(stdiod_config)"
  else
    set -- "$(stdiod_root)"/profiles/*/config.toml
    if [ "$#" -eq 1 ] && [ -f "$1" ]; then f="$1"; else f="$(stdiod_root)/config.toml"; fi
  fi
  [ -f "$f" ] || return 0
  sed -n 's/^[[:space:]]*backend_url[[:space:]]*=[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' \
    "$f" 2>/dev/null | head -n1 | sed 's:/*$::'
}

# When no backend was given explicitly, follow the one this device is already
# authorized to (from stdiod config) instead of the release default. Stops
# commands from silently targeting the wrong environment.
# The device is signed in to one backend and this run asked for another. Says
# what asked, since the fix depends on it: a flag can be dropped, a script
# fetched from a dashboard cannot.
backend_mismatch() {
  local saved="$1" keep
  case "$SG_BACKEND_FROM" in
    baked)      keep="use the general installer instead, which keeps ${saved}: curl -fsSL https://sealgate.ai/install-beeper.sh | bash" ;;
    SG_BACKEND) keep="unset SG_BACKEND to keep ${saved}" ;;
    *)          keep="drop ${SG_BACKEND_FROM:---sg-backend} to keep ${saved}" ;;
  esac
  local asked="${SG_BACKEND_FROM:---sg-backend} asked for ${SG_BACKEND}"
  [ "$SG_BACKEND_FROM" = "baked" ] && asked="this installer is for ${SG_BACKEND}"
  die "this device is authorized to ${saved}, but ${asked}" \
    "re-run with --relogin to switch to ${SG_BACKEND}: $PROG install --relogin; or ${keep}"
}

resolve_backend() {
  [ "$SG_BACKEND_SET" -eq 1 ] && return 0
  local saved; saved="$(stdiod_saved_backend)"
  if [ -n "$saved" ] && [ "$saved" != "$SG_BACKEND" ]; then
    SG_BACKEND="$saved"
    info "using the backend this device is authorized to: ${SG_BACKEND} (override with --sg-backend / --demo / --release)"
  fi
}

# Pick the daemon channel to match the backend, unless it was pinned.
#
# The demo backend is fed by the demo release workflow off main, and stable by
# the release branch - so a device pointed at demo wants the -beta daemon, and
# mixing them means running a daemon from a different lineage than the backend
# it talks to. Runs AFTER resolve_backend so it follows a backend inherited
# from the device's saved session too, not just an explicit flag.
#
# Not applied when --stdiod-tag pinned a tag: the tag already names a specific
# build, and second-guessing it would make the pin unreliable.
resolve_stdiod_channel() {
  [ "$STDIOD_CHANNEL_SET" -eq 1 ] && return 0
  [ -n "$STDIOD_TAG" ] && return 0
  case "$SG_BACKEND" in
    *//demo-*|*//*-demo.*)
      STDIOD_PRERELEASE=1
      vlog "demo backend (${SG_BACKEND}): taking the daemon from the demo channel"
      ;;
  esac
}

ensure_stdiod_auth() {
  step "SealGate device authorization (browser)"
  # Built once so the --dry-run preview is the command that would actually run,
  # flags included.
  resolve_profile
  local args=(login --backend "$SG_BACKEND")
  [ -n "$SG_PROFILE" ] && args=(--profile "$SG_PROFILE" "${args[@]}")
  [ "$NO_OPEN" -eq 1 ] && args+=(--no-open)
  [ "$NEW_DEVICE" -eq 1 ] && args+=(--new-device)
  if [ "$DRY_RUN" -eq 1 ]; then
    run sealgate-stdiod "${args[@]}"
    return 0
  fi
  # `dead` falls through to the login below rather than short-circuiting: a
  # revoked credential used to be treated as proof of authorization, so install
  # skipped login, then failed at `server add` with a 401 and told the operator
  # to re-run - which skipped login again, forever. Re-authorizing is the repair,
  # and doing it here is what makes `install` idempotent for this case too.
  local cred="skip"
  [ "$RELOGIN" -eq 0 ] && cred="$(stdiod_credential_state)"
  case "$cred" in
    live|unknown)
      # resolve_backend already adopted the saved backend when no flag named
      # one, so a mismatch here is an explicit --sg-backend disagreeing with
      # the saved session: ambiguous, so stop rather than silently target the
      # wrong backend.
      local saved; saved="$(stdiod_saved_backend)"
      if [ -n "$saved" ] && [ "$saved" != "$SG_BACKEND" ]; then
        backend_mismatch "$saved"
      fi
      if [ "$cred" = "unknown" ]; then
        # Could not reach the backend to check. Logging in again would not work
        # either, so keep the credential and let the next step report the real
        # network error.
        warn "could not verify the saved credential (backend unreachable); using it as-is"
      else
        ok "already authorized on this device (client credential in $(stdiod_config))"
      fi
      return 0
      ;;
    dead)
      warn "the saved credential is expired or revoked (${SG_BACKEND} returned 401)"
      info "re-running the browser device flow to replace it"
      ;;
  esac
  # `sealgate-stdiod login` runs the OAuth device flow: it prints a URL to approve
  # (and opens a browser unless --no-open), then stores a scoped client
  # credential. No API key, no step-up token.
  info "a browser opens to approve this device; on a headless box pass --no-open and open the printed URL elsewhere"
  if ! run sealgate-stdiod "${args[@]}"; then
    die "sealgate-stdiod login failed" "check the backend (${SG_BACKEND}) and complete the browser approval, then re-run: $PROG install"
  fi
  STDIOD_CRED_STATE=""   # a fresh credential: drop the cached probe result
  ok "device authorized to ${SG_BACKEND}"
}

# One top-level string field of the daemon's state.json, or nothing.
# connection_state is "connected", "needs_reauth", ...; last_error is where the
# backend's own explanation lands when a connect is refused (an org with stdio
# servers switched off says "Stdio servers are not enabled for your
# organisation. Contact your admin."), so a stalled connection can name its
# cause instead of just its state. Diagnostic text only: the sed stops at the
# first quote, so an escaped quote inside the value truncates it and JSON
# escapes print raw.
stdiod_state_field() {
  local f; f="$(stdiod_state)"
  [ -f "$f" ] || return 0
  sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -n1
}

# Wait for the daemon to register with the backend. The backend refuses a
# server request until the device has connected, and answers with a 409 that
# looks exactly like a name conflict - so submitting before this is ready sends
# the caller chasing the wrong problem.
wait_stdiod_connected() {
  local deadline=$(( SECONDS + $1 )) st
  while [ "$SECONDS" -lt "$deadline" ]; do
    st="$(stdiod_state_field connection_state)"
    case "$st" in
      connected) return 0;;
      needs_reauth) warn "the daemon's credential was rejected (run: $PROG install --relogin)"; return 1;;
      needs_upgrade) warn "the daemon is too old for this backend; update it"; return 1;;
    esac
    sleep 2
  done
  return 1
}

ensure_stdiod_supervised() {
  step "SealGate tunnel daemon (supervisor)"
  # Drop the old state file first. It describes the PREVIOUS run, and the
  # daemon does not rewrite it until it starts - so a stale "needs_reauth" from
  # a run before this login would be read as a live verdict and abort the wait
  # below while the new daemon was connecting normally. The daemon recreates it
  # on start; `sealgate-stdiod uninstall` removes it for the same reason.
  [ "$DRY_RUN" -eq 0 ] && rm -f "$(stdiod_state)"
  # Recorded as this script's install for its profile, so uninstalling it
  # later leaves other SealGate installs (the desktop app, the other
  # backend's script) and their profiles running.
  resolve_profile
  local install_args=(install)
  [ -n "$SG_PROFILE" ] && install_args=(--profile "$SG_PROFILE" install --installer "oneliner-$SG_PROFILE")
  if ! run sealgate-stdiod "${install_args[@]}"; then
    # The usual cause on macOS is the launchd session domain. The daemon loads
    # into gui/$UID when there is a desktop (Aqua) login and, on recent builds,
    # falls back to user/$UID otherwise so SSH works too. Older builds only try
    # gui/$UID and fail over SSH with error 125 ("Domain does not support
    # specified action"). Either way, having a login session available is the fix.
    local supervisor_fix
    case "$(uname -s)" in
      Darwin) supervisor_fix="the daemon registers with launchd in your login session. Recent builds handle a bare SSH session (they fall back to the user/\$UID domain); if this is an older build, run it from a desktop login instead - open Terminal at the Mac's screen or over Screen Sharing/VNC - then re-run: $PROG install";;
      Linux)  supervisor_fix="Linux needs a logged-in systemd --user session (a bare SSH login often lacks one; try 'loginctl enable-linger \$USER' or log in at the desktop), then re-run: $PROG install";;
      *)      supervisor_fix="ensure the platform's user-level service manager is available, then re-run: $PROG install";;
    esac
    die "sealgate-stdiod install could not register the supervisor unit" "$supervisor_fix"
  fi
  ok "daemon installed and supervised"
  # On macOS 'install' boots the unit out and back in, which already restarts
  # it onto the new binary. systemd's 'enable --now' leaves a running unit
  # alone, so an updated binary there needs an explicit restart.
  if [ "$STDIOD_UPGRADED" -eq 1 ] && [ "$(uname -s)" != "Darwin" ]; then
    run sealgate-stdiod restart || warn "could not restart the daemon onto the new binary; run: sealgate-stdiod restart"
  fi
  [ "$DRY_RUN" -eq 1 ] && return 0
  info "waiting up to ${CONNECT_WAIT}s for the daemon to register with the backend"
  if wait_stdiod_connected "$CONNECT_WAIT"; then
    ok "daemon connected"
    STDIOD_CONNECTED=1
  else
    warn "the daemon has not connected yet (state: $(stdiod_state_field connection_state))"
    local last_err; last_err="$(stdiod_state_field last_error)"
    [ -n "$last_err" ] && warn "the daemon reports: $last_err"
  fi
}

# ---------------------------------------------------------------------------
# Step 4: submit the Beeper stdio server for approval
# ---------------------------------------------------------------------------
# Under device authorization, `server add` submits a request scoped to this
# exact device (POST /api/v1/client/mcp-requests). An org admin approves it once
# in the dashboard; it does not run until then. `server_registered` lists only
# approved servers bound to this device, so we use it as the idempotency check.
# First 3 chars of this device's user id, used to disambiguate a taken server
# name. Empty if the config has no user id (legacy credential).
stdiod_uid_suffix() {
  local f; f="$(stdiod_config)"
  [ -f "$f" ] || return 0
  sed -n 's/^[[:space:]]*authenticated_user_id[[:space:]]*=[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' \
    "$f" 2>/dev/null | head -n1 | cut -c1-3
}

# Submit one server by name. Echoes the CLI output; returns its exit code.
server_add() {
  sd server add "$1" --display-name "Beeper" \
    --command npx --arg=-y --arg="$MCP_PKG" ${MCP_ENDPOINT:+--arg="$MCP_ENDPOINT"} 2>&1
}

# True when the add failed with a 409, which the backend uses for a name that
# is already taken. The CLI prints "<op> returned HTTP <status>" (http.rs) and
# never the response body, so the status line is the only thing to match on.
name_taken() {
  printf '%s' "$1" | grep -qiE 'HTTP 409'
}

# True when the backend approved the server on submission instead of queueing
# it. Whether a device-bound server needs a human is per-deployment, so read the
# backend's answer (`auto_approved` in the response, rendered by the CLI) rather
# than configuring it here. cli/server.rs pins this substring in
# create_result_distinguishes_pending_and_auto_approved.
auto_approved() {
  printf '%s' "$1" | grep -qi 'auto-approved'
}

submit_beeper_server() {
  step "Submitting the Beeper server"
  # The submitted command must carry the endpoint when Beeper sits on a
  # non-default port, or the daemon's child dials 23373 and ECONNREFUSEs.
  resolve_mcp_endpoint
  [ -n "$MCP_ENDPOINT" ] && info "Beeper answers on a non-default port; the server command includes $MCP_ENDPOINT"
  if [ "$DRY_RUN" -eq 1 ]; then
    resolve_profile
    run sealgate-stdiod ${SG_PROFILE:+--profile "$SG_PROFILE"} server add "$SERVER_NAME" --display-name "Beeper" \
      --command npx --arg=-y --arg="$MCP_PKG" ${MCP_ENDPOINT:+--arg="$MCP_ENDPOINT"}
    return 0
  fi

  local suffix alt=""
  suffix="$(stdiod_uid_suffix)"
  [ -n "$suffix" ] && alt="${SERVER_NAME}-${suffix}"

  if server_registered; then
    ok "server '$SERVER_NAME' is already approved and bound to this device"
    return 0
  fi
  # A previous run may have fallen back to the suffixed name; adopt it so
  # re-running does not submit a second server.
  if [ -n "$alt" ] && SERVER_NAME="$alt" server_registered; then
    SERVER_NAME="$alt"
    ok "server '$SERVER_NAME' is already approved and bound to this device"
    return 0
  fi

  # Capture with '&& rc=0 || rc=$?' so a non-zero add does not trip set -e.
  # Use --arg=VALUE: clap rejects a hyphen-leading value in the space form.
  # `tried` is the name the messages below refer to - it may not be SERVER_NAME,
  # which only changes once an add succeeds.
  local out rc tried="$SERVER_NAME"
  out="$(server_add "$tried")" && rc=0 || rc=$?
  printf '%s\n' "$out" | grep -viE '^[[:space:]]*$' >&2 || true

  # The name is unique across the backend, not per device, so it can be held by
  # a server this device cannot see. Retry once under a user-scoped name rather
  # than stopping on a conflict the operator has no way to inspect.
  if [ "$rc" -ne 0 ] && name_taken "$out" && [ -n "$alt" ]; then
    warn "'$tried' is already taken on this backend; retrying as '$alt'"
    tried="$alt"
    out="$(server_add "$tried")" && rc=0 || rc=$?
    printf '%s\n' "$out" | grep -viE '^[[:space:]]*$' >&2 || true
  fi

  if [ "$rc" -ne 0 ]; then
    if name_taken "$out"; then
      ok "a request for '$tried' already exists on the backend"
      info "approve it in the dashboard if it is still pending"
      info "if that request predates this script version its command may be stale; run 'sealgate-stdiod ${SG_PROFILE:+--profile $SG_PROFILE }server remove $tried' and re-run install to resubmit"
      return 0
    fi
    die "sealgate-stdiod server add failed for '$tried'" \
      "check 'sealgate-stdiod status' shows the daemon connected, then re-run: $PROG install"
  fi
  SERVER_NAME="$tried"
  if auto_approved "$out"; then
    ok "'$SERVER_NAME' (npx $MCP_PKG) is registered; no dashboard approval needed"
    info "Beeper is wired up - nothing further is required here. To check the daemon's connection, run 'sealgate-stdiod status'."
  else
    ok "submitted '$SERVER_NAME' (npx $MCP_PKG) for approval"
    todo "approve '$SERVER_NAME' as an admin: ${SG_BACKEND}  ->  Servers page (pending requests), or Overview"
    info "a 'not verified' badge before the first successful spawn is expected and does not block approval"
  fi
}

# ---------------------------------------------------------------------------
# Result
# ---------------------------------------------------------------------------
print_result() {
  local mcp_url="${SG_BACKEND}/mcp"
  if [ "$JSON" -eq 1 ]; then
    printf '{"mcp_url":"%s","server":"%s","device_label":"%s","mcp_pkg":"%s"}\n' \
      "$(json_escape "$mcp_url")" "$(json_escape "$SERVER_NAME")" "$(json_escape "$DEVICE_LABEL")" \
      "$(json_escape "$MCP_PKG")"
    return 0
  fi
  local b=$C_BOLD g=$C_GREEN d=$C_DIM r=$C_RESET
  [ -t 1 ] || { b=; g=; d=; r=; }
  printf '%smcp_url:%s %s%s%s\n' "$b" "$r" "$g" "$mcp_url" "$r"
  printf '%sserver:%s  %s (gateway prefix: %s_*)\n' "$b" "$r" "$SERVER_NAME" "$SERVER_NAME"
  printf '%sdevice:%s  %s (display label)\n' "$b" "$r" "$DEVICE_LABEL"
  if [ -n "$SG_API_KEY" ]; then
    printf '\n%s# add to Claude Code (gateway auth uses your SealGate API key):%s\n' "$d" "$r"
    printf 'claude mcp add sealgate %s -t http -H "Authorization: Bearer %s" -s user\n' "$mcp_url" "$SG_API_KEY"
  else
    printf '\n%s# the AI client authenticates to the gateway with your SealGate API key or OAuth;%s\n' "$d" "$r"
    printf '%s# pass --sg-api-key to print a ready-to-run claude-mcp-add snippet.%s\n' "$d" "$r"
  fi
}

# SealGate's agent skill (sealgate-gateway), installed by the daemon for the
# AI agents on this machine through the pinned skills.sh CLI. Best effort: on
# a failure the daemon tries again when it next starts. --no-skills (or
# SEALGATE_SKIP_SKILLS=1) records the opt-out instead, so the daemon skips it.
ensure_agent_skill() {
  step "SealGate agent skill"
  if [ "$NO_SKILLS" -eq 1 ]; then
    info "skipped (--no-skills): neither this script nor the daemon installs it"
    return 0
  fi
  local has=0; stdiod_has_skills || has=$?
  case "$has" in
    0) ;;
    127) warn "sealgate-stdiod is not on PATH, so the agent skill was not installed; the daemon installs it when it next starts"; return 0;;
    *) warn "this sealgate-stdiod predates the agent skill, so it was not installed; update it: $PROG update"; return 0;;
  esac
  local rc
  run sealgate-stdiod setup install-skills >&2 && rc=0 || rc=$?
  case "$rc" in
    0) info "skip it on this machine with: $PROG install --no-skills";;
    2) ;;   # no AI agent found yet; the command said so
    *) warn "could not install the agent skill now; the daemon tries again when it next starts";;
  esac
}

# Record --no-skills before anything starts or restarts the daemon (install,
# login, update): the daemon's start hook installs the skill, so an opt-out
# written afterwards comes too late. Needs the new binary in place; a release
# that cannot record it predates the hook too.
record_skill_opt_out() {
  [ "$NO_SKILLS" -eq 1 ] || return 0
  local has=0; stdiod_has_skills || has=$?
  case "$has" in
    0) ;;
    127) warn "could not record --no-skills: sealgate-stdiod is not on PATH; record it with: sealgate-stdiod setup install-skills --skip"; return 0;;
    *) info "--no-skills: this sealgate-stdiod predates the agent skill and does not install it"; return 0;;
  esac
  run sealgate-stdiod setup install-skills --skip >&2 \
    || warn "could not record --no-skills; to record it later: sealgate-stdiod setup install-skills --skip"
}

# Whether this sealgate-stdiod has the skill commands: 0 yes, 1 it predates
# them, 127 it is not on PATH. Asked up front because an older one exits 2 for
# the unknown subcommand, the same code as "no AI agent found". Dry runs
# execute nothing, so they assume it does.
stdiod_has_skills() {
  [ "$DRY_RUN" -eq 1 ] && return 0
  command -v sealgate-stdiod >/dev/null 2>&1 || return 127
  sealgate-stdiod setup install-skills --help >/dev/null 2>&1 || return 1
}

# ===========================================================================
# Subcommands
# ===========================================================================
cmd_install() {
  # Assume yes for this command only, unless --yes or --interactive already
  # spoke. Every confirm() on this path installs something; the one on
  # `uninstall` removes things and keeps refusing non-interactively.
  [ "$YES_SET" -eq 0 ] && ASSUME_YES=1
  # The daemon is installed and authorized regardless of Beeper: it is useful on
  # its own, and Beeper can be down for reasons that have nothing to do with
  # this machine. Registering the Beeper SERVER is different - that is the step
  # that only makes sense once Beeper actually works, so it is gated below.
  ensure_deps
  record_skill_opt_out
  ensure_beeper_desktop
  ensure_stdiod_auth
  ensure_stdiod_supervised

  # Both gates must hold before registering the server.
  #
  # BEEPER_READY: otherwise the name gets taken by a server whose child cannot
  # reach Beeper.
  #
  # STDIOD_CONNECTED: the backend refuses a server request until the device has
  # registered over the tunnel, and answers with a 409 - the same status it uses
  # for a name conflict. Submitting before then produces a 409 that this script
  # would read as "name taken", rename, and fail again, pointing the operator at
  # a conflict that does not exist.
  if [ "$DRY_RUN" -eq 1 ]; then
    submit_beeper_server
    prime_oauth_grant
  elif [ "$STDIOD_CONNECTED" -eq 0 ]; then
    warn "not registering the '$SERVER_NAME' server: the daemon has not registered its device yet"
    todo "check 'sealgate-stdiod status', then re-run: $PROG install"
  elif [ "$BEEPER_READY" -eq 0 ]; then
    warn "not registering the '$SERVER_NAME' server: Beeper is not reachable yet"
    todo "sign in to Beeper with MCP enabled, then re-run: $PROG install"
  else
    submit_beeper_server
    if [ "$NO_PREAUTH" -eq 1 ]; then
      info "skipping OAuth priming (--no-preauth); the grant prompt appears at the child's first spawn, or run: $PROG preauth"
    else
      prime_oauth_grant
    fi
  fi
  ensure_agent_skill

  printf '\n%s%s== SealGate side wired ==%s\n' "$C_BOLD" "$C_GREEN" "$C_RESET" >&2
  log "remaining human steps are printed above as 'action:' lines."
  print_result
}

# update: bring sealgate-stdiod to the newest release on this device's channel
# (or to --stdiod-tag), then restart the supervised daemon onto it, when that
# release is newer than the installed one. Never downgrades. Touches only the
# daemon binary: no Beeper, login or server steps. See "Updates" above.
#
# --check only reports: exit 0 when current, 10 when an update is available,
# 1 on error. 10, not 2: 2 is what argument parsers (and 'sealgate-stdiod'
# itself, for a mistyped flag) exit with, so a caller could not tell them apart.
# --json prints one object on stdout either way.
cmd_update() {
  [ "$YES_SET" -eq 0 ] && ASSUME_YES=1
  require_supported_platform
  need_cmd curl
  # The supervised daemon counts even when it is not on PATH: the desktop
  # app's copy never is (app bundle, ~/.local/share/sealgate/bin), and update
  # must still name its owner and the right way to update it.
  [ -n "$(stdiod_active_bin)" ] \
    || die "sealgate-stdiod is not installed" "install it: $PROG install"
  local owner installed want
  owner="$(stdiod_owner)"
  installed="$(stdiod_installed_version)"
  resolve_stdiod_target_tag
  [ -n "$STDIOD_TARGET_TAG" ] \
    || die "could not look up the newest $(stdiod_channel_name) release on $STDIOD_REPO" \
           "check connectivity to api.github.com, or pin one: $PROG update --stdiod-tag <tag>"
  want="$(tag_version "$STDIOD_TARGET_TAG")"
  local current=1; version_newer "$installed" "$want" && current=0
  if [ "$JSON" -eq 1 ]; then
    printf '{"installed":"%s","latest":"%s","channel":"%s","owner":"%s","update_available":%s}\n' \
      "$(json_escape "$installed")" "$(json_escape "$want")" \
      "$([ "$STDIOD_PRERELEASE" = "1" ] && printf beta || printf stable)" \
      "$owner" "$([ "$current" -eq 1 ] && printf false || printf true)"
  fi
  step "sealgate-stdiod ${installed:-?} installed; newest $(stdiod_channel_name): $want"
  if [ "$current" -eq 1 ]; then
    ok "$(stdiod_current_line "$installed" "$want")"
    # The daemon is not restarted here, but its next start must see the opt-out.
    [ "$CHECK_ONLY" -eq 1 ] || record_skill_opt_out
    return 0
  fi
  if [ "$CHECK_ONLY" -eq 1 ]; then
    warn "update available: ${installed:-?} -> $want"
    todo "$(stdiod_update_hint "$owner")"
    exit 10
  fi
  [ "$owner" = "oneliner" ] \
    || die "this sealgate-stdiod is not one this script updates ($owner), so it is left alone" \
           "$(stdiod_update_hint "$owner")"
  confirm "update sealgate-stdiod ${installed:-?} -> $want and restart the daemon?" || die "aborted" ""
  if [ "$DRY_RUN" -eq 1 ]; then
    info "would download $STDIOD_TARGET_TAG, replace $HOME/.local/bin/sealgate-stdiod and restart the daemon"
    return 0
  fi
  install_stdiod_prebuilt \
    || die "could not update sealgate-stdiod to $STDIOD_TARGET_TAG (see the warnings above); ${installed:-the old version} is still installed" \
           "retry, or pin a release with --stdiod-tag <tag> (list them: $PROG tags)"
  record_skill_opt_out
  if restart_stdiod_if_supervised; then
    info "waiting up to ${CONNECT_WAIT}s for the daemon to reconnect"
    if wait_stdiod_connected "$CONNECT_WAIT"; then
      ok "daemon reconnected on $want"
    else
      warn "the daemon has not reconnected yet (state: $(stdiod_state_field connection_state))"
      todo "check: sealgate-stdiod status, sealgate-stdiod logs --follow"
    fi
  fi
}

# One doctor line on the daemon's version. Informational: an outdated daemon
# still works, so it does not fail the checks, it says how to update.
doctor_stdiod_version() {
  [ -n "$(stdiod_active_bin)" ] || return 0
  local owner installed want
  owner="$(stdiod_owner)"
  installed="$(stdiod_installed_version)"
  resolve_stdiod_target_tag
  if [ -z "$STDIOD_TARGET_TAG" ]; then
    info "sealgate-stdiod ${installed:-?}; could not look up the newest $(stdiod_channel_name) release"
    return 0
  fi
  want="$(tag_version "$STDIOD_TARGET_TAG")"
  if ! version_newer "$installed" "$want"; then
    ok "$(stdiod_current_line "$installed" "$want")"
  else
    warn "sealgate-stdiod ${installed:-?} is outdated: newest $(stdiod_channel_name) is $want"
    todo "$(stdiod_update_hint "$owner")"
  fi
}

# One doctor line on SealGate's agent skill, read from the daemon's record of
# it (skills.json next to config.toml). Informational, never fails doctor.
doctor_agent_skill() {
  local f; f="$(dirname "$(stdiod_config)")/skills.json"
  if grep -q '"skip": true' "$f" 2>/dev/null; then
    info "SealGate agent skill: skipped (--no-skills)"
  elif grep -q '"installed"' "$f" 2>/dev/null; then
    ok "SealGate agent skill installed"
  else
    info "SealGate agent skill not installed yet: the daemon installs it on start once an AI agent is present (or run: sealgate-stdiod setup install-skills)"
  fi
}

cmd_doctor() {
  step "Doctor"
  local allgood=1
  for c in npx sealgate-stdiod; do
    if command -v "$c" >/dev/null 2>&1; then ok "$c"; else warn "$c missing"; allgood=0; fi
  done
  if beeper_api_base >/dev/null 2>&1; then ok "Beeper Client API reachable"; else warn "Beeper Client API not reachable (start Beeper Desktop with MCP enabled, or a headless 'beeper' server)"; allgood=0; fi
  # Report what the backend says about the credential, not merely whether one is
  # on disk. `dead` is the case worth naming: only --relogin clears it, and it
  # otherwise shows up as an unrelated-looking failure further down.
  local cred; cred="$(stdiod_credential_state)"
  local fix="$PROG install --install-deps"
  case "$cred" in
    live)    ok "device authorized to SealGate";;
    dead)    warn "SealGate credential expired or revoked (backend returned 401)"
             todo "re-authorize this device: $PROG install --relogin"
             fix="$PROG install --relogin"; allgood=0;;
    unknown) warn "could not verify the SealGate credential (backend unreachable)"; allgood=0;;
    *)       warn "not authorized (run: $PROG install)"; allgood=0;;
  esac
  # `status` exit codes: 0 running, 3 installed-but-not-running, 4 not
  # installed (see cli/status.rs). It used to exit 0 unconditionally, so this
  # check passed for a daemon that had never started and reported it as
  # connected. Distinguish the two failures - they have different fixes.
  if ! command -v sealgate-stdiod >/dev/null 2>&1; then
    warn "cannot check the daemon: sealgate-stdiod is not installed"; allgood=0
  else
    # Capture with '&& st=0 || st=$?' so a non-zero status does not trip set -e
    # now that the command reports unhealthy states through its exit code.
    local st
    sealgate-stdiod status >/dev/null 2>&1 && st=0 || st=$?
    case "$st" in
      0) ok "stdiod daemon running";;
      3) warn "supervisor installed but the daemon is not running"
         todo "check why it exited: sealgate-stdiod logs --follow"; allgood=0;;
      4) warn "no supervisor unit installed (run: $PROG install)"; allgood=0;;
      *) warn "sealgate-stdiod status failed (exit $st)"; allgood=0;;
    esac
    doctor_stdiod_version
    doctor_agent_skill
  fi
  # Only meaningful once the credential works: server_registered lists servers
  # over the same API, so with a dead credential it fails for auth reasons and
  # would read as "not approved yet" - sending the operator to the dashboard to
  # approve something that is already approved.
  if [ "$cred" = "live" ]; then
    if server_registered; then
      ok "server '$SERVER_NAME' approved on this device"; else warn "server '$SERVER_NAME' is not bound to this device yet (run '$PROG install'; approve in the dashboard if submissions are queued)"; fi
  else
    info "skipped the '$SERVER_NAME' server check: it needs a working credential"
  fi
  if [ "$allgood" -eq 1 ]; then ok "core checks passed"; else die "some checks failed (see above)" "$fix"; fi
}

# tags: list the releases a daemon binary can be pulled from, so --stdiod-tag
# does not have to be guessed. Marks which ones actually carry an asset for THIS
# machine - a release cut before the daemon assets existed has none, which is
# otherwise only discoverable by trying it and reading the failure.
#
# The rows are DATA and go to stdout, per this script's contract (see the output
# helpers above): the whole point of the command is to feed a tag to something
# else, so this has to work -
#
#   newest tag with a daemon for this machine:
#     install-beeper.sh tags | awk '$3 == "yes" { print $1; exit }'
#
# Only the heading, the column header, the jq warning and the closing hints are
# diagnostics; those stay on stderr so they never contaminate a pipe.
cmd_tags() {
  local pair asset
  pair="$(stdiod_release_asset)" \
    || die "no prebuilt sealgate-stdiod exists for $(uname -s)/$(uname -m)" \
           "build locally instead: $PROG install --install-deps --from-source"
  asset="${pair%% *}"
  step "Releases on $STDIOD_REPO carrying $asset"
  local json
  json="$(curl_quiet -m 20 "https://api.github.com/repos/$STDIOD_REPO/releases?per_page=100")" \
    || die "could not reach the GitHub API" "check connectivity, or browse https://github.com/$STDIOD_REPO/releases"
  # jq gives the asset list per release; without it the third column cannot be
  # determined, but tag + channel still answer "what can I pass to --stdiod-tag".
  # Warn BEFORE the header so the caveat precedes the table it applies to.
  local has_jq=1
  command -v jq >/dev/null 2>&1 || {
    has_jq=0
    warn "jq not installed: the DAEMON column reads 'unknown' (cannot inspect assets)"
  }
  # Three whitespace-separated columns, always: TAG CHANNEL DAEMON. Kept to one
  # word each (no "daemon: yes", which awk would split into two fields) so $3 is
  # directly testable. The header is a diagnostic, so it goes to stderr and a
  # pipe sees only rows; it carries no indent so it lines up with those rows,
  # which start at column 0 to keep the fields clean.
  printf '%-24s %-8s %s\n' "TAG" "CHANNEL" "DAEMON" >&2
  if [ "$has_jq" -eq 1 ]; then
    # Sort on the numbers pulled out of the tag, not the string: lexically
    # "v0.6.4-beta.9" beats "v0.6.4-beta.10", which would list a stale build as
    # the newest. [0,6,4,9] vs [0,6,4,10] compares correctly.
    printf '%s' "$json" | jq -r --arg a "$asset" '
      sort_by(.tag_name | [scan("[0-9]+") | tonumber]) | reverse | .[]
      | select(.draft | not)
      | [ .tag_name,
          (if .prerelease then "demo" else "stable" end),
          (if any(.assets[]?; .name == $a) then "yes" else "no" end)
        ] | @tsv' \
      | awk -F'\t' '{ printf "%-24s %-8s %s\n", $1, $2, $3 }'
  else
    printf '%s' "$json" \
      | grep -oE '"(tag_name|prerelease)": *("[^"]*"|true|false)' \
      | sed -E 's/.*: *"?([^"]*)"?$/\1/' \
      | paste - - \
      | awk -F'\t' '{ printf "%-24s %-8s %s\n", $1, ($2 == "true" ? "demo" : "stable"), "unknown" }'
  fi
  log ""
  info "install from one:   $PROG install --install-deps --stdiod-tag <tag>"
  info "newest stable:      $PROG install --install-deps            (or --release)"
  info "newest demo build:  $PROG install --install-deps --demo     (or --stdiod-prerelease)"
}

cmd_status() {
  need_cmd sealgate-stdiod
  run sealgate-stdiod status
  local base; base="$(beeper_api_base 2>/dev/null || true)"
  if [ -n "$base" ]; then ok "Beeper Client API: $base"; else warn "Beeper Client API not reachable (Beeper Desktop with MCP enabled, or a headless 'beeper' server)"; fi
}

# preauth: run the OAuth-grant priming on its own, e.g. after enabling MCP in
# Beeper later, after revoking the grant, or after --no-preauth.
cmd_preauth() {
  if [ "$DRY_RUN" -eq 0 ] && ! beeper_api_base >/dev/null 2>&1; then
    die "the Beeper Client API is not reachable on 23373-23378" \
      "start Beeper Desktop with MCP enabled (or a headless 'beeper' server), then re-run: $PROG preauth"
  fi
  prime_oauth_grant
}

cmd_mcp_url() { print_result; }

cmd_uninstall() {
  confirm "withdraw the '$SERVER_NAME' request/server and uninstall this install (the stdiod supervisor unit stays while another SealGate install uses it)?" || die "aborted" ""
  local stop_failed=0 service_gone=1
  if command -v sealgate-stdiod >/dev/null 2>&1; then
    resolve_profile
    run sealgate-stdiod ${SG_PROFILE:+--profile "$SG_PROFILE"} server remove "$SERVER_NAME" || true
    if [ -n "$SG_PROFILE" ]; then
      # Only this script's part: its profile is turned off, and the service
      # keeps running while another SealGate install (the desktop app, the
      # script for another backend) remains.
      if run sealgate-stdiod --profile "$SG_PROFILE" uninstall --installer "oneliner-$SG_PROFILE"; then
        # The skill belongs to the computer: remove it only once no service
        # remains to add it back (status exit 4: not installed).
        local st
        sealgate-stdiod status >/dev/null 2>&1 && st=0 || st=$?
        if [ "$st" -eq 4 ] || [ "$DRY_RUN" -eq 1 ]; then
          run sealgate-stdiod setup remove-skills >&2 || true
        else
          service_gone=0
        fi
      else
        stop_failed=1
      fi
    # Remove the skill only once the daemon is stopped, so it cannot add it
    # back. Best effort, and a no-op unless SealGate installed the skill.
    elif run sealgate-stdiod uninstall; then
      run sealgate-stdiod setup remove-skills >&2 || true
    else
      stop_failed=1
    fi
  else
    warn "sealgate-stdiod is not on PATH, so no daemon was stopped and no agent skill removed"
    todo "if it is installed elsewhere, run '<path>/sealgate-stdiod uninstall', then '<path>/sealgate-stdiod setup remove-skills'"
  fi
  # Beeper's MCP proxy keeps SealGate's sign-in to Beeper here. Useless without
  # the daemon, and a stale one breaks the next install's approval. Removed
  # even when the daemon did not stop, as before. Kept while the service runs
  # for another install: its Beeper server signs in with this same file.
  if [ "$service_gone" -eq 0 ]; then
    log "kept $HOME/.beeper-mcp-auth: another SealGate install still runs the service"
  elif [ -e "$HOME/.beeper-mcp-auth" ]; then
    run rm -rf "$HOME/.beeper-mcp-auth"
    [ "$DRY_RUN" -eq 1 ] || ok "removed $HOME/.beeper-mcp-auth"
  fi
  [ "$stop_failed" -eq 0 ] \
    || die "sealgate-stdiod uninstall failed (see above): the daemon may still run, and its agent skill was left in place" \
           "fix the error above, then re-run: $PROG uninstall"
  log "uninstall complete. Approved-server removal may need a dashboard/admin action; Beeper Desktop was left untouched."
}

# ===========================================================================
# Help
# ===========================================================================
usage() {
  # UNQUOTED heredoc delimiter, deliberately: $PROG, $STDIOD_REPO and friends
  # have to interpolate. The cost is that backticks in here are COMMAND
  # SUBSTITUTION, not quoting - a `sealgate-stdiod login` in the prose runs and
  # is replaced by its (empty) output. Quote command names with 'single quotes'.
  cat >&2 <<EOF
install-beeper.sh - wire Beeper into the SealGate MCP gateway (macOS; Linux experimental)

Beeper only serves MCP from the Desktop app, so this automates the SealGate side
and prints the exact human steps Beeper and the dashboard still require.
On Windows use install-beeper.ps1 instead (same commands and flags), from PowerShell:
  $WINDOWS_ONE_LINER

Usage:
  $PROG [command] [flags]        (no command runs 'install')

Commands:
  install     Deps, Beeper check, device auth, supervise daemon, submit Beeper server, prime OAuth.
              Re-running it also updates a daemon this script installed.
  update      Update sealgate-stdiod to the newest release on its channel and restart it
              (--check: report only; exit 10 when an update is available)
  doctor      Check prerequisites and current state, including the daemon version (read-only)
  status      Show stdiod daemon + Beeper Client API status
  tags        List releases the sealgate-stdiod binary can be pulled from
  preauth     Prime the Beeper OAuth grant (approve once in Beeper)
  mcp-url     Print the SealGate MCP URL and client snippet
  uninstall   Withdraw the server and remove the supervisor unit

Common flags (also settable as UPPER_SNAKE env vars):
  --sg-backend URL     SealGate backend        (SG_BACKEND, default $SG_BACKEND)
  --sg-profile NAME    stdiod profile for this backend's sign-in (SG_PROFILE). By
                       default the backend's own: release, beeper, demo, local.
  --demo               Shortcut for --sg-backend https://demo-dashboard.sealgate.ai (main deploy).
                       Also selects the DEMO daemon build (newest v*-beta.N).
  --release            Shortcut for --sg-backend https://dashboard.sealgate.ai (the default).
                       Also selects the STABLE daemon build.
  --local              Shortcut for --sg-backend http://127.0.0.1:3001, a backend run from
                       a checkout of the product repo; the device login then opens the
                       approval page on that local dashboard.
                       With none of these set, commands follow the backend this device
                       is already authorized to (from stdiod config), and the daemon
                       channel follows that backend. Override the daemon side alone
                       with --stdiod-tag / --stdiod-release / --stdiod-prerelease.
  --sg-api-key KEY     SealGate API key for the client snippet only (SG_API_KEY)
  --server-name NAME   Tunnel server name, and the gateway tool prefix
                       (SERVER_NAME, default beeper). Change it to wire a second
                       Beeper account alongside the first.
  --device-label TEXT  Label for this script's own output only (DEVICE_LABEL,
                       default this host's short name). It does NOT name the
                       stdiod device record - 'sealgate-stdiod login' issues the
                       device identity server-side.
  --oauth-wait SECS    How long to wait for the Beeper OAuth approval (OAUTH_WAIT, default $OAUTH_WAIT)
  --beeper-wait SECS   After opening Beeper, how long to wait for its client API
                       before falling back to the manual steps (BEEPER_WAIT,
                       default $BEEPER_WAIT; 0 skips the wait)
  --no-preauth         Skip OAuth priming during install (prompt then fires at first spawn)
  --no-skills          Do not install SealGate's agent skill (sealgate-gateway) for the
                       AI agents on this machine, and keep the daemon from installing it
                       (SEALGATE_SKIP_SKILLS=1 does the same; 'update' records it too).
                       It is recorded before the daemon starts. Without it, the daemon runs
                       'npx skills@<pinned> add Edison-Watch/sealgate-mcp', which sends
                       skills.sh its anonymous install telemetry unless DISABLE_TELEMETRY
                       or DO_NOT_TRACK is set.
  --no-open            Headless device auth: print the approval URL, do not open a browser
  --relogin            Force a fresh device authorization even if already authorized
  --new-device         Register as a NEW device instead of re-binding to the one
                       this machine already has. Implies --relogin. Its servers
                       stay with the old device, so use it when handing the
                       machine over, not to fix a bad login.
  --no-install-deps    Do not install missing deps; print the manual step instead.
  --interactive        Prompt before each action instead of assuming yes. Needs a
                       terminal, so not usable through 'curl | bash'. Only
                       'install' assumes yes; 'uninstall' always needs --yes or
                       --interactive.
  --install-deps       On by default. Auto-install missing deps: node/npx (official
                       Node.js download into ~/.local - no sudo, no password),
                       sealgate-stdiod (prebuilt release download - no Rust
                       needed), and on macOS Beeper Desktop itself via the
                       Homebrew cask (Homebrew is bootstrapped first if absent;
                       that install needs your admin password, so it runs only
                       when sudo is already usable without one and otherwise
                       prints the manual step).
  --node-version VER   Pin the userspace Node.js build, e.g. v24.20.0 (NODE_VERSION,
                       default: newest LTS from nodejs.org).
  --stdiod-tag TAG     Pin the release the sealgate-stdiod binary comes from,
                       e.g. v0.6.6 (default: the newest published app release;
                       the daemon version follows the app version). Env:
                       STDIOD_TAG. STDIOD_REPO overrides the repo (default
                       $STDIOD_REPO).
  --stdiod-prerelease  Force the DEMO daemon channel: the newest
                       v<version>-beta.N prerelease, built from main.
                       Env: STDIOD_PRERELEASE=1.
  --stdiod-release     Force the STABLE daemon channel: the newest v<version>
                       release, built from the release branch.
                       Env: STDIOD_PRERELEASE=0.
                       Both: the channels are separate lineages, so each picks
                       from its own and never from the other, however recent
                       the other may be. Neither flag is usually needed - with
                       neither set the daemon channel FOLLOWS THE BACKEND, so
                       --demo gets the demo daemon and --release (the default)
                       gets the stable one. Reach for these only to cross the
                       streams deliberately. --stdiod-tag overrides both.
  --from-source        Build sealgate-stdiod with cargo instead of downloading
                       it. Adds real prerequisites - a Rust toolchain (installed
                       via rustup under --install-deps), a C toolchain for the
                       'ring' crate, and a checkout of this repo to run from -
                       so it is never entered automatically. Without it, a
                       failed download is an error, not a silent build.
  --dry-run            Print what would run; change nothing
  --yes                Skip confirmations. 'install' already does; 'uninstall'
                       needs this (or --interactive) to run at all.
  --json               Machine-readable output where supported
  --no-color           Disable colored output (also honors NO_COLOR)
  --verbose            Debug logging on stderr
  -h, --help           This help

Examples:
  # Agent-friendly: install deps and wire the SealGate side, headless device auth
  $PROG install --install-deps --yes --no-open --demo

  # Preview without changing anything
  $PROG install --dry-run

  # Re-run the one-time Beeper OAuth approval (e.g. after enabling MCP later)
  $PROG preauth

  # Update the daemon (same version as the desktop app, always)
  $PROG update

Exit codes: 0 ok, 1 error (message + fix printed to stderr),
            10 'update --check' found an update.
EOF
}

subcmd_help() {
  case "$1" in
    install)  log "install - wire the SealGate side and print remaining human steps. Idempotent; safe to re-run."
              log "  optional: --sg-backend, --no-open, --install-deps, --yes, --dry-run, --no-preauth, --no-skills, --oauth-wait,"
              log "            --stdiod-tag <tag>, --from-source (build the daemon instead of downloading it).";;
    preauth)  log "preauth - drive one MCP handshake through 'npx $MCP_PKG' so Beeper raises its"
              log "  approve/deny prompt and caches the OAuth grant. Idempotent; optional --oauth-wait.";;
    mcp-url)  log "mcp-url - print the gateway URL + client snippet. pass --sg-api-key for a ready-to-run snippet. supports --json.";;
    update)   log "update - bring sealgate-stdiod to the newest release on its channel and restart it."
              log "  Only replaces a daemon this script installed (~/.local/bin); one from the desktop app"
              log "  updates with the app. optional: --check (report only, exit 10 if outdated), --json,"
              log "  --stdiod-tag <tag>, --stdiod-release / --stdiod-prerelease, --dry-run.";;
    status)   log "status - show stdiod daemon + Beeper Client API status.";;
    doctor)   log "doctor - verify prerequisites and current state (read-only).";;
    uninstall)log "uninstall - withdraw the server and remove the supervisor unit. pass --yes to skip the prompt.";;
    tags)     log "tags - list releases a sealgate-stdiod binary can come from, and whether each carries"
              log "  one for this platform. Feed a tag to --stdiod-tag.";;
    *)        usage;;
  esac
}

# ===========================================================================
# Dispatch
# ===========================================================================
main() {
  # Only consume $1 as the command when it is one - otherwise the flag-only
  # form (`... | bash -s -- --sg-backend URL`) loses its first flag and dies
  # with "unknown command: --sg-backend".
  local cmd=""
  case "${1:-}" in
    -*|"") ;;
    *) cmd="$1"; shift;;
  esac
  ARGS=()
  parse_flags "$@" || { init_colors; subcmd_help "$cmd"; exit 0; }
  init_colors
  # A binary we installed to ~/.local/bin (node/npx or the daemon; cargo puts
  # the daemon in ~/.cargo/bin) may not be on the user's PATH yet; every
  # subcommand should still find it.
  local d
  for d in "$HOME/.local/bin" "$HOME/.cargo/bin"; do
    if [ -x "$d/sealgate-stdiod" ] || [ -x "$d/npx" ]; then
      case ":$PATH:" in *":$d:"*) ;; *) PATH="$d:$PATH";; esac
    fi
  done
  # The daemon in charge may live outside PATH (inside the desktop app); every
  # subcommand should use that one rather than download a second.
  adopt_stdiod
  # Invariant from here on: SG_BACKEND carries no trailing slash, whether it
  # came from the environment, a flag, or the saved session below.
  SG_BACKEND="$(printf '%s' "$SG_BACKEND" | sed 's:/*$::')"
  # No subcommand takes positional args; reject stray ones so typos are loud.
  [ "${#ARGS[@]}" -gt 0 ] && die "unexpected argument: ${ARGS[0]}" "run '$PROG --help' for usage"
  # Default the backend to the device's authorized session unless set explicitly,
  # then match the daemon channel to whatever backend that settled on.
  resolve_backend
  resolve_stdiod_channel

  case "$cmd" in
    install)    cmd_install;;
    update)     cmd_update;;
    doctor)     cmd_doctor;;
    status)     cmd_status;;
    preauth)    cmd_preauth;;
    mcp-url)    cmd_mcp_url;;
    uninstall)  cmd_uninstall;;
    tags)       cmd_tags;;
    "")         cmd_install;;
    help|-h|--help) usage;;
    *) die "unknown command: $cmd" "run '$PROG --help' for the command list";;
  esac
}

main "$@"
