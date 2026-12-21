#!/usr/bin/env bash
#
# CI checks for install-messages.sh. Nothing here installs anything outside a
# throwaway HOME: sealgate-stdiod, npx and node are stubs that only log or
# answer --version, nothing is downloaded (Node only ever as a --dry-run
# preview), and PATH is cut down so no real daemon, Node or jq on this machine
# takes part.
#
#   bash crates/stdiod/scripts/test-install-messages.sh
set -uo pipefail

SCRIPT="${1:-$(cd "$(dirname "$0")" && pwd)/install-messages.sh}"
TMP="$(mktemp -d)"
HTTP_PID=""
trap '[ -n "$HTTP_PID" ] && kill "$HTTP_PID" 2>/dev/null; rm -rf "$TMP"' EXIT
FAILURES=0

check() {
  local name="$1"; shift
  if "$@"; then echo "  ok   $name"; else echo "  FAIL $name"; FAILURES=$((FAILURES + 1)); fi
}
has() { grep -q -- "$1" <<<"$2"; }
lacks() { ! grep -q -- "$1" <<<"$2"; }

# Only system tools: a real sealgate-stdiod, npx or jq elsewhere on PATH must
# not change what the script does here.
BASE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
# Nor may a SealGate.app installed on this machine: the script also looks in
# /Applications and asks Spotlight. Tests that want an app set their own.
export SEALGATE_APP_PATHS=""

echo "== syntax"
check "bash -n" bash -n "$SCRIPT"

# The same substitution the backend route performs.
BAKED="$TMP/baked.sh"
sed -e 's#__SEALGATE_BACKEND__#https://msg.example#' \
    -e 's#__SEALGATE_SCRIPT_URL__#https://msg.example/install-messages.sh#' \
    -e 's#__SEALGATE_PROFILE__#msg-example#' "$SCRIPT" >"$BAKED"
SAVED="$TMP/config.toml"
printf 'backend_url = "https://saved.example"\n' >"$SAVED"

# Piped, as `curl ... | bash -s --` runs it: $0 is bash, not a file.
piped() { local file="$1"; shift; HOME="$TMP/empty" PATH="$BASE_PATH" NO_COLOR=1 bash -s -- "$@" <"$file" 2>&1; }
json_field() { sed -n 's/.*"'"$1"'":"\([^"]*\)".*/\1/p'; }
mcp_url() { local file="$1"; shift; piped "$file" mcp-url --json "$@" | json_field mcp_url; }

help_unfilled="$(piped "$SCRIPT" --help)"
help_baked="$(piped "$BAKED" --help)"

echo "== unfilled (the GitHub copy)"
check "defaults to the release backend" has 'SG_BACKEND, default https://dashboard.sealgate.ai)' "$help_unfilled"
check "re-run hints name the GitHub URL of this script" \
  has 'curl -fsSL https://raw.githubusercontent.com/.*/install-messages.sh | bash -s --' "$help_unfilled"
check "the Windows one-liner is install-messages.ps1, typed into PowerShell" \
  grep -q '^  irm https://raw.githubusercontent.com/.*/install-messages.ps1 | iex$' <<<"$help_unfilled"
check "nothing chose a backend, so the saved session is adopted" \
  test "$(SEALGATE_STDIOD_CONFIG="$SAVED" mcp_url "$SCRIPT")" = "https://saved.example/mcp"

echo "== filled in by a deployment"
check "defaults to that deployment" has 'SG_BACKEND, default https://msg.example)' "$help_baked"
check "re-run hints name that deployment's URL" has 'curl -fsSL https://msg.example/install-messages.sh | bash -s --' "$help_baked"
check "the Windows one-liner names that deployment" \
  grep -q '^  irm https://msg.example/install-messages.ps1 | iex$' <<<"$help_baked"
check "it counts as a choice, so a saved session does not override it" \
  test "$(SEALGATE_STDIOD_CONFIG="$SAVED" mcp_url "$BAKED")" = "https://msg.example/mcp"
check "SG_BACKEND still wins over it" \
  test "$(SG_BACKEND=https://env.example SEALGATE_STDIOD_CONFIG="$SAVED" mcp_url "$BAKED")" = "https://env.example/mcp"
check "--sg-backend still wins over it" \
  test "$(SEALGATE_STDIOD_CONFIG="$SAVED" mcp_url "$BAKED" --sg-backend https://flag.example)" = "https://flag.example/mcp"
check "no placeholder is left in the served copy" bash -c '! grep -q "__SEALGATE_" "$1"' _ "$BAKED"
check "the served profile name is the one the script uses" \
  bash -c 'grep -q "^BAKED_PROFILE='"'"'msg-example'"'"'" "$1"' _ "$BAKED"

echo "== CLI surface"
for c in install update doctor status tags mcp-url uninstall; do
  check "help lists '$c'" grep -qE "^  $c +[A-Z]" <<<"$help_unfilled"
  out="$(piped "$SCRIPT" "$c" --help)"; rc=$?
  check "'$c --help' prints help and exits 0" bash -c '[ "$1" -eq 0 ] && [ -n "$2" ]' _ "$rc" "$out"
done
check "no 'preauth' command" lacks 'preauth' "$help_unfilled"
out="$(piped "$SCRIPT" preauth)"; rc=$?
check "'preauth' is an unknown command" bash -c '[ "$1" -ne 0 ] && grep -q "unknown command: preauth" <<<"$2"' _ "$rc" "$out"
for f in --oauth-wait --beeper-wait --no-preauth; do
  out="$(piped "$SCRIPT" install "$f" 5)"; rc=$?
  check "Beeper-only flag $f is rejected" bash -c '[ "$1" -ne 0 ] && grep -q "unknown flag: $2" <<<"$3"' _ "$rc" "$f" "$out"
