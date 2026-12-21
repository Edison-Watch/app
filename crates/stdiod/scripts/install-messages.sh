#!/usr/bin/env bash
#
# install-messages.sh - wire message-mcp into the SealGate MCP gateway on
# macOS (Linux experimental).
#
# Windows has a sibling with the same commands, flags and env vars:
# install-messages.ps1 (PowerShell 5.1+, no admin). This script detects a
# Windows shell (Git Bash, MSYS, Cygwin) and points at it; see
# require_supported_platform.
#
# message-mcp (https://github.com/Edison-Watch/message-mcp) is a single native
# binary that speaks MCP over stdio and links the user's own WhatsApp,
# Telegram, Google Messages, Messenger, Instagram, LinkedIn, X DMs and LINE
# accounts from this computer. The accounts are linked later, from the AI
# agent ("link my WhatsApp"): the server answers with a QR code or a sign-in
# page. So nothing here asks for an account, a token or a desktop app.
#
# The server is registered as message-mcp's npm launcher, not the binary:
#   npx -y https://github.com/<repo>/releases/latest/download/message-mcp-npm.tgz --channel <stable|demo>
# Each time the daemon starts it, the launcher downloads, checksum-verifies,
# caches and updates the message-mcp binary for its channel, so this script
# never downloads or updates message-mcp itself. The channel follows the
# backend (demo for a demo backend, else stable; MESSAGE_MCP_CHANNEL pins it).
# A dashboard auto-approves exactly that launch, so the args must not change.
#
# What it automates:
#   1. Install prerequisites, behind the --install-deps consent gate: node/npx
#      (the official Node.js LTS build, checksum-verified, into ~/.local: no
#      package manager, no sudo) and `sealgate-stdiod` as a prebuilt
#      checksum-verified release binary. No Rust toolchain and no checkout are
#      needed on this path. `--from-source` opts into a cargo build of the
#      daemon instead.
#   2. Authorize this device to SealGate via the stdiod browser/device flow
#      (`sealgate-stdiod login`; no API key paste, no step-up dance).
#   3. Supervise the tunnel daemon (`sealgate-stdiod install`).
#   4. Submit the message-mcp launcher as a tunnel server (`sealgate-stdiod
#      server add`, which requests admin approval unless the dashboard
#      auto-approves it).
#   5. Install SealGate's agent skill for the AI agents on this machine
#      (`sealgate-stdiod setup install-skills`, which runs on npx; skip it with
#      --no-skills). Best effort.
#
# What still needs a human (each one printed with the exact action):
#   A. Approve the submitted `messages` server in the SealGate dashboard, if
#      the deployment queues submissions. One that auto-approves says so.
#   B. Link an account by asking the agent ("link my WhatsApp").
#
# End-to-end topology once those are done:
#   AI client --MCP--> SealGate Gateway --WS tunnel--> sealgate-stdiod
#     --stdio--> npx launcher --> message-mcp --> WhatsApp / Telegram / LinkedIn / ...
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

# ---------------------------------------------------------------------------
# Defaults (every one overridable by flag or environment variable)
# ---------------------------------------------------------------------------
# A SealGate deployment serving this script fills these in with its own
# address and stdiod profile name, so that copy installs for it with no flags.
# The copy on GitHub keeps them unfilled and the defaults below apply. Same
# names and substitution as install-beeper.sh.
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
SERVER_NAME="${SERVER_NAME:-messages}"             # tunnel server name / gateway prefix
# Display label for this script's own output only. It does NOT set the stdiod
# device record: `sealgate-stdiod login` issues the device identity server-side.
DEVICE_LABEL="${DEVICE_LABEL:-$(hostname -s 2>/dev/null || echo my-mac)}"
CONNECT_WAIT="${CONNECT_WAIT:-45}"                 # seconds to wait for the daemon to register with the backend
SETTLE_WAIT="${SETTLE_WAIT:-3}"                    # seconds between same-name retries of a 409 (see submit_messages_server)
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

# message-mcp: the repo whose releases carry the npm launcher. The launch the
# server is registered with is built from it (mcp_launch_args); a dashboard
# auto-approves only the Edison-Watch/message-mcp one.
MESSAGE_MCP_REPO="${MESSAGE_MCP_REPO:-Edison-Watch/message-mcp}"
MESSAGE_MCP_LAUNCHER_URL="https://github.com/$MESSAGE_MCP_REPO/releases/latest/download/message-mcp-npm.tgz"
# The launcher's release channel: stable or demo. Empty follows the backend
# (see resolve_mcp_channel).
MESSAGE_MCP_CHANNEL="${MESSAGE_MCP_CHANNEL:-}"
NODE_VERSION="${NODE_VERSION:-}"                   # pin the userspace Node build, e.g. v24.20.0 (default: newest LTS)
NODE_VERSION_FALLBACK="v24.20.0"                   # used when nodejs.org's version listing is unreachable

DRY_RUN=0
# Installing prerequisites is the default: this is delivered as a curl|bash
# one-liner, so the gate only ever fired after the user had already committed,
# and every extra flag is one an agent can drop. Only cmd_install reaches
# ensure_deps, so this cannot act anywhere else. Invert with --no-install-deps;
# --dry-run still previews without acting.
INSTALL_DEPS=1
# Not prompting is defaulted by cmd_install, NOT here: confirm() is also what
# guards `uninstall`, which withdraws the server. A
# global default would auto-approve that too.
ASSUME_YES=0
YES_SET=0        # 1 once --yes or --interactive has spoken for it
INTERACTIVE=0
JSON=0
VERBOSE=0
NO_COLOR_FLAG=0
NO_OPEN=0            # pass through to `sealgate-stdiod login --no-open` for headless auth
RELOGIN=0           # force a fresh `sealgate-stdiod login` even if already authorized
NEW_DEVICE=0        # register as a new device instead of re-binding to this machine's record
NO_SKILLS=0         # do not install SealGate's agent skill, and keep the daemon from it
PURGE=0             # uninstall --purge: also delete message-mcp's data (linked accounts, messages)
# SEALGATE_SKIP_SKILLS asks the same, read as the daemon reads it. The script
# must still record it (record_skill_opt_out): the supervised daemon does not
# inherit this environment.
case "$(printf '%s' "${SEALGATE_SKIP_SKILLS:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
  ''|0|false) ;;
  *) NO_SKILLS=1;;
esac
STDIOD_CONNECTED=0  # set by ensure_stdiod_supervised once the daemon registers
FROM_SOURCE=0       # cargo-build sealgate-stdiod instead of downloading the release binary
CHECK_ONLY=0        # update --check: report whether an update exists, change nothing