done
check "help documents --node-version and NODE_VERSION" has '--node-version VER .*NODE_VERSION' "$help_unfilled"
check "help documents the launcher and MESSAGE_MCP_CHANNEL" \
  bash -c 'grep -q "npx -y https://github.com/Edison-Watch/message-mcp/releases/latest/download/message-mcp-npm.tgz --channel <channel>" <<<"$1" && grep -q "MESSAGE_MCP_CHANNEL=stable|demo" <<<"$1"' _ "$help_unfilled"
check "help no longer offers --mcp-tag" lacks '--mcp-tag TAG' "$help_unfilled"
out="$(piped "$SCRIPT" install --mcp-tag v0.3.0)"; rc=$?
check "--mcp-tag is rejected, with the reason" \
  bash -c '[ "$1" -ne 0 ] && grep -q "mcp-tag is no longer supported: message-mcp updates itself through its npm launcher" <<<"$2"' _ "$rc" "$out"
out="$(piped "$SCRIPT" update --mcp-tag)"; rc=$?
check "--mcp-tag without a value is rejected the same way" \
  bash -c '[ "$1" -ne 0 ] && grep -q "no longer supported" <<<"$2"' _ "$rc" "$out"
out="$(piped "$SCRIPT" install --node-version)"; rc=$?
check "--node-version needs a value" bash -c '[ "$1" -ne 0 ] && grep -q "flag .--node-version. needs a value" <<<"$2"' _ "$rc" "$out"
out="$(piped "$SCRIPT" install --purge --dry-run)"; rc=$?
check "--purge only goes with uninstall" bash -c '[ "$1" -ne 0 ] && grep -q "only goes with .uninstall." <<<"$2"' _ "$rc" "$out"
out="$(piped "$SCRIPT" install stray)"; rc=$?
check "a stray argument is rejected" bash -c '[ "$1" -ne 0 ] && grep -q "unexpected argument: stray" <<<"$2"' _ "$rc" "$out"

echo "== the registered launch (mcp-url --json)"
URL="https://github.com/Edison-Watch/message-mcp/releases/latest/download/message-mcp-npm.tgz"
launch_json() { piped "$SCRIPT" mcp-url --json "$@" | grep '^{'; }
want_json() { printf '"command":"npx","args":\\["-y","%s","--channel","%s"\\],"channel":"%s","submitted":false}$' "$URL" "$1" "$1"; }
check "the release backend runs the stable launcher" grep -q "$(want_json stable)" <<<"$(launch_json)"
check "--demo runs the demo launcher" grep -q "$(want_json demo)" <<<"$(launch_json --demo)"
check "any demo-* host counts as demo" grep -q "$(want_json demo)" <<<"$(launch_json --sg-backend https://demo-x.example)"
check "and any *-demo.* host" grep -q "$(want_json demo)" <<<"$(launch_json --sg-backend https://sg-demo.example)"
check "a local backend runs stable" grep -q "$(want_json stable)" <<<"$(launch_json --local)"
DEMO_SAVED="$TMP/demo-config.toml"
printf 'backend_url = "https://demo-dashboard.sealgate.ai"\n' >"$DEMO_SAVED"
check "a demo backend inherited from the saved session counts" \
  grep -q "$(want_json demo)" <<<"$(SEALGATE_STDIOD_CONFIG="$DEMO_SAVED" launch_json)"
check "MESSAGE_MCP_CHANNEL=demo pins demo on the release backend" \
  grep -q "$(want_json demo)" <<<"$(MESSAGE_MCP_CHANNEL=demo launch_json --release)"
check "MESSAGE_MCP_CHANNEL=stable pins stable on the demo backend" \
  grep -q "$(want_json stable)" <<<"$(MESSAGE_MCP_CHANNEL=stable launch_json --demo)"
out="$(MESSAGE_MCP_CHANNEL=beta piped "$SCRIPT" mcp-url --json)"; rc=$?
check "an invalid MESSAGE_MCP_CHANNEL is rejected" \
  bash -c '[ "$1" -ne 0 ] && grep -q "MESSAGE_MCP_CHANNEL must be .stable. or .demo., not .beta." <<<"$2"' _ "$rc" "$out"
check "no binary path in the JSON any more" lacks '"message_mcp"' "$(launch_json)"
check "mcp-url says the launch is what it would submit, not what runs" \
  has 'is what this script submits; a server approved earlier keeps the launch it was approved with' "$(piped "$SCRIPT" mcp-url)"
out="$(MESSAGE_MCP_CHANNEL=beta piped "$SCRIPT" uninstall --dry-run)"; rc=$?
check "a bad MESSAGE_MCP_CHANNEL does not block uninstall" \
  bash -c '[ "$1" -eq 0 ] && ! grep -q "MESSAGE_MCP_CHANNEL must be" <<<"$2"' _ "$rc" "$out"
check "the human output shows the short launch" has '^launch:  npx ... --channel stable' "$(piped "$SCRIPT" mcp-url)"
check "the server name defaults to 'messages'" \
  test "$(piped "$SCRIPT" mcp-url --json | json_field server)" = "messages"
check "SERVER_NAME sets it" \
  test "$(SERVER_NAME=msgs piped "$SCRIPT" mcp-url --json | json_field server)" = "msgs"


# A stub sealgate-stdiod: logs every call, signs in as profile 'release', and
# answers the few commands the script reads. Its behavior is set by STUB_*.
STUB_SRC="$TMP/stub-stdiod"
cat >"$STUB_SRC" <<'EOF'
#!/bin/sh
[ -z "${STUB_LOG:-}" ] || echo "$*" >>"$STUB_LOG"
[ "$1" = "--profile" ] && shift 2
prof="$HOME/.config/sealgate-stdiod/profiles/release"
case "$1" in
  --version) echo "sealgate-stdiod ${STUB_VERSION:-0.6.23}";;
  profiles)  echo release;;
  status)    exit "${STUB_STATUS:-4}";;
  install)   mkdir -p "$prof"
             # STUB_PID: the daemon's pid, written as the daemon writes it
             # (pretty, two-space indent), after a servers[] entry whose own
             # pid is STUB_CHILD_PID.
             if [ -n "${STUB_CONNECT:-}" ]; then
               if [ -n "${STUB_PID:-}" ]; then
                 printf '{\n  "connection_state": "connected",\n  "servers": [\n    {\n      "name": "messages",\n      "pid": %s\n    }\n  ],\n  "pid": %s\n}\n' \
                   "${STUB_CHILD_PID:-1}" "$STUB_PID" >"$prof/state.json"
               else
                 printf '{"connection_state":"connected"}\n' >"$prof/state.json"
               fi
             fi;;
  server)
    case "$2" in
      list) echo "${STUB_SERVERS:-[]}";;
      # STUB_UNREGISTERED=N: the first N adds 409 as a device the backend
      # has not registered yet would.
      add)  n=$(( $(cat "$HOME/.stub-adds" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$HOME/.stub-adds"
            if [ "$n" -le "${STUB_UNREGISTERED:-0}" ]; then
              echo "create server request returned HTTP 409"; exit 1
            fi
            if [ "$3" = "${STUB_TAKEN:-}" ] && [ ! -e "$HOME/.stub-withdrawn-$3" ]; then
              echo "create server request returned HTTP 409"; exit 1
            fi
            echo "${STUB_ADD_OUT:-Submitted request '$3' for approval (request ID 7).}";;
      # STUB_PENDING: the 409 was this device's own pending request, which
      # remove withdraws; otherwise another device holds the name.
      remove) if [ -n "${STUB_PENDING:-}" ] && [ "$3" = "${STUB_TAKEN:-}" ]; then
                : >"$HOME/.stub-withdrawn-$3"; echo "Withdrew pending request '$3'."
              else
                echo "No pending request named '$3'. Approved server removal requires dashboard/admin action."
              fi;;
    esac;;
  setup)     [ -z "${STUB_OLD:-}" ] || exit 2;;
  uninstall) [ -z "${STUB_FAIL:-}" ] || exit 1;;
esac
exit 0
EOF
chmod +x "$STUB_SRC"

# A HOME with the stub daemon where this script installs it (~/.local/bin).
# Stand-ins for a userspace Node in ~/.local/bin.
STUB_NPX="$TMP/stub-npx"
printf '#!/bin/sh\nexit 0\n' >"$STUB_NPX"; chmod +x "$STUB_NPX"
STUB_NODE="$TMP/stub-node"
printf '#!/bin/sh\n[ "$1" = --version ] && echo v24.20.0\nexit 0\n' >"$STUB_NODE"; chmod +x "$STUB_NODE"

# A HOME with the stub daemon where this script installs it (~/.local/bin),
# and Node (npx, node) there too unless $2 is "no-node".
new_home() {
  local h="$TMP/home-$1"
  rm -rf "$h"; mkdir -p "$h/.local/bin" "$h/.config/sealgate-stdiod/profiles/release"
  cp "$STUB_SRC" "$h/.local/bin/sealgate-stdiod"
  if [ "${2:-}" != "no-node" ]; then
    cp "$STUB_NPX" "$h/.local/bin/npx"; cp "$STUB_NODE" "$h/.local/bin/node"
  fi
  printf '%s' "$h"
}
# Run the script in HOME $1 with the remaining arguments; no stdin.
in_home() {
  local h="$1"; shift
  HOME="$h" XDG_CONFIG_HOME="$h/.config" XDG_DATA_HOME="$h/.local/share" PATH="$BASE_PATH" \
    MESSAGE_MCP_DAEMON_PATH="${DAEMON_PATH:-$h/brew/bin:$h/.local/bin:/usr/bin:/bin}" \
    NO_COLOR=1 CONNECT_WAIT=4 SETTLE_WAIT="${SETTLE_WAIT:-0}" bash "$SCRIPT" "$@" </dev/null 2>&1
}
# The binary and link the old version of this script installed.
mcp_bin_of() { printf '%s/.local/share/sealgate/message-mcp/message-mcp' "$1"; }
put_old_mcp() {
  local b; b="$(mcp_bin_of "$1")"
  mkdir -p "$(dirname "$b")"
  printf '#!/bin/sh\n[ "$1" = --version ] && echo "message-mcp %s"\nexit 0\n' "$2" >"$b"
  chmod +x "$b"; printf 'v%s\n' "$2" >"$(dirname "$b")/VERSION"
  ln -sfn "$b" "$1/.local/bin/message-mcp"
}
# The exact `server add` the script runs (as the stub logs it), for $1 = name
# and $2 = channel.
add_line() {
  printf -- '--profile release server add %s --display-name Messages --command npx --arg=-y --arg=%s --arg=--channel --arg=%s' \
    "$1" "$URL" "$2"
}
# A system npx (on BASE_PATH) would hide a missing one; skip those checks then.
SYS_NPX="$(PATH="$BASE_PATH" command -v npx || true)"

echo "== install --dry-run (stub daemon, no Node yet)"
H="$(new_home dry no-node)"
out="$(in_home "$H" install --dry-run --sg-backend https://sg.example)"; rc=$?
check "exits 0" test "$rc" -eq 0
if [ -z "$SYS_NPX" ]; then
  check "a missing npx reaches ensure_node: previews the userspace Node download" \
    has "dep 'npx' missing; would download the official Node.js LTS build into ~/.local (userspace, no sudo)" "$out"
fi
check "previews the device login for the backend's profile" \
  has 'would run: sealgate-stdiod --profile release login --backend https://sg.example' "$out"
check "supervises the daemon under this script's own install record" \
  has 'would run: sealgate-stdiod --profile release install --installer messages-release' "$out"