# How to run this script again, printed in every "re-run: ..." hint. Run
# from a file it is that file; piped from curl, $0 is just "bash", so the
# hint has to be the full one-liner or it is not a command anyone can run.
SCRIPT_URL="${BAKED_SCRIPT_URL:-https://raw.githubusercontent.com/$STDIOD_REPO/main/crates/stdiod/scripts/install-messages.sh}"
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
# work there under Git Bash (no launchd/systemd, and the release binaries are
# different assets), so it hands over to install-messages.ps1. WSL is a Linux
# system to this script: it works when the VM runs systemd, and the daemon,
# Node and message-mcp then live inside the VM.
# Typed into PowerShell itself: wrapping it in `powershell -ExecutionPolicy
# Bypass -Command "..."` starts a process whose command line Defender flags.
if [ -n "$BAKED_BACKEND" ]; then
  WINDOWS_ONE_LINER="irm $BAKED_BACKEND/install-messages.ps1 | iex"
else
  WINDOWS_ONE_LINER="irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-messages.ps1 | iex"
fi
require_supported_platform() {
  case "$(uname -s)" in
    Darwin) ;;
    Linux)
      if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
        warn "this looks like WSL: the daemon and message-mcp run inside the Linux VM, which needs systemd enabled; for a native Windows install run from PowerShell: $WINDOWS_ONE_LINER"
      else
        warn "Linux is experimental: the stdiod supervisor needs a systemd --user session"
      fi;;
    MINGW*|MSYS*|CYGWIN*)
      die "this is the macOS/Linux installer; on Windows use the PowerShell one" \
        "open PowerShell and run: $WINDOWS_ONE_LINER";;
    *)      die "unsupported platform: $(uname -s)" "macOS, Linux and Windows (install-messages.ps1) are supported; see stdiod/README.md";;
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
      # Gone with the binary download: the launcher picks the release.
      --mcp-tag)      die "--mcp-tag is no longer supported: message-mcp updates itself through its npm launcher, which always runs the newest release on its channel" \
                        "drop --mcp-tag; to choose the channel set MESSAGE_MCP_CHANNEL=stable|demo";;
      --no-open)      NO_OPEN=1; shift;;
      --relogin)      RELOGIN=1; shift;;
      # Implies --relogin: a new device record is pointless without a new login.
      --new-device)   NEW_DEVICE=1; RELOGIN=1; shift;;
      --no-skills)    NO_SKILLS=1; shift;;
      --purge)        PURGE=1; shift;;
      --stdiod-tag)   needval $# "$1" "${2:-}"; STDIOD_TAG="$2"; shift 2;;
      --stdiod-prerelease) STDIOD_PRERELEASE=1; STDIOD_CHANNEL_SET=1; shift;;
      --stdiod-release)    STDIOD_PRERELEASE=0; STDIOD_CHANNEL_SET=1; shift;;
      # --build-from-source is the older spelling install-beeper.sh still
      # accepts; kept here too so the two scripts take the same flags.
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
# Rust toolchain and the sealgate-stdiod download below are the same code as
# install-beeper.sh; keep them in step.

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
           "clone it and run the script from there: git clone https://github.com/$STDIOD_REPO && bash app/crates/stdiod/scripts/install-messages.sh install --from-source"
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

# ---------------------------------------------------------------------------
# Node (npx): runs message-mcp's launcher
# ---------------------------------------------------------------------------
# node/npx is installed WITHOUT a package manager or sudo: the official Node.js
# prebuilt tarball is downloaded into ~/.local and its binaries linked onto PATH,
# so a machine without Homebrew needs no admin password. Homebrew is only a
# fallback when it is already there. npx runs message-mcp's launcher (the
# registered server command) and installs the agent skill. Same code as
# install-beeper.sh; keep them in step.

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
  # npx on this shell's PATH is not enough: the daemon starts the launcher
  # with its own PATH (daemon_path), which has no ~/.nvm, ~/.volta, fnm or
  # asdf shims. Only an npx the daemon finds counts; otherwise install the
  # userspace Node into ~/.local/bin, which is on the daemon's PATH.
  if command -v npx >/dev/null 2>&1; then
    [ -n "$(daemon_resolves_npx)" ] && return 0
    info "npx at $(command -v npx) is not on the daemon's PATH ($(daemon_path)); the daemon needs a Node of its own in ~/.local"
  fi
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

# ---------------------------------------------------------------------------
# message-mcp: the launch the server is registered with
# ---------------------------------------------------------------------------
# The server runs message-mcp's npm launcher through npx. The launcher keeps
# the binary itself current: on every start it downloads the newest release on
# its channel, checksum-verifies it and caches it (~/Library/Caches/message-mcp
# or the XDG cache), so nothing here downloads, links or updates message-mcp.
#
# A dashboard auto-approves a device server only when its launch matches the
# catalog entry exactly: command npx, args [-y, <launcher url>, --channel,
# <channel>]. Any other arg (or an absolute path to npx) waits for an admin.

# The launcher's channel: MESSAGE_MCP_CHANNEL when set, else demo for a demo
# backend (the same test as resolve_stdiod_channel) and stable otherwise. Runs
# after resolve_backend, so a backend inherited from the saved session counts.
MCP_CHANNEL=""
resolve_mcp_channel() {
  case "$MESSAGE_MCP_CHANNEL" in
    stable|demo) MCP_CHANNEL="$MESSAGE_MCP_CHANNEL"; return 0;;
    "") ;;
    *) die "MESSAGE_MCP_CHANNEL must be 'stable' or 'demo', not '$MESSAGE_MCP_CHANNEL'" \
         "unset MESSAGE_MCP_CHANNEL to follow the backend, or set it to stable or demo";;
  esac
  case "$SG_BACKEND" in
    *//demo-*|*//*-demo.*) MCP_CHANNEL=demo;;
    *)                     MCP_CHANNEL=stable;;
  esac
}

# The registered launch: command npx with these args, in this order.
MCP_COMMAND="npx"
mcp_launch_args() {
  MCP_ARGS=(-y "$MESSAGE_MCP_LAUNCHER_URL" --channel "$MCP_CHANNEL")
}
# The launch for people to read: the URL is long and always the same.
mcp_launch_short() { printf 'npx ... --channel %s' "$MCP_CHANNEL"; }

# The old version of this script downloaded the binary here and linked it from
# ~/.local/bin, registering the server as the bare command 'message-mcp'. A
# server approved that way still launches them, so install leaves them alone;
# uninstall removes them.
message_mcp_dir() { printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/sealgate/message-mcp"; }
message_mcp_bin() { printf '%s/message-mcp' "$(message_mcp_dir)"; }
message_mcp_link() { printf '%s/.local/bin/message-mcp' "$HOME"; }

# True when the link exists and points at the old script's binary.
message_mcp_link_ours() {
  local link; link="$(message_mcp_link)"
  [ -L "$link" ] && [ "$(readlink "$link")" = "$(message_mcp_bin)" ]
}

# True when the old script's binary or link is still on this machine.
legacy_message_mcp_present() {
  [ -e "$(message_mcp_bin)" ] || message_mcp_link_ours
}

# message-mcp keeps linked accounts and messages in os.UserConfigDir()/message-mcp
# (cmd/message-mcp/main.go defaultDataDir), whichever way it was launched.
# Only `uninstall --purge` touches it.
message_mcp_data_dir() {
  case "$(uname -s)" in
    Darwin) printf '%s' "$HOME/Library/Application Support/message-mcp";;
    *)      printf '%s' "${XDG_CONFIG_HOME:-$HOME/.config}/message-mcp";;
  esac
}