check "submits the launcher, exactly, so it can be auto-approved" \
  grep -qxF "   would run: sealgate-stdiod $(add_line messages stable)" <<<"$out"
check "no message-mcp download or link" \
  bash -c '! grep -qE "would download the .* release binary|ln -sfn|downloading message-mcp" <<<"$1"' _ "$out"
check "previews the agent skill" has 'would run: sealgate-stdiod setup install-skills' "$out"
check "the closing step names linking an account" has "link my WhatsApp" "$out"
check "nothing was written" bash -c '[ ! -e "$1/.local/share" ] && [ ! -e "$1/.local/lib" ] && [ ! -e "$1/.local/bin/npx" ]' _ "$H"
out2="$(in_home "$H" install --dry-run --demo --server-name msgs)"
check "a demo backend submits the demo launcher" \
  grep -qxF "   would run: sealgate-stdiod $(add_line msgs demo)" <<<"$out2"
out3="$(SERVER_NAME=msgs2 MESSAGE_MCP_CHANNEL=demo in_home "$H" install --dry-run --sg-backend https://sg.example)"
check "SERVER_NAME and MESSAGE_MCP_CHANNEL reach the plan" \
  grep -qxF "   would run: sealgate-stdiod $(add_line msgs2 demo)" <<<"$out3"
out4="$(MESSAGE_MCP_CHANNEL=nightly in_home "$H" install --dry-run --sg-backend https://sg.example)"; rc=$?
check "an invalid MESSAGE_MCP_CHANNEL stops install before anything runs" \
  bash -c '[ "$1" -ne 0 ] && grep -q "MESSAGE_MCP_CHANNEL must be" <<<"$2" && ! grep -q "would run" <<<"$2"' _ "$rc" "$out4"
out5="$(MESSAGE_MCP_TAG=v0.3.0 in_home "$H" install --dry-run --sg-backend https://sg.example)"; rc=$?
check "MESSAGE_MCP_TAG is ignored with a note" \
  bash -c '[ "$1" -eq 0 ] && grep -q "MESSAGE_MCP_TAG is ignored" <<<"$2"' _ "$rc" "$out5"
check "no Beeper wording in help or the install plan" \
  bash -c '! grep -qi beeper <<<"$1$2$3"' _ "$help_unfilled" "$out" "$out2"
if [ -z "$SYS_NPX" ]; then
  out="$(in_home "$H" install --no-install-deps --sg-backend https://sg.example)"; rc=$?
  check "--no-install-deps stops at a missing npx with the fix" \
    bash -c '[ "$1" -ne 0 ] && grep -q "npx. is not installed" <<<"$2" && grep -q "re-run with --install-deps" <<<"$2"' _ "$rc" "$out"
  check "and downloads nothing" test ! -e "$H/.local/lib"
fi
H="$(new_home dry-node)"
out="$(in_home "$H" install --dry-run --sg-backend https://sg.example)"
check "with npx present, no Node install is offered" lacks 'Node.js' "$out"
if [ -z "$SYS_NPX" ]; then
  # npx this shell finds (nvm, volta...) but the daemon's PATH does not.
  H="$(new_home shell-npx no-node)"
  mkdir -p "$H/nvm/bin"; cp "$STUB_NPX" "$H/nvm/bin/npx"
  out="$(HOME="$H" XDG_CONFIG_HOME="$H/.config" XDG_DATA_HOME="$H/.local/share" PATH="$H/nvm/bin:$BASE_PATH" \
    MESSAGE_MCP_DAEMON_PATH="$H/.local/bin:/usr/bin:/bin" NO_COLOR=1 \
    bash "$SCRIPT" install --dry-run --sg-backend https://sg.example </dev/null 2>&1)"
  check "an npx the daemon cannot see does not count: Node is installed where it can" \
    bash -c 'grep -q "npx at $2/nvm/bin/npx is not on the daemon.s PATH" <<<"$1" && grep -q "would download the official Node.js LTS build" <<<"$1"' _ "$out" "$H"
fi

order_ok() {
  awk '/would run: sealgate-stdiod setup install-skills --skip/ { skip = NR }
       /would run: sealgate-stdiod (--profile [a-z-]+ )?(login|install)( |$)/ { if (!first) first = NR }
       END { exit !(skip && first && skip < first) }' <<<"$1"
}
out="$(in_home "$H" install --dry-run --sg-backend https://sg.example --no-skills)"
check "--no-skills is recorded before the daemon is logged in or started" order_ok "$out"
check "and the closing step does not install the skill" has 'skipped (--no-skills)' "$out"

echo "== update: the daemon only; message-mcp updates itself"
upd() { local h="$1"; shift; in_home "$h" update --stdiod-tag v0.6.23 "$@"; }
H="$(new_home upd)"
out="$(upd "$H" --check --json)"; rc=$?
check "--check exits 0 when the daemon is current" test "$rc" -eq 0
check "--check --json: the daemon, and message-mcp as self-updating on its channel" \
  has '^{"stdiod":{"installed":"0.6.23","latest":"0.6.23","channel":"stable","owner":"oneliner","update_available":false},"message_mcp":{"self_updating":true,"channel":"stable"},"update_available":false}$' "$out"
check "says message-mcp updates itself" has 'message-mcp updates itself' "$out"
out="$(upd "$H" --check --json --demo)"
check "the message-mcp channel follows a demo backend" has '"message_mcp":{"self_updating":true,"channel":"demo"}' "$out"
out="$(STUB_VERSION=0.6.20 upd "$H" --check --json)"; rc=$?
check "--check exits 10 when the daemon is outdated" \
  bash -c '[ "$1" -eq 10 ] && grep -q "\"update_available\":true}$" <<<"$2"' _ "$rc" "$out"