# The PATH the daemon gives its children, in its order:
# macOS: the LaunchAgent plist's PATH (platform/macos.rs).
# Linux: the systemd unit's PATH (platform/linux.rs). The daemon also puts
# the user's login-shell PATH ahead of it there, which this cannot see.
# MESSAGE_MCP_DAEMON_PATH replaces it, for tests only.
daemon_path() {
  if [ -n "${MESSAGE_MCP_DAEMON_PATH:-}" ]; then printf '%s' "$MESSAGE_MCP_DAEMON_PATH"; return 0; fi
  case "$(uname -s)" in
    Darwin) printf '/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:%s/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin' "$HOME";;
    *)      printf '%s/.local/bin:%s/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin' "$HOME" "$HOME";;
  esac
}

# Where the daemon finds `npx`, or nothing.
daemon_resolves_npx() {
  local d IFS=:
  for d in $(daemon_path); do
    [ -n "$d" ] && [ -x "$d/npx" ] && [ ! -d "$d/npx" ] && { printf '%s' "$d/npx"; return 0; }
  done
  return 0
}

# One line on whether the daemon can start the launcher. Returns 1 when npx is
# missing here or not on the daemon's PATH.
report_npx() {
  local here found
  here="$(command -v npx 2>/dev/null || true)"
  if [ -z "$here" ]; then
    warn "npx is not installed, so the daemon cannot start message-mcp's launcher"
    todo "run: $PROG install (it installs Node into ~/.local, no sudo)"
    return 1
  fi
  found="$(daemon_resolves_npx)"
  if [ -z "$found" ]; then
    warn "npx is at $here, but not on the daemon's PATH ($(daemon_path))"
    todo "re-run: $PROG install (it installs Node into ~/.local/bin, which the daemon searches)"
    return 1
  fi
  ok "npx: the daemon runs $found"
  [ "$(uname -s)" = "Darwin" ] || info "on Linux the daemon puts your login shell's PATH first; an npx there would win"
  return 0
}

# One line on the old script's binary, when it is still here.
report_legacy_message_mcp() {
  local bin v; bin="$(message_mcp_bin)"
  [ -e "$bin" ] || return 0
  v="$("$bin" --version 2>/dev/null | awk 'NR == 1 { print $NF }' || true)"
  info "an older install left message-mcp ${v:+$v }at $bin; the launcher does not use it (uninstall removes it)"
}

ensure_deps() {
  step "Checking prerequisites"
  require_supported_platform
  need_cmd curl
  need_cmd tar
  # npx runs message-mcp's launcher, the registered server command.
  ensure_node
  ensure_stdiod_bin
  if [ "$DRY_RUN" -eq 1 ]; then
    info "deps: preview only (nothing was installed)"
  else
    ok "npx and sealgate-stdiod present"
    report_npx || true
  fi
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
    baked)      keep="use the general installer instead, which keeps ${saved}: curl -fsSL https://sealgate.ai/install-messages.sh | bash" ;;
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

# The pid that wrote state.json, or nothing (an older daemon writes none).
stdiod_pid_is_daemon() {
  case "$(ps -p "$1" -o comm= 2>/dev/null)" in
    *sealgate-stdiod*) return 0;;
  esac
  return 1
}