out="$(STUB_VERSION=0.6.20 upd "$H" --dry-run)"; rc=$?
check "--dry-run previews only the daemon download" \
  bash -c '[ "$1" -eq 0 ] && grep -q "would download v0.6.23" <<<"$2" && ! grep -q "download message-mcp" <<<"$2"' _ "$rc" "$out"
out="$(upd "$H")"; rc=$?
check "a current daemon: update exits 0 and downloads nothing" \
  bash -c '[ "$1" -eq 0 ] && grep -q "sealgate-stdiod 0.6.23 is current" <<<"$2" && ! grep -q downloading <<<"$2"' _ "$rc" "$out"

echo "== install with stubs: supervise, submit (409 -> suffixed name)"
H="$(new_home inst)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\nauthenticated_user_id = "abc123"\n' \
  >"$H/.config/sealgate-stdiod/profiles/release/config.toml"
LOG="$TMP/inst.log"; : >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_TAKEN=messages \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "install exits 0" test "$rc" -eq 0
check "it downloaded and linked no message-mcp" \
  bash -c '[ ! -e "$1" ] && [ ! -e "$2" ] && [ ! -L "$2" ]' _ "$(mcp_bin_of "$H")" "$H/.local/bin/message-mcp"
check "it reports where the daemon finds npx" has "npx: the daemon runs $H/.local/bin/npx" "$out"
check "a new install gets no old-launch note" lacks 'old launch' "$out"
check "the signed-in device is not logged in again" bash -c '! grep -q " login" "$1"' _ "$LOG"
check "the daemon is supervised under messages-release" grep -qx -- '--profile release install --installer messages-release' "$LOG"
check "a taken name is retried with the user suffix" has "retrying as 'messages-abc'" "$out"
check "the server is the stable launcher, exactly" grep -qxF -- "$(add_line messages-abc stable)" "$LOG"
check "the agent skill is installed through npx" grep -qx 'setup install-skills' "$LOG"
check "another device's name is not withdrawn: remove found no request of ours" \
  bash -c 'grep -qx -- "--profile release server remove messages" "$1" && ! grep -q "withdrew this device" <<<"$2"' _ "$LOG" "$out"
check "a queued request asks for dashboard approval" has "action: approve 'messages-abc' as an admin" "$out"
check "the 409s it handled are not shown raw" lacks "HTTP 409" "$out"
check "a queued request links an account once approved" has "action: once 'messages-abc' is approved, ask your agent" "$out"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_ADD_OUT='Registered messages (auto-approved)' \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "an auto-approved server needs no dashboard step" \
  bash -c '[ "$1" -eq 0 ] && grep -q "no dashboard approval needed" <<<"$2" && ! grep -q "action: approve" <<<"$2"' _ "$rc" "$out"
check "and says what it registered, briefly" has "'messages' (npx ... --channel stable) is registered" "$out"
check "an auto-approved server is linked now, not 'once approved'" \
  bash -c 'grep -q "action: ask your agent to link an account" <<<"$1" && ! grep -q "is approved, ask your agent" <<<"$1"' _ "$out"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_SERVERS='[{"name":"messages"}]' \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "a re-run over an approved server submits nothing" \
  bash -c '[ "$1" -eq 0 ] && grep -q "already approved and bound to this device" <<<"$2" && ! grep -q "server add" "$3"' _ "$rc" "$out" "$LOG"
check "and goes straight to linking an account" has "action: ask your agent to link an account" "$out"
check "and does not claim the launch it would submit is the one that runs" \
  has "a server approved earlier keeps the launch it was approved with" "$out"
out="$(STUB_CONNECT=1 STUB_SERVERS='[{"name":"messages"}]' MESSAGE_MCP_CHANNEL=demo \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --json)"
check "a channel override says it does not change an approved server" \
  has "MESSAGE_MCP_CHANNEL does not change an approved server" "$out"
check "and the JSON says nothing was submitted" has '"channel":"demo","submitted":false}' "$out"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_ADD_OUT='Registered messages (auto-approved)' \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --json)"
check "a launch this run submitted is reported as submitted" has '"submitted":true}' "$out"
out="$(STUB_CONNECT= \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "no server is submitted before the daemon connects" \
  bash -c '[ "$1" -eq 0 ] && grep -q "$2" <<<"$3"' _ "$rc" "not registering the 'messages' server: the daemon has not registered its device yet" "$out"
echo "== a daemon outside PATH (the desktop app's, a supervisor unit's, an install record's)"
# Puts the stub daemon at $2 (outside PATH) behind a wrapper that logs which
# copy ran, signed in the way the desktop app signs in (an API key).
put_daemon_at() {
  local h="$1" bin="$2"
  rm -f "$h/.local/bin/sealgate-stdiod"
  mkdir -p "$(dirname "$bin")"
  printf '#!/bin/sh\n[ -z "${STUB_LOG:-}" ] || echo "bin=$0" >>"$STUB_LOG"\nexec "%s" "$@"\n' "$STUB_SRC" >"$bin"
  chmod +x "$bin"
  printf 'backend_url = "https://sg.example"\napi_key = "x"\n' >"$h/.config/sealgate-stdiod/profiles/release/config.toml"
}
# install as the app's user runs it; $1 = HOME, the rest go to the script.
install_over() {
  local h="$1"; shift
  : >"$LOG"
  STUB_LOG="$LOG" STUB_CONNECT=1 STUB_ADD_OUT='Registered messages (auto-approved)' \
    in_home "$h" install --sg-backend https://sg.example --stdiod-tag v0.6.23 "$@"
}
LOG="$TMP/app.log"
H="$(new_home app)"
if [ "$(uname -s)" = Darwin ]; then
  APP_BIN="$H/Apps/SealGate.app/Contents/Resources/bin/sealgate-stdiod"