# connection_state, read together with the pid from ONE read of state.json,
# and only when that pid is a running sealgate-stdiod. A daemon being stopped
# writes its state on the way out, "connected" included, after this script has
# deleted the file - so on macOS, where 'install' always restarts the daemon,
# the wait below used to accept the OLD connection's verdict and submit before
# the new one existed. The backend then saw the host offline and kept an
# auto-approvable request pending (or, for a device deleted while connected,
# answered 409). A daemon that was not restarted is still running, so its
# state stands; a state with no pid (an older daemon) is taken as before.
# The daemon's own pid is the top-level one: state.json is written
# pretty-printed (two-space indent) and each servers[] entry has a pid of its
# own, listed before it.
stdiod_live_connection_state() {
  local f snap st pid
  f="$(stdiod_state)"
  [ -f "$f" ] || return 0
  snap="$(cat "$f" 2>/dev/null)" || return 0
  st="$(printf '%s\n' "$snap" | sed -n 's/.*"connection_state"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  pid="$(printf '%s\n' "$snap" | sed -n 's/^  "pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n1)"
  if [ -n "$pid" ] && ! stdiod_pid_is_daemon "$pid"; then return 0; fi
  printf '%s' "$st"
}

# Wait for the daemon to register with the backend. The backend refuses a
# server request until the device has connected, and answers with a 409 that
# looks exactly like a name conflict - so submitting before this is ready sends
# the caller chasing the wrong problem.
wait_stdiod_connected() {
  local deadline=$(( SECONDS + $1 )) st
  while [ "$SECONDS" -lt "$deadline" ]; do
    st="$(stdiod_live_connection_state)"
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
  [ -n "$SG_PROFILE" ] && install_args=(--profile "$SG_PROFILE" install --installer "$(installer_id)")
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
    # An if, not `[ ] && warn`: as the function's last command, a false test
    # would make it return 1 and stop install under set -e.
    if [ -n "$last_err" ]; then warn "the daemon reports: $last_err"; fi
  fi
}

# ---------------------------------------------------------------------------
# Step 4: submit the message-mcp launcher as a stdio server for approval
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

# The `server add` argv after the name. Every arg goes as --arg=VALUE: clap
# would read a separate `--arg -y` or `--arg --channel` as its own option.
server_add_argv() {
  local a
  mcp_launch_args
  ADD_ARGV=(--display-name "Messages" --command "$MCP_COMMAND")
  for a in "${MCP_ARGS[@]}"; do ADD_ARGV+=("--arg=$a"); done
}

# Submit one server by name. Echoes the CLI output; returns its exit code.
server_add() {
  server_add_argv
  sd server add "$1" "${ADD_ARGV[@]}" 2>&1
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

# One `server add` for NAME, with one repair: a 409 can be this device's own
# pending request for the name, left by an earlier run (perhaps with an older
# command, such as the bare 'message-mcp' earlier versions of this script sent).
# `server remove` withdraws only this device's pending requests, so when it
# says it withdrew one, the name is free again and the add is retried once.
# Sets ADD_OUT and returns the add's exit code.
ADD_OUT=""
# An approved server is left alone. When the old script's binary or link is
# still here, that server was most likely approved with the old launch (bare
# 'message-mcp', not self-updating): say how to move it to the launcher.
already_approved() {
  ok "server '$SERVER_NAME' is already approved and bound to this device"
  vlog "the server list does not show its command, so it is left as it is"
  if legacy_message_mcp_present; then
    info "'$SERVER_NAME' was likely approved with the old launch (the 'message-mcp' binary at $(message_mcp_bin), which does not update itself); to move to the self-updating launcher, remove '$SERVER_NAME' in the dashboard (${SG_BACKEND}, Servers page), then re-run: $PROG install"
  fi
  if [ -n "$MESSAGE_MCP_CHANNEL" ]; then
    info "MESSAGE_MCP_CHANNEL does not change an approved server; remove '$SERVER_NAME' in the dashboard and re-run to submit it with --channel $MCP_CHANNEL"
  fi
  SERVER_STATE=approved
}
# Show the CLI's answer, except a 409: this script handles that itself, and the
# raw "Error: POST ... returned HTTP 409 Conflict" read like a failure before
# the line saying what was done about it. --verbose still shows it.
show_add_out() {
  if [ "$1" -ne 0 ] && name_taken "$ADD_OUT"; then
    vlog "$ADD_OUT"
  else
    printf '%s\n' "$ADD_OUT" | grep -viE '^[[:space:]]*$' >&2 || true
  fi
}
submit_one() {
  local name="$1" rc rm_out
  ADD_OUT="$(server_add "$name")" && rc=0 || rc=$?
  show_add_out "$rc"
  [ "$rc" -ne 0 ] && name_taken "$ADD_OUT" || return "$rc"
  rm_out="$(sd server remove "$name" 2>&1 || true)"
  if printf '%s' "$rm_out" | grep -qi 'withdrew pending request'; then
    info "withdrew this device's pending request for '$name' (it may carry an older command); submitting it again with '$(mcp_launch_short)'"
    ADD_OUT="$(server_add "$name")" && rc=0 || rc=$?
    show_add_out "$rc"
  fi
  return "$rc"
}

# What the submission left: approved (it runs now), pending (an admin approves
# it first) or empty (nothing submitted). The closing step reads it.
SERVER_STATE=""
# 1 once this run submitted the launch. Otherwise (a server approved earlier,
# or mcp-url) the launch print_result shows is the one this script would
# submit, not necessarily the one the server runs: the list does not say.
SUBMITTED=0
submit_messages_server() {
  step "Submitting the message-mcp server ($(mcp_launch_short))"
  if [ "$DRY_RUN" -eq 1 ]; then
    resolve_profile
    server_add_argv
    run sealgate-stdiod ${SG_PROFILE:+--profile "$SG_PROFILE"} server add "$SERVER_NAME" "${ADD_ARGV[@]}"
    SERVER_STATE=pending
    return 0
  fi

  local suffix alt=""
  suffix="$(stdiod_uid_suffix)"
  [ -n "$suffix" ] && alt="${SERVER_NAME}-${suffix}"

  # The server list shows names only, not the command an approved server
  # runs, so an approved server is left as it is. One approved from an earlier
  # version of this script launches the bare 'message-mcp' (the link and
  # binary it installed, which stay for it), and is not self-updating.
  if server_registered; then
    already_approved
    return 0
  fi
  # A previous run may have fallen back to the suffixed name; adopt it so
  # re-running does not submit a second server.
  if [ -n "$alt" ] && SERVER_NAME="$alt" server_registered; then
    SERVER_NAME="$alt"
    already_approved
    return 0
  fi

  # Capture with '&& rc=0 || rc=$?' so a non-zero add does not trip set -e.
  # `tried` is the name the messages below refer to - it may not be SERVER_NAME,
  # which only changes once an add succeeds.
  local rc tried="$SERVER_NAME" retry
  submit_one "$tried" && rc=0 || rc=$?

  # A 409 is also what the backend answers while it is still registering the
  # device: the daemon reports "connected" as soon as its socket opens, a
  # moment before the backend has the device row again (just after a restart,
  # or after the device was deleted in the dashboard). The CLI prints only the
  # status, so the two cannot be told apart here. Try the same name twice more,
  # a few seconds apart, before deciding someone else holds it.
  for retry in 1 2; do
    [ "$rc" -ne 0 ] && name_taken "$ADD_OUT" || break
    vlog "409 for '$tried'; the backend may still be registering this device, retrying in ${SETTLE_WAIT}s ($retry/2)"
    sleep "$SETTLE_WAIT"
    submit_one "$tried" && rc=0 || rc=$?
  done

  # Still taken: the name is unique across the backend, not per device, so
  # another device or user holds it. Retry once under a user-scoped name rather
  # than stopping on a conflict the operator has no way to inspect.
  if [ "$rc" -ne 0 ] && name_taken "$ADD_OUT" && [ -n "$alt" ]; then
    warn "'$tried' is held by another device or user on this backend; retrying as '$alt'"
    info "a server under another name may need an admin to approve it"
    tried="$alt"
    submit_one "$tried" && rc=0 || rc=$?
  fi

  if [ "$rc" -ne 0 ]; then
    if name_taken "$ADD_OUT"; then
      warn "'$tried' is taken on this backend by a server or request this device cannot change"
      todo "ask an admin to check '$tried' in the dashboard (${SG_BACKEND}, Servers page), or pick another name: $PROG install --server-name <name>"
      return 0
    fi
    die "sealgate-stdiod server add failed for '$tried'" \
      "check 'sealgate-stdiod status' shows the daemon connected, then re-run: $PROG install"
  fi
  SERVER_NAME="$tried"
  SUBMITTED=1
  if auto_approved "$ADD_OUT"; then
    SERVER_STATE=approved
    ok "'$SERVER_NAME' ($(mcp_launch_short)) is registered; no dashboard approval needed"
  else
    SERVER_STATE=pending
    ok "submitted '$SERVER_NAME' ($(mcp_launch_short)) for approval"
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
    # command + args are the registered launch; channel is the launcher's.
    local a args=""
    mcp_launch_args
    for a in "${MCP_ARGS[@]}"; do args="${args:+$args,}\"$(json_escape "$a")\""; done
    local submitted=false
    [ "$SUBMITTED" -eq 1 ] && submitted=true
    printf '{"mcp_url":"%s","server":"%s","device_label":"%s","command":"%s","args":[%s],"channel":"%s","submitted":%s}\n' \
      "$(json_escape "$mcp_url")" "$(json_escape "$SERVER_NAME")" "$(json_escape "$DEVICE_LABEL")" \
      "$(json_escape "$MCP_COMMAND")" "$args" "$(json_escape "$MCP_CHANNEL")" "$submitted"
    return 0
  fi
  local b=$C_BOLD g=$C_GREEN d=$C_DIM r=$C_RESET
  [ -t 1 ] || { b=; g=; d=; r=; }
  printf '%smcp_url:%s %s%s%s\n' "$b" "$r" "$g" "$mcp_url" "$r"
  printf '%sserver:%s  %s (gateway prefix: %s_*)\n' "$b" "$r" "$SERVER_NAME" "$SERVER_NAME"
  printf '%sdevice:%s  %s (display label)\n' "$b" "$r" "$DEVICE_LABEL"
  if [ "$SUBMITTED" -eq 1 ]; then
    printf '%slaunch:%s  %s (message-mcp %s channel; updates itself)\n' "$b" "$r" "$(mcp_launch_short)" "$MCP_CHANNEL"
  else
    printf '%slaunch:%s  %s is what this script submits; a server approved earlier keeps the launch it was approved with\n' "$b" "$r" "$(mcp_launch_short)"
  fi
  if [ -n "$SG_API_KEY" ]; then
    printf '\n%s# add to Claude Code (gateway auth uses your SealGate API key):%s\n' "$d" "$r"
    printf 'claude mcp add sealgate %s -t http -H "Authorization: Bearer %s" -s user\n' "$mcp_url" "$SG_API_KEY"
  else
    printf '\n%s# the AI client authenticates to the gateway with your SealGate API key or OAuth;%s\n' "$d" "$r"
    printf '%s# pass --sg-api-key to print a ready-to-run claude-mcp-add snippet.%s\n' "$d" "$r"
  fi
}

# SealGate's agent skill (sealgate-gateway), installed by the daemon for the
# AI agents on this machine through the pinned skills.sh CLI, which runs on
# npx (ensure_node put it there). Best effort: on a failure the daemon tries
# again when it next starts. --no-skills (or SEALGATE_SKIP_SKILLS=1) records
# the opt-out instead.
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
  ensure_deps
  record_skill_opt_out
  ensure_stdiod_auth
  ensure_stdiod_supervised

  # STDIOD_CONNECTED: the backend refuses a server request until the device has
  # registered over the tunnel, and answers with a 409 - the same status it uses
  # for a name conflict. Submitting before then produces a 409 that this script
  # would read as "name taken", rename, and fail again, pointing the operator at
  # a conflict that does not exist.
  if [ "$DRY_RUN" -eq 1 ]; then
    submit_messages_server
  elif [ "$STDIOD_CONNECTED" -eq 0 ]; then
    warn "not registering the '$SERVER_NAME' server: the daemon has not registered its device yet"
    todo "check 'sealgate-stdiod status', then re-run: $PROG install"
  else
    submit_messages_server
  fi
  ensure_agent_skill

  printf '\n%s%s== SealGate side wired ==%s\n' "$C_BOLD" "$C_GREEN" "$C_RESET" >&2
  log "remaining human steps are printed above as 'action:' lines."
  case "$SERVER_STATE" in
    approved) todo "ask your agent to link an account, e.g. 'link my WhatsApp'. It sends you a QR code or a sign-in page.";;
    pending)  todo "once '$SERVER_NAME' is approved, ask your agent to link an account, e.g. 'link my WhatsApp'. It sends you a QR code or a sign-in page.";;
  esac
  print_result
}

# update: bring sealgate-stdiod to the newest release on this device's channel
# (or to --stdiod-tag) when that release is NEWER than the installed one, then
# restart the supervised daemon. Never downgrades. No login or server steps.
# message-mcp is not this command's: its launcher updates it every time the
# daemon starts it, so a restart is all it ever needs.
#
# --check only reports: exit 0 when the daemon is current, 10 when it has an
# update, 1 on error. 10, not 2: 2 is what argument parsers (and
# 'sealgate-stdiod' itself, for a mistyped flag) exit with. --json prints one
# object on stdout either way:
#   {"stdiod":{"installed","latest","channel","owner","update_available"},
#    "message_mcp":{"self_updating":true,"channel":"stable|demo"},
#    "update_available":<the daemon's>}
# (message_mcp used to carry installed/latest/path/update_available for the
# binary this script downloaded; the launcher owns that now.)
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
    printf '{"stdiod":{"installed":"%s","latest":"%s","channel":"%s","owner":"%s","update_available":%s},"message_mcp":{"self_updating":true,"channel":"%s"},"update_available":%s}\n' \
      "$(json_escape "$installed")" "$(json_escape "$want")" \
      "$([ "$STDIOD_PRERELEASE" = "1" ] && printf beta || printf stable)" \
      "$owner" "$([ "$current" -eq 1 ] && printf false || printf true)" \
      "$(json_escape "$MCP_CHANNEL")" \
      "$([ "$current" -eq 1 ] && printf false || printf true)"
  fi
  step "sealgate-stdiod ${installed:-?} installed; newest $(stdiod_channel_name): $want"
  info "message-mcp updates itself: its launcher fetches the newest $MCP_CHANNEL release each time the daemon starts it"
  if [ "$current" -eq 1 ]; then
    ok "$(stdiod_current_line "$installed" "$want")"
    # The daemon is not restarted here, but its next start must see the opt-out.
    [ "$CHECK_ONLY" -eq 1 ] || record_skill_opt_out
    return 0
  fi
  if [ "$CHECK_ONLY" -eq 1 ]; then
    warn "sealgate-stdiod update available: ${installed:-?} -> $want"
    todo "$(stdiod_update_hint "$owner")"
    exit 10
  fi
  [ "$owner" = "oneliner" ] \
    || die "this sealgate-stdiod is not one this script updates ($owner), so it is left alone" \
           "$(stdiod_update_hint "$owner")"
  confirm "update sealgate-stdiod ${installed:-?} -> $want and restart the daemon?" || die "aborted" ""
  if [ "$DRY_RUN" -eq 1 ]; then
    info "would download $STDIOD_TARGET_TAG and replace $HOME/.local/bin/sealgate-stdiod"
    info "would restart the daemon"
    return 0
  fi
  install_stdiod_prebuilt \
    || die "could not update sealgate-stdiod to $STDIOD_TARGET_TAG (see the warnings above); ${installed:-the old version} is still installed" \
           "retry, or pin a release with --stdiod-tag <tag> (list them: $PROG tags)"
  record_skill_opt_out
  if restart_stdiod_if_supervised; then
    info "waiting up to ${CONNECT_WAIT}s for the daemon to reconnect"
    if wait_stdiod_connected "$CONNECT_WAIT"; then
      ok "daemon reconnected"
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

# Doctor lines on message-mcp: the daemon must find npx to start the launcher,
# which keeps message-mcp itself current. Returns 1 when npx is missing here or
# not on the daemon's PATH.
doctor_message_mcp() {
  local rc=0
  report_npx || rc=1
  info "message-mcp runs as $(mcp_launch_short); the launcher downloads, verifies and updates it on every start"
  report_legacy_message_mcp
  return "$rc"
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
    info "SealGate agent skill not installed yet: the daemon installs it on start once an AI agent and Node are present (or run: sealgate-stdiod setup install-skills)"
  fi
}