else
  APP_BIN="$H/.local/share/sealgate/bin/sealgate-stdiod"
fi
put_daemon_at "$H" "$APP_BIN"
out="$(SEALGATE_APP_PATHS="$H/Apps/SealGate.app" install_over "$H")"; rc=$?
check "the desktop app's daemon is found: install exits 0" test "$rc" -eq 0
check "no second daemon is downloaded" \
  bash -c '[ ! -e "$1/.local/bin/sealgate-stdiod" ] && ! grep -q "downloading prebuilt" <<<"$2"' _ "$H" "$out"
check "every daemon command runs the app's copy" \
  bash -c 'grep "^bin=" "$1" | sort -u | grep -qx "bin=$2" && [ "$(grep -c "^bin=" "$1")" -gt 1 ]' _ "$LOG" "$APP_BIN"
check "the server is submitted through it" grep -qxF -- "$(add_line messages stable)" "$LOG"

H="$(new_home receipt)"
REC_BIN="$H/opt/sealgate/sealgate-stdiod"
put_daemon_at "$H" "$REC_BIN"
mkdir -p "$H/.config/sealgate-stdiod/installs"
printf '{\n  "id": "desktop",\n  "profile": "release",\n  "bin": "%s"\n}' "$REC_BIN" >"$H/.config/sealgate-stdiod/installs/desktop.json"
out="$(SEALGATE_APP_PATHS= install_over "$H")"; rc=$?
check "a daemon named only by an install record is used" \
  bash -c '[ "$1" -eq 0 ] && grep -qx "bin=$2" "$3" && [ ! -e "$4/.local/bin/sealgate-stdiod" ]' _ "$rc" "$REC_BIN" "$LOG" "$H"

H="$(new_home unit)"
# A path the unit has to quote (systemd) or escape (plist): a space and an &.
SUP_BIN="$H/super vised & co/sealgate-stdiod"
put_daemon_at "$H" "$SUP_BIN"
# Another copy, on PATH, which says so if it runs.
printf '#!/bin/sh\n[ -z "${STUB_LOG:-}" ] || echo "bin=$0" >>"$STUB_LOG"\nexec "%s" "$@"\n' "$STUB_SRC" >"$H/.local/bin/sealgate-stdiod"
chmod +x "$H/.local/bin/sealgate-stdiod"
if [ "$(uname -s)" = Darwin ]; then
  mkdir -p "$H/Library/LaunchAgents"
  printf '<plist><dict><key>ProgramArguments</key><array>\n<string>%s</string>\n<string>run</string>\n</array></dict></plist>\n' \
    "$(printf '%s' "$SUP_BIN" | sed 's/&/\&#38;/g')" >"$H/Library/LaunchAgents/com.sealgate.stdiod.plist"
else
  mkdir -p "$H/.config/systemd/user"
  printf '[Service]\nExecStart="%s" run\n' "$SUP_BIN" >"$H/.config/systemd/user/sealgate-stdiod.service"
fi
out="$(SEALGATE_APP_PATHS= install_over "$H" --dry-run)"; rc=$?
check "the supervisor unit's daemon wins over another copy on PATH (its path quoted or escaped)" \
  bash -c '[ "$1" -eq 0 ] && grep -q "^bin=$2" "$3" && ! grep -q "^bin=$4" "$3"' _ "$rc" "$SUP_BIN" "$LOG" "$H/.local/bin/sealgate-stdiod"

H="$(new_home apikey)"
printf "backend_url = \"https://sg.example\"\napi_key = 'x'\n" >"$H/.config/sealgate-stdiod/profiles/release/config.toml"
out="$(SEALGATE_APP_PATHS= install_over "$H")"; rc=$?
check "a device the app signed in with an API key (a 'literal' TOML string) is not signed in again" \
  bash -c '[ "$1" -eq 0 ] && ! grep -q " login" "$2" && grep -qxF -- "$3" "$2"' _ "$rc" "$LOG" "$(add_line messages stable)"
printf 'backend_url = "https://sg.example"\napi_key = ""\nclient_access_token = ""\n' >"$H/.config/sealgate-stdiod/profiles/release/config.toml"
out="$(SEALGATE_APP_PATHS= install_over "$H")"
check "an empty api_key or token is no sign-in: the device is signed in" grep -q " login" "$LOG"

H="$(new_home none no-node)"
rm -f "$H/.local/bin/sealgate-stdiod"
out="$(SEALGATE_APP_PATHS= in_home "$H" install --dry-run --sg-backend https://sg.example)"
check "with no daemon anywhere, install still offers the download" \
  has "dep 'sealgate-stdiod' missing; would download the prebuilt release binary" "$out"

echo "== re-run over an earlier pending request (the 409 is this device's own)"
H5="$(new_home pending)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\nauthenticated_user_id = "abc123"\n' \
  >"$H5/.config/sealgate-stdiod/profiles/release/config.toml"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_TAKEN=messages STUB_PENDING=1 \
  in_home "$H5" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "exits 0" test "$rc" -eq 0
check "says it withdrew its own pending request and resubmits" \
  has "withdrew this device's pending request for 'messages' (it may carry an older command); submitting it again with 'npx ... --channel stable'" "$out"
check "the name stays 'messages' (no suffix), the launch unchanged" \
  bash -c '[ "$(grep -cxF -- "$2" "$1")" -eq 2 ] && ! grep -q "messages-abc" "$1"' _ "$LOG" "$(add_line messages stable)"
check "and the resubmitted request is reported" has "submitted 'messages' (npx ... --channel stable) for approval" "$out"
check "the raw 409 before the withdrawal is not shown" lacks "HTTP 409" "$out"

echo "== a 409 while the backend is still registering the device"
H7="$(new_home settle)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\nauthenticated_user_id = "abc123"\n' \
  >"$H7/.config/sealgate-stdiod/profiles/release/config.toml"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_UNREGISTERED=2 SETTLE_WAIT=0 STUB_ADD_OUT='Registered messages (auto-approved)' \
  in_home "$H7" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "exits 0" test "$rc" -eq 0