cmd_doctor() {
  step "Doctor"
  local allgood=1
  if command -v sealgate-stdiod >/dev/null 2>&1; then ok "sealgate-stdiod"; else warn "sealgate-stdiod missing"; allgood=0; fi
  doctor_message_mcp || allgood=0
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
  # installed (see cli/status.rs).
  if ! command -v sealgate-stdiod >/dev/null 2>&1; then
    warn "cannot check the daemon: sealgate-stdiod is not installed"; allgood=0
  else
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
  # would read as "not approved yet".
  if [ "$cred" = "live" ]; then
    if server_registered; then
      ok "server '$SERVER_NAME' approved on this device"
    else
      warn "server '$SERVER_NAME' is not approved on this device yet: pending in the dashboard, or not submitted (run '$PROG install')"
    fi
  else
    info "skipped the '$SERVER_NAME' server check: it needs a working credential"
  fi
  if [ "$allgood" -eq 1 ]; then ok "core checks passed"; else die "some checks failed (see above)" "$fix"; fi
}

# tags: list the releases the daemon binary can be pulled from, so --stdiod-tag
# does not have to be guessed. The rows are DATA and go to stdout; headings and
# hints go to stderr. Every row is TAG CHANNEL FOR-THIS-MACHINE:
#
#   newest daemon for this machine:
#     install-messages.sh tags | awk '$3 == "yes" { print $1; exit }'
#
# message-mcp has no rows: its launcher always runs the newest release on its
# channel, so there is no tag to pin.
cmd_tags() {
  local pair asset has_jq=1 json
  command -v jq >/dev/null 2>&1 || {
    has_jq=0
    warn "jq not installed: the last column reads 'unknown' (cannot inspect assets)"
  }
  if pair="$(stdiod_release_asset)"; then
    asset="${pair%% *}"
    step "Releases on $STDIOD_REPO carrying $asset"
    json="$(curl_quiet -m 20 "https://api.github.com/repos/$STDIOD_REPO/releases?per_page=100")" \
      || die "could not reach the GitHub API" "check connectivity, or browse https://github.com/$STDIOD_REPO/releases"
    printf '%-24s %-11s %s\n' "TAG" "CHANNEL" "DAEMON" >&2
    if [ "$has_jq" -eq 1 ]; then
      printf '%s' "$json" | jq -r --arg a "$asset" '
        sort_by(.tag_name | [scan("[0-9]+") | tonumber]) | reverse | .[]
        | select(.draft | not)
        | [ .tag_name,
            (if .prerelease then "demo" else "stable" end),
            (if any(.assets[]?; .name == $a) then "yes" else "no" end)
          ] | @tsv' \
        | awk -F'\t' '{ printf "%-24s %-11s %s\n", $1, $2, $3 }'
    else
      printf '%s' "$json" \
        | grep -oE '"(tag_name|prerelease)": *("[^"]*"|true|false)' \
        | sed -E 's/.*: *"?([^"]*)"?$/\1/' \
        | paste - - \
        | awk -F'\t' '{ printf "%-24s %-11s %s\n", $1, ($2 == "true" ? "demo" : "stable"), "unknown" }'
    fi
  else
    warn "no prebuilt sealgate-stdiod exists for $(uname -s)/$(uname -m); build it instead: $PROG install --from-source"
  fi
  log ""
  info "install from one:   $PROG install --stdiod-tag <tag>"
  info "newest stable:      $PROG install            (or --release)"
  info "newest demo build:  $PROG install --demo     (or --stdiod-prerelease)"
  info "message-mcp is not listed: its launcher runs the newest release on its channel ($MCP_CHANNEL)"
}

cmd_status() {
  need_cmd sealgate-stdiod
  local st
  run sealgate-stdiod status && st=0 || st=$?
  local node_v
  if command -v node >/dev/null 2>&1 && node_v="$(node --version 2>/dev/null)" && [ -n "$node_v" ]; then
    ok "Node $node_v: $(command -v node)"
  else
    warn "Node is not installed (run: $PROG install)"
  fi
  report_npx || true
  info "message-mcp runs as $(mcp_launch_short) and updates itself"
  report_legacy_message_mcp
  return "$st"
}

cmd_mcp_url() { print_result; }

# The server names this device still has, other than this script's own
# (SERVER_NAME and the suffixed fallback). Sets OTHER_SERVERS (space
# separated) and returns 1 when the list could not be read.
OTHER_SERVERS=""
other_servers() {
  local json names n
  json="$(sd server list --json 2>/dev/null)" || return 1
  if command -v jq >/dev/null 2>&1; then
    names="$(printf '%s' "$json" | jq -r '.[]?.name // empty' 2>/dev/null)" || return 1
  else
    names="$(printf '%s' "$json" | grep -oE '"name": *"[^"]*"' | sed -E 's/.*"([^"]*)"$/\1/' || true)"
  fi
  OTHER_SERVERS=""
  for n in $names; do
    [ "$n" = "$SERVER_NAME" ] && continue
    [ -n "${MCP_ALT_NAME:-}" ] && [ "$n" = "$MCP_ALT_NAME" ] && continue
    OTHER_SERVERS="${OTHER_SERVERS:+$OTHER_SERVERS }$n"
  done
  return 0
}