check "the same name is retried, not renamed" \
  bash -c '[ "$(grep -c -- "server add messages --display-name" "$1")" -eq 3 ] && ! grep -q "messages-abc" "$1"' _ "$LOG"
check "and lands auto-approved" has "'messages' (npx ... --channel stable) is registered; no dashboard approval needed" "$out"
check "nothing about another device holding it" lacks "held by another device" "$out"
: >"$LOG"; rm -f "$H7/.stub-adds"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_TAKEN=messages SETTLE_WAIT=0 \
  in_home "$H7" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "a name really held elsewhere: three tries, then the suffixed name" \
  bash -c '[ "$(grep -c -- "server add messages --display-name" "$1")" -eq 3 ] && grep -q "server add messages-abc" "$1"' _ "$LOG"

echo "== state left by a daemon that has since stopped"
H8="$(new_home stale)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\n' >"$H8/.config/sealgate-stdiod/profiles/release/config.toml"
sh -c 'exit 0' & dead=$!; wait "$dead"
# A stand-in daemon: a running process whose name is sealgate-stdiod. A link to
# bash, not a copy (macOS kills a copied system binary on launch) and not to
# sleep (uutils' multicall sleep refuses to run under another name). It waits
# in the read builtin on a FIFO, so no child outlives the kill below.
mkdir -p "$TMP/fakedaemon" && ln -sf "$(command -v bash)" "$TMP/fakedaemon/sealgate-stdiod"
mkfifo "$TMP/fakedaemon/hold"
"$TMP/fakedaemon/sealgate-stdiod" -c 'read -r -t 120 _ <>"$0"' "$TMP/fakedaemon/hold" & live=$!
try_state() {
  : >"$LOG"
  out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_PID="$1" STUB_CHILD_PID="$2" \
    in_home "$H8" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
}
believed() { [ "$rc" -eq 0 ] && grep -q "daemon connected" <<<"$out" && grep -q "server add messages" "$LOG"; }
refused() { [ "$rc" -eq 0 ] && grep -q "not registering the 'messages' server" <<<"$out" && ! grep -q "server add" "$LOG"; }
try_state "$dead" "$live"
check "a 'connected' from a stopped daemon is not believed, even with a live server pid listed first" refused
try_state "$$" 1
check "nor one whose pid now belongs to another program" refused
try_state "$live" "$dead"
check "one from a running sealgate-stdiod is" believed
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null


echo "== an install from the old script (binary + ~/.local/bin link)"
H6="$(new_home legacy)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\n' >"$H6/.config/sealgate-stdiod/profiles/release/config.toml"
put_old_mcp "$H6" 0.3.0
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_SERVERS='[{"name":"messages"}]' in_home "$H6" install --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "an approved server is left alone" \
  bash -c '[ "$1" -eq 0 ] && grep -q "already approved and bound to this device" <<<"$2" && ! grep -q "server add" "$3"' _ "$rc" "$out" "$LOG"
check "the old binary and link stay: the approved server may still launch them" \
  bash -c '[ -x "$1" ] && [ "$(readlink "$2")" = "$1" ]' _ "$(mcp_bin_of "$H6")" "$H6/.local/bin/message-mcp"
check "one line says it has the old launch and how to move" \
  bash -c '[ "$(grep -c "approved with the old launch" <<<"$1")" -eq 1 ] && grep -q "remove .messages. in the dashboard (https://sg.example, Servers page), then re-run: .* install" <<<"$1"' _ "$out"
out="$(STUB_SERVERS='[{"name":"messages"}]' in_home "$H6" status)"
check "status reports Node, npx and the legacy binary" \
  bash -c 'grep -q "Node v24.20.0: $2/.local/bin/node" <<<"$1" && grep -q "npx: the daemon runs" <<<"$1" && grep -q "an older install left message-mcp 0.3.0 at $3" <<<"$1"' \
  _ "$out" "$H6" "$(mcp_bin_of "$H6")"
H7="$(new_home foreign)"
printf '#!/bin/sh\necho "message-mcp 9.9.9"\n' >"$H7/.local/bin/message-mcp"; chmod +x "$H7/.local/bin/message-mcp"
out="$(in_home "$H7" uninstall --yes --sg-backend https://sg.example)"
check "uninstall keeps a ~/.local/bin/message-mcp it does not own" test -e "$H7/.local/bin/message-mcp"

echo "== doctor and status"
H="$(new_home doc)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\n' >"$H/.config/sealgate-stdiod/profiles/release/config.toml"
out="$(STUB_STATUS=0 STUB_SERVERS='[{"name":"messages"}]' in_home "$H" doctor --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
check "doctor passes with npx on the daemon's PATH" \
  bash -c '[ "$1" -eq 0 ] && grep -q "npx: the daemon runs $2/.local/bin/npx" <<<"$3"' _ "$rc" "$H" "$out"
check "doctor says the launcher keeps message-mcp current" has 'the launcher downloads, verifies and updates it on every start' "$out"
check "doctor has no binary version check" lacks 'message-mcp 0\.' "$out"
check "doctor has no Beeper probe" bash -c '! grep -qi beeper <<<"$1"' _ "$out"
if [ -z "$SYS_NPX" ]; then
  out="$(DAEMON_PATH=/usr/bin:/bin STUB_STATUS=0 STUB_SERVERS='[{"name":"messages"}]' in_home "$H" doctor --sg-backend https://sg.example --stdiod-tag v0.6.23)"; rc=$?
  check "doctor fails when the daemon's PATH has no npx" \
    bash -c '[ "$1" -ne 0 ] && grep -q "not on the daemon.s PATH" <<<"$2"' _ "$rc" "$out"
fi
if [ -z "$SYS_NPX" ]; then
  H="$(new_home doc-nonode no-node)"
  out="$(STUB_STATUS=0 in_home "$H" status)"
  check "status without Node says so" \
    bash -c 'grep -q "Node is not installed" <<<"$1" && grep -q "npx is not installed" <<<"$1"' _ "$out"
fi

echo "== uninstall: a daemon shared with other servers"
data_dir() { case "$(uname -s)" in Darwin) printf '%s/Library/Application Support/message-mcp' "$1";; *) printf '%s/.config/message-mcp' "$1";; esac; }
u_home() {   # a HOME an older version of this script put message-mcp in, and some data
  local h; h="$(new_home "$1")"
  printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\nauthenticated_user_id = "abc123"\n' \
    >"$h/.config/sealgate-stdiod/profiles/release/config.toml"
  put_old_mcp "$h" 0.3.0
  mkdir -p "$(data_dir "$h")"; : >"$(data_dir "$h")/accounts.db"
  printf '%s' "$h"
}
H="$(u_home un-shared)"; : >"$LOG"
out="$(STUB_LOG="$LOG" STUB_SERVERS='[{"name":"beeper"},{"name":"messages"}]' in_home "$H" uninstall --yes --sg-backend https://sg.example)"; rc=$?
check "exits 0" test "$rc" -eq 0
check "withdraws only its own server" bash -c 'grep -qx -- "--profile release server remove messages" "$1" && ! grep -q "remove beeper" "$1"' _ "$LOG"
check "keeps the daemon while another server uses it" \
  bash -c '! grep -q "uninstall" "$1" && grep -q "kept the stdiod daemon: this device still has other servers: beeper" <<<"$2"' _ "$LOG" "$out"
check "does not remove the agent skill then" bash -c '! grep -q remove-skills "$1"' _ "$LOG"
check "removes the binary an older version of this script installed" test ! -e "$H/.local/share/sealgate/message-mcp"
check "and its ~/.local/bin link" bash -c '[ ! -L "$1" ]' _ "$H/.local/bin/message-mcp"
check "keeps message-mcp's data without --purge" test -e "$(data_dir "$H")/accounts.db"

H="$(u_home un-record)"; : >"$LOG"
mkdir -p "$H/.config/sealgate-stdiod/installs"
printf '{"id":"oneliner-release","profile":"release","bin":"%s"}\n' "$H/.local/bin/sealgate-stdiod" \
  >"$H/.config/sealgate-stdiod/installs/oneliner-release.json"
out="$(STUB_LOG="$LOG" STUB_STATUS=0 STUB_SERVERS='[{"name":"beeper"}]' in_home "$H" uninstall --yes --sg-backend https://sg.example)"
check "with another install record for the profile, stdiod's own uninstall decides" \
  grep -qx -- '--profile release uninstall --installer messages-release' "$LOG"
check "and the skill stays while the service runs" bash -c '! grep -q remove-skills "$1"' _ "$LOG"

H="$(u_home un-alone)"; : >"$LOG"
out="$(STUB_LOG="$LOG" in_home "$H" uninstall --yes --sg-backend https://sg.example)"
check "alone on the device: the daemon is uninstalled for this install" \
  grep -qx -- '--profile release uninstall --installer messages-release' "$LOG"
check "then the agent skill is removed (service gone)" grep -qx 'setup remove-skills' "$LOG"
check "uninstall output has no Beeper wording" bash -c '! grep -qi beeper <<<"$1"' _ "$out"

H="$(u_home un-fail)"
out="$(STUB_FAIL=1 in_home "$H" uninstall --yes --sg-backend https://sg.example)"; rc=$?
check "a failed daemon uninstall fails the script" \
  bash -c '[ "$1" -ne 0 ] && grep -q "uninstall failed" <<<"$2"' _ "$rc" "$out"

echo "== uninstall: confirmation and --purge"
H="$(u_home un-purge)"
out="$(in_home "$H" uninstall --sg-backend https://sg.example)"; rc=$?
check "uninstall refuses without --yes non-interactively" \
  bash -c '[ "$1" -ne 0 ] && [ -e "$2" ] && grep -q "pass --yes" <<<"$3"' _ "$rc" "$(mcp_bin_of "$H")" "$out"
out="$(in_home "$H" uninstall --purge --sg-backend https://sg.example)"; rc=$?
check "--purge refuses without --yes and deletes nothing" \
  bash -c '[ "$1" -ne 0 ] && [ -e "$2" ]' _ "$rc" "$(data_dir "$H")/accounts.db"
out="$(in_home "$H" uninstall --purge --yes --dry-run --sg-backend https://sg.example)"; rc=$?
check "--purge --dry-run previews the data deletion and keeps it" \
  bash -c '[ "$1" -eq 0 ] && grep -q "would run: rm -rf $3" <<<"$2" && [ -e "$3/accounts.db" ]' _ "$rc" "$out" "$(data_dir "$H")"
out="$(in_home "$H" uninstall --purge --yes --sg-backend https://sg.example)"; rc=$?
check "--purge --yes deletes message-mcp's data" \
  bash -c '[ "$1" -eq 0 ] && [ ! -e "$2" ]' _ "$rc" "$(data_dir "$H")"

if ! command -v sealgate-stdiod >/dev/null 2>&1; then
  out="$(HOME="$TMP/empty-home" PATH="$BASE_PATH" NO_COLOR=1 bash "$SCRIPT" uninstall --yes </dev/null 2>&1)"
  check "uninstall without sealgate-stdiod says what it skipped" \
    has 'not on PATH, so no server was withdrawn' "$out"
fi

echo
if [ "$FAILURES" -gt 0 ]; then echo "$FAILURES check(s) failed"; exit 1; fi
echo "all checks passed"