# True when another installer (install-beeper.sh's oneliner-<profile>, the
# desktop app, ...) has an install record for this profile, so stdiod's own
# `uninstall --installer` keeps the profile and the service for it.
other_install_record() {
  local f
  for f in "$(stdiod_root)"/installs/*.json; do
    [ -f "$f" ] || continue
    [ "$(basename "$f" .json)" = "$(installer_id)" ] && continue
    grep -qE "\"profile\": *\"$SG_PROFILE\"" "$f" 2>/dev/null && return 0
  done
  return 1
}

# The daemon is shared: install-beeper.sh (and any other SealGate install)
# may run servers on the same device and profile. So uninstall withdraws only
# this script's server and binary, and stops the daemon only when nothing
# else needs it:
#   - with profiles, `uninstall --installer messages-<profile>` drops this
#     script's install record; stdiod keeps the profile and the service while
#     another install record remains (see installs.rs);
#   - if the device still has other servers and no other install record
#     claims the profile (a server added by hand, or by a script from before
#     install records), the daemon is left running and the command to stop it
#     is printed;
#   - a daemon from before profiles has no records: it is stopped only when
#     no other server is left.
cmd_uninstall() {
  confirm "withdraw the '$SERVER_NAME' request/server and uninstall this install (the stdiod daemon stays while other servers or SealGate installs use it)?" || die "aborted" ""
  if [ "$PURGE" -eq 1 ]; then
    confirm "also delete message-mcp's data in $(message_mcp_data_dir) (linked accounts and stored messages)?" \
      || die "aborted; nothing was removed" "drop --purge to keep the data"
  fi
  local stop_failed=0 keep_daemon=0
  if command -v sealgate-stdiod >/dev/null 2>&1; then
    resolve_profile
    local suffix; suffix="$(stdiod_uid_suffix)"
    MCP_ALT_NAME=""; [ -n "$suffix" ] && MCP_ALT_NAME="${SERVER_NAME}-${suffix}"
    run sealgate-stdiod ${SG_PROFILE:+--profile "$SG_PROFILE"} server remove "$SERVER_NAME" || true
    # The name a 409 made install fall back to, if this device has it.
    if [ -n "$MCP_ALT_NAME" ] && SERVER_NAME="$MCP_ALT_NAME" server_registered; then
      run sealgate-stdiod ${SG_PROFILE:+--profile "$SG_PROFILE"} server remove "$MCP_ALT_NAME" || true
    fi
    # others: 1 the device has other servers, 0 it has none, 2 unknown (the
    # list could not be read, e.g. offline).
    local others=2
    if other_servers; then
      if [ -n "$OTHER_SERVERS" ]; then others=1; else others=0; fi
    else
      OTHER_SERVERS="(the server list could not be read)"
    fi
    if [ -n "$SG_PROFILE" ]; then
      # With profiles, stdiod's install records already keep a shared daemon
      # running; only servers no record accounts for need this guard.
      if [ "$others" -eq 1 ] && ! other_install_record; then keep_daemon=1; fi
    elif [ "$others" -ne 0 ]; then
      keep_daemon=1
    fi
    if [ "$keep_daemon" -eq 1 ]; then
      info "kept the stdiod daemon: this device still has other servers: $OTHER_SERVERS"
      if [ -n "$SG_PROFILE" ]; then
        info "to stop it anyway: sealgate-stdiod --profile $SG_PROFILE uninstall --installer $(installer_id)"
      else
        info "to stop it anyway: sealgate-stdiod uninstall"
      fi
    elif [ -n "$SG_PROFILE" ]; then
      # Only this script's part: its install record goes, and the service
      # keeps running while another SealGate install remains.
      if run sealgate-stdiod --profile "$SG_PROFILE" uninstall --installer "$(installer_id)"; then
        # The skill belongs to the computer: remove it only once no service
        # remains to add it back (status exit 4: not installed).
        local st
        sealgate-stdiod status >/dev/null 2>&1 && st=0 || st=$?
        if [ "$st" -eq 4 ] || [ "$DRY_RUN" -eq 1 ]; then
          run sealgate-stdiod setup remove-skills >&2 || true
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
    warn "sealgate-stdiod is not on PATH, so no server was withdrawn, no daemon was stopped and no agent skill removed"
    todo "if it is installed elsewhere, run '<path>/sealgate-stdiod server remove $SERVER_NAME', then '<path>/sealgate-stdiod uninstall'"
  fi
  # A binary and link an older version of this script installed go even when
  # the daemon stays: the server was withdrawn above, so nothing spawns them.
  # The link only when it is ours: a message-mcp someone else put in
  # ~/.local/bin stays. The launcher's own cache is left to the launcher, and
  # Node to whoever else may use it.
  if message_mcp_link_ours; then
    run rm -f "$(message_mcp_link)"
    [ "$DRY_RUN" -eq 1 ] || ok "removed $(message_mcp_link)"
  fi
  local dir; dir="$(message_mcp_dir)"
  if [ -e "$dir" ]; then
    run rm -rf "$dir"
    [ "$DRY_RUN" -eq 1 ] || ok "removed $dir"
  fi
  if [ "$PURGE" -eq 1 ]; then
    local data; data="$(message_mcp_data_dir)"
    if [ -e "$data" ]; then
      run rm -rf "$data"
      [ "$DRY_RUN" -eq 1 ] || ok "deleted message-mcp's data: $data"
    else
      info "no message-mcp data at $data"
    fi
  else
    [ -e "$(message_mcp_data_dir)" ] && info "kept message-mcp's data (linked accounts, messages) in $(message_mcp_data_dir); delete it with: $PROG uninstall --purge --yes"
  fi
  [ "$stop_failed" -eq 0 ] \
    || die "sealgate-stdiod uninstall failed (see above): the daemon may still run, and its agent skill was left in place" \
           "fix the error above, then re-run: $PROG uninstall"
  log "uninstall complete. Approved-server removal may need a dashboard/admin action."
}

# This script's install record id for stdiod (`install --installer`). Its own,
# so stdiod can tell it apart from install-beeper.sh's oneliner-<profile>
# when both serve one profile. stdiod caps an id at 48 characters.
installer_id() { printf 'messages-%s' "$SG_PROFILE" | cut -c1-48; }

# ===========================================================================
# Help
# ===========================================================================
usage() {
  # UNQUOTED heredoc delimiter, deliberately: $PROG, $STDIOD_REPO and friends
  # have to interpolate. The cost is that backticks in here are COMMAND
  # SUBSTITUTION, not quoting. Quote command names with 'single quotes'.
  cat >&2 <<EOF
install-messages.sh - wire message-mcp into the SealGate MCP gateway (macOS; Linux experimental)

message-mcp lets an AI agent read and reply to your WhatsApp, Telegram, Google
Messages, Messenger, Instagram, LinkedIn, X DMs and LINE from this computer.
This installs Node and the SealGate tunnel daemon and registers message-mcp's
npm launcher as a server; the launcher downloads, verifies and updates
message-mcp itself every time it starts.
On Windows use install-messages.ps1 instead (same commands and flags), from PowerShell:
  $WINDOWS_ONE_LINER

Usage:
  $PROG [command] [flags]        (no command runs 'install')

Commands:
  install     Deps (Node/npx + daemon), device auth, supervise daemon, submit the server.
              Re-running it also updates the daemon this script installed.
  update      Update sealgate-stdiod to its newest release and restart the daemon
              (--check: report only; exit 10 when it has an update). message-mcp
              needs no update: its launcher keeps it current.
  doctor      Check prerequisites and current state (read-only)
  status      Show stdiod daemon, Node/npx and message-mcp launch status
  tags        List releases the sealgate-stdiod binary can be pulled from
  mcp-url     Print the SealGate MCP URL and client snippet
  uninstall   Withdraw the server, and remove the supervisor unit when no other
              server or SealGate install uses the daemon

Common flags (also settable as UPPER_SNAKE env vars):
  --sg-backend URL     SealGate backend        (SG_BACKEND, default $SG_BACKEND)
  --sg-profile NAME    stdiod profile for this backend's sign-in (SG_PROFILE). By
                       default the backend's own: release, demo, local, ...
  --demo               Shortcut for --sg-backend https://demo-dashboard.sealgate.ai (main deploy).
                       Also selects the DEMO daemon build (newest v*-beta.N).
  --release            Shortcut for --sg-backend https://dashboard.sealgate.ai (the default).
                       Also selects the STABLE daemon build.
  --local              Shortcut for --sg-backend http://127.0.0.1:3001, a backend run from
                       a checkout of the product repo.
                       With none of these set, commands follow the backend this device
                       is already authorized to (from stdiod config), and the daemon
                       channel follows that backend.
  --sg-api-key KEY     SealGate API key for the client snippet only (SG_API_KEY)
  --server-name NAME   Tunnel server name, and the gateway tool prefix
                       (SERVER_NAME, default messages)
  --device-label TEXT  Label for this script's own output only (DEVICE_LABEL,
                       default this host's short name). It does NOT name the
                       stdiod device record.
                       The server is registered as message-mcp's npm launcher:
                         npx -y https://github.com/$MESSAGE_MCP_REPO/releases/latest/download/message-mcp-npm.tgz --channel <channel>
                       which a dashboard can auto-approve. The channel follows the
                       backend (demo for a demo backend, else stable);
                       MESSAGE_MCP_CHANNEL=stable|demo pins it. message-mcp itself
                       is downloaded, verified and updated by the launcher, so
                       there is no message-mcp tag to pin (--mcp-tag is gone).
  --no-skills          Do not install SealGate's agent skill (sealgate-gateway) for the
                       AI agents on this machine, and keep the daemon from installing it
                       (SEALGATE_SKIP_SKILLS=1 does the same; 'update' records it too).
  --no-open            Headless device auth: print the approval URL, do not open a browser
  --relogin            Force a fresh device authorization even if already authorized
  --new-device         Register as a NEW device instead of re-binding to the one
                       this machine already has. Implies --relogin.
  --no-install-deps    Do not install missing deps; print the manual step instead.
  --install-deps       On by default. Auto-install missing deps: node/npx (official
                       Node.js LTS download into ~/.local, no sudo, no password)
                       and sealgate-stdiod (prebuilt release download, no Rust
                       needed). Both are sha256-verified.
  --node-version VER   Pin the userspace Node.js build, e.g. v24.20.0 (NODE_VERSION,
                       default: newest LTS from nodejs.org).
  --interactive        Prompt before each action instead of assuming yes. Needs a
                       terminal, so not usable through 'curl | bash'. Only
                       'install' and 'update' assume yes; 'uninstall' always needs
                       --yes or --interactive.
  --stdiod-tag TAG     Pin the release the sealgate-stdiod binary comes from,
                       e.g. v0.6.6 (STDIOD_TAG; STDIOD_REPO overrides the repo,
                       default $STDIOD_REPO).
  --stdiod-prerelease  Force the DEMO daemon channel (STDIOD_PRERELEASE=1).
  --stdiod-release     Force the STABLE daemon channel (STDIOD_PRERELEASE=0).
                       With neither set the daemon channel follows the backend.
  --from-source        Build sealgate-stdiod with cargo instead of downloading it
                       (needs Rust, a C toolchain and a checkout of this repo).
  --purge              uninstall only: also delete message-mcp's data (linked
                       accounts, messages) in $(message_mcp_data_dir).
                       Asks first; non-interactively it needs --yes.
  --check              update only: report, change nothing
  --dry-run            Print what would run; change nothing
  --yes                Skip confirmations
  --json               Machine-readable output where supported
  --no-color           Disable colored output (also honors NO_COLOR)
  --verbose            Debug logging on stderr
  -h, --help           This help

Examples:
  # Agent-friendly: headless device auth against the demo backend
  $PROG install --yes --no-open --demo

  # Preview without changing anything
  $PROG install --dry-run

  # Update the daemon (message-mcp updates itself)
  $PROG update

Exit codes: 0 ok, 1 error (message + fix printed to stderr),
            10 'update --check' found an update.
EOF
}

subcmd_help() {
  case "$1" in
    install)  log "install - install Node/npx and sealgate-stdiod, authorize this device, supervise the daemon"
              log "  and submit the '$SERVER_NAME' server (message-mcp's self-updating npm launcher). Idempotent; safe to re-run."
              log "  optional: --sg-backend, --no-open, --install-deps, --yes, --dry-run, --no-skills,"
              log "            --node-version <ver>, --stdiod-tag <tag>, --from-source (build the daemon instead of downloading it)."
              log "  MESSAGE_MCP_CHANNEL=stable|demo pins the launcher's channel (default: follows the backend).";;
    mcp-url)  log "mcp-url - print the gateway URL + client snippet. pass --sg-api-key for a ready-to-run snippet. supports --json.";;
    update)   log "update - bring sealgate-stdiod to its newest release and restart the daemon."
              log "  Only replaces a daemon this script installed (~/.local/bin); one from the desktop app"
              log "  updates with the app. message-mcp updates itself through its launcher."
              log "  optional: --check (report only, exit 10 if outdated), --json,"
              log "  --stdiod-tag <tag>, --stdiod-release / --stdiod-prerelease, --dry-run.";;
    status)   log "status - show stdiod daemon, Node/npx and message-mcp launch status.";;
    doctor)   log "doctor - verify prerequisites and current state (read-only).";;
    uninstall)log "uninstall - withdraw the server, remove a message-mcp binary an older version of this script"
              log "  installed, and remove the supervisor unit when nothing else uses the daemon."
              log "  pass --yes to skip the prompt; --purge also deletes message-mcp's data.";;
    tags)     log "tags - list releases sealgate-stdiod can come from, and whether each carries"
              log "  a binary for this platform. Feed a tag to --stdiod-tag.";;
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
  [ "$PURGE" -eq 1 ] && [ "$cmd" != "uninstall" ] && die "--purge only goes with 'uninstall'" "$PROG uninstall --purge --yes"
  # Default the backend to the device's authorized session unless set explicitly,
  # then match the daemon channel to whatever backend that settled on.
  resolve_backend
  resolve_stdiod_channel
  # Only the commands that show or submit the launch need its channel, so a
  # bad MESSAGE_MCP_CHANNEL cannot block uninstall, tags or help.
  case "$cmd" in
    install|""|update|doctor|status|mcp-url)
      resolve_mcp_channel
      [ -z "${MESSAGE_MCP_TAG:-}" ] \
        || warn "MESSAGE_MCP_TAG is ignored: message-mcp updates itself through its launcher, on its channel ($MCP_CHANNEL)"
      ;;
  esac

  case "$cmd" in
    install)    cmd_install;;
    update)     cmd_update;;
    doctor)     cmd_doctor;;
    status)     cmd_status;;
    mcp-url)    cmd_mcp_url;;
    uninstall)  cmd_uninstall;;
    tags)       cmd_tags;;
    "")         cmd_install;;
    help|-h|--help) usage;;
    *) die "unknown command: $cmd" "run '$PROG --help' for the command list";;
  esac
}

main "$@"
