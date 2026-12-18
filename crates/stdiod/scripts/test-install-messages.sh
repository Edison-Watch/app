#!/usr/bin/env bash
#
# CI checks for install-messages.sh. Nothing here installs anything outside a
# throwaway HOME: sealgate-stdiod is a stub that only logs its arguments, the
# message-mcp "release" is a tar.gz built here and served from a file:// URL
# or a loopback HTTP server, and PATH is cut down so no real daemon, Node or
# jq on this machine takes part.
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
for f in --oauth-wait --beeper-wait --no-preauth --node-version; do
  out="$(piped "$SCRIPT" install "$f" 5)"; rc=$?
  check "Beeper-only flag $f is rejected" bash -c '[ "$1" -ne 0 ] && grep -q "unknown flag: $2" <<<"$3"' _ "$rc" "$f" "$out"
done
check "help documents --mcp-tag and MESSAGE_MCP_TAG" has '--mcp-tag TAG .*MESSAGE_MCP_TAG' "$help_unfilled"
out="$(piped "$SCRIPT" install --mcp-tag)"; rc=$?
check "--mcp-tag needs a value" bash -c '[ "$1" -ne 0 ] && grep -q "flag .--mcp-tag. needs a value" <<<"$2"' _ "$rc" "$out"
out="$(piped "$SCRIPT" install --mcp-tag --dry-run)"; rc=$?
check "--mcp-tag does not swallow the next flag" bash -c '[ "$1" -ne 0 ] && grep -q "needs a value" <<<"$2"' _ "$rc" "$out"
out="$(piped "$SCRIPT" install --purge --dry-run)"; rc=$?
check "--purge only goes with uninstall" bash -c '[ "$1" -ne 0 ] && grep -q "only goes with .uninstall." <<<"$2"' _ "$rc" "$out"
out="$(piped "$SCRIPT" install stray)"; rc=$?
check "a stray argument is rejected" bash -c '[ "$1" -ne 0 ] && grep -q "unexpected argument: stray" <<<"$2"' _ "$rc" "$out"

echo "== stable path of the message-mcp binary"
check "default: ~/.local/share/sealgate/message-mcp/message-mcp" \
  test "$(piped "$SCRIPT" mcp-url --json | json_field message_mcp)" = "$TMP/empty/.local/share/sealgate/message-mcp/message-mcp"
check "XDG_DATA_HOME moves it" \
  test "$(XDG_DATA_HOME="$TMP/xdg" piped "$SCRIPT" mcp-url --json | json_field message_mcp)" = "$TMP/xdg/sealgate/message-mcp/message-mcp"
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
new_home() {
  local h="$TMP/home-$1"
  rm -rf "$h"; mkdir -p "$h/.local/bin" "$h/.config/sealgate-stdiod/profiles/release"
  cp "$STUB_SRC" "$h/.local/bin/sealgate-stdiod"
  printf '%s' "$h"
}
# Run the script in HOME $1 with the remaining arguments; no stdin.
in_home() {
  local h="$1"; shift
  HOME="$h" XDG_CONFIG_HOME="$h/.config" XDG_DATA_HOME="$h/.local/share" PATH="$BASE_PATH" \
    MESSAGE_MCP_DAEMON_PATH="$h/brew/bin:$h/.local/bin:/usr/bin:/bin" \
    NO_COLOR=1 CONNECT_WAIT=4 SETTLE_WAIT="${SETTLE_WAIT:-0}" bash "$SCRIPT" "$@" </dev/null 2>&1
}
mcp_bin_of() { printf '%s/.local/share/sealgate/message-mcp/message-mcp' "$1"; }

echo "== install --dry-run (stub daemon, no message-mcp yet)"
H="$(new_home dry)"
out="$(in_home "$H" install --dry-run --sg-backend https://sg.example)"; rc=$?
check "exits 0" test "$rc" -eq 0
check "previews the message-mcp download to the stable path" \
  has "dep 'message-mcp' missing; would download the newest release binary to $(mcp_bin_of "$H")" "$out"
check "previews the device login for the backend's profile" \
  has 'would run: sealgate-stdiod --profile release login --backend https://sg.example' "$out"
check "supervises the daemon under this script's own install record" \
  has 'would run: sealgate-stdiod --profile release install --installer messages-release' "$out"
check "submits the bare command 'message-mcp', no args, so it can be auto-approved" \
  grep -qx "   would run: sealgate-stdiod --profile release server add messages --display-name Messages --command message-mcp" <<<"$out"
check "previews the ~/.local/bin link to the stable binary" \
  grep -qx "   would run: ln -sfn $(mcp_bin_of "$H") $H/.local/bin/message-mcp" <<<"$out"
check "no Node install is offered" lacks 'Node.js' "$out"
check "without npx the agent skill is skipped with the later command" \
  has 'once it is, run: sealgate-stdiod setup install-skills' "$out"
check "the closing step names linking an account" has "link my WhatsApp" "$out"
check "nothing was written" test ! -e "$H/.local/share/sealgate"
out2="$(in_home "$H" install --dry-run --sg-backend https://sg.example --server-name msgs --mcp-tag v0.3.0)"
check "--server-name and --mcp-tag reach the plan" \
  bash -c 'grep -q "server add msgs --display-name Messages" <<<"$1" && grep -q "would download the v0.3.0 release binary" <<<"$1"' _ "$out2"
out3="$(SERVER_NAME=msgs2 MESSAGE_MCP_TAG=v0.2.9 in_home "$H" install --dry-run --sg-backend https://sg.example)"
check "SERVER_NAME and MESSAGE_MCP_TAG do the same" \
  bash -c 'grep -q "server add msgs2 " <<<"$1" && grep -q "would download the v0.2.9 release binary" <<<"$1"' _ "$out3"
check "no Beeper wording in help or the install plan" \
  bash -c '! grep -qi beeper <<<"$1$2$3"' _ "$help_unfilled" "$out" "$out2"

order_ok() {
  awk '/would run: sealgate-stdiod setup install-skills --skip/ { skip = NR }
       /would run: sealgate-stdiod (--profile [a-z-]+ )?(login|install)( |$)/ { if (!first) first = NR }
       END { exit !(skip && first && skip < first) }' <<<"$1"
}
out="$(in_home "$H" install --dry-run --sg-backend https://sg.example --no-skills)"
check "--no-skills is recorded before the daemon is logged in or started" order_ok "$out"
check "and the closing step does not install the skill" has 'skipped (--no-skills)' "$out"

# The fake message-mcp release: <root>/<tag>/{asset, checksums.txt}.
case "$(uname -s)" in Darwin) os=darwin;; *) os=linux;; esac
case "$(uname -m)" in arm64|aarch64) arch=arm64;; *) arch=amd64;; esac
ASSET="message-mcp-$os-$arch.tar.gz"
REL="$TMP/release"
sha() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'; else sha256sum "$1" | awk '{print $1}'; fi; }
make_release() {   # tag, version the binary reports
  local d="$REL/$1" stage="$TMP/stage-$1"
  mkdir -p "$d" "$stage"
  printf '#!/bin/sh\n[ "$1" = --version ] && echo "message-mcp %s"\nexit 0\n' "$2" >"$stage/message-mcp"
  chmod +x "$stage/message-mcp"
  printf 'license\n' >"$stage/LICENSE"
  tar -C "$stage" -czf "$d/$ASSET" .
  printf '%s  %s\n' "$(sha "$d/$ASSET")" "$ASSET" >"$d/checksums.txt"
  printf '%s  %s\n' "0000000000000000000000000000000000000000000000000000000000000000" "message-mcp-windows-amd64.zip" >>"$d/checksums.txt"
}
make_release v0.3.0 0.3.0
make_release v0.3.1 0.3.1
# v0.3.1's checksum no longer matches its archive.
printf '%s  %s\n' "$(printf '%064d' 0)" "$ASSET" >"$REL/v0.3.1/checksums.txt"
make_release v0.3.2 0.3.2
# v0.3.2's checksums do not list this platform at all.
printf '%s  %s\n' "$(printf '%064d' 1)" "message-mcp-windows-amd64.zip" >"$REL/v0.3.2/checksums.txt"
BASE_URL="file://$REL"

# An older message-mcp already in place, as a previous install left it.
put_old_mcp() {
  local b; b="$(mcp_bin_of "$1")"
  mkdir -p "$(dirname "$b")"
  printf '#!/bin/sh\n[ "$1" = --version ] && echo "message-mcp %s"\nexit 0\n' "$2" >"$b"
  chmod +x "$b"; printf 'v%s\n' "$2" >"$(dirname "$b")/VERSION"
  ln -sfn "$b" "$1/.local/bin/message-mcp"
}
upd() {
  local h="$1"; shift
  MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" in_home "$h" update --stdiod-tag v0.6.23 "$@"
}

echo "== update: message-mcp from a local fake release (file://)"
H="$(new_home upd)"
put_old_mcp "$H" 0.2.0
out="$(upd "$H" --mcp-tag v0.3.0 --check --json)"; rc=$?
check "--check exits 10 when message-mcp is outdated" test "$rc" -eq 10
check "--check --json reports both" \
  has '"stdiod":{"installed":"0.6.23","latest":"0.6.23","channel":"stable","owner":"oneliner","update_available":false},"message_mcp":{"installed":"0.2.0","latest":"0.3.0"' "$out"
check "and that an update is available" has '"update_available":true}$' "$out"
out="$(upd "$H" --mcp-tag v0.3.0 --dry-run)"; rc=$?
check "--dry-run previews and leaves the binary alone" \
  bash -c 'grep -q "would download message-mcp v0.3.0" <<<"$1" && [ "$("$2" --version)" = "message-mcp 0.2.0" ]' _ "$out" "$(mcp_bin_of "$H")"
out="$(upd "$H" --mcp-tag v0.3.0)"; rc=$?
check "update exits 0" test "$rc" -eq 0
check "it installed the verified release at the stable path" \
  test "$("$(mcp_bin_of "$H")" --version)" = "message-mcp 0.3.0"
check "and says it was verified" has 'installed message-mcp v0.3.0 -> .* (sha256 verified)' "$out"
check "the VERSION receipt records the tag" test "$(cat "$H/.local/share/sealgate/message-mcp/VERSION")" = "v0.3.0"
check "no staging file is left behind" \
  bash -c '[ -z "$(ls -A "$1" | grep "^\.message-mcp\.new")" ]' _ "$H/.local/share/sealgate/message-mcp"
check "the daemon restart is attempted (no unit in this HOME)" has 'no supervisor unit yet' "$out"
out="$(upd "$H" --mcp-tag v0.3.0 --check)"; rc=$?
check "now current: --check exits 0" test "$rc" -eq 0
out="$(upd "$H" --mcp-tag 0.3.0 --check --json)"; rc=$?
check "a bare version is taken as its tag" bash -c '[ "$1" -eq 0 ] && grep -q "\"latest\":\"0.3.0\"" <<<"$2"' _ "$rc" "$out"

echo "== update: checksum refusals"
out="$(upd "$H" --mcp-tag v0.3.1)"; rc=$?
check "a checksum mismatch fails the update" test "$rc" -ne 0
check "and names the mismatch" has 'checksum mismatch for '"$ASSET"' from message-mcp v0.3.1' "$out"
check "the installed binary is untouched" test "$("$(mcp_bin_of "$H")" --version)" = "message-mcp 0.3.0"
out="$(upd "$H" --mcp-tag v0.3.2)"; rc=$?
check "an asset missing from checksums.txt is refused too" \
  bash -c '[ "$1" -ne 0 ] && grep -q "expected <absent>" <<<"$2"' _ "$rc" "$out"
out="$(upd "$H" --mcp-tag v9.9.9)"; rc=$?
check "a release without the asset fails cleanly" \
  bash -c '[ "$1" -ne 0 ] && grep -q "release v9.9.9 has no asset" <<<"$2"' _ "$rc" "$out"

echo "== update: never a downgrade"
H2="$(new_home ahead)"
put_old_mcp "$H2" 0.4.0
out="$(upd "$H2" --mcp-tag v0.3.0 --check --json)"; rc=$?
check "a message-mcp ahead of the release is current" \
  bash -c '[ "$1" -eq 0 ] && grep -q "\"update_available\":false}$" <<<"$2"' _ "$rc" "$out"
out="$(upd "$H2" --mcp-tag v0.3.0)"; rc=$?
check "and update leaves it alone" \
  bash -c '[ "$1" -eq 0 ] && [ "$("$2" --version)" = "message-mcp 0.4.0" ] && grep -q "newer than the newest release (0.3.0); left as is" <<<"$3"' \
  _ "$rc" "$(mcp_bin_of "$H2")" "$out"
out="$(MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" in_home "$H2" update --stdiod-tag v0.6.24 --mcp-tag v0.3.0 --check --json)"; rc=$?
check "an outdated daemon alone also makes --check exit 10" \
  bash -c '[ "$1" -eq 10 ] && grep -q "\"stdiod\":{[^}]*\"update_available\":true}" <<<"$2"' _ "$rc" "$out"

echo "== update over HTTP (loopback server)"
if command -v python3 >/dev/null 2>&1; then
  python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$REL" >"$TMP/http.log" 2>&1 &
  HTTP_PID=$!
  port=""
  for _ in $(seq 1 50); do
    port="$(sed -n 's/.*port \([0-9]*\).*/\1/p' "$TMP/http.log" | head -n 1)"
    [ -n "$port" ] && break
    sleep 0.1
  done
  if [ -n "$port" ]; then
    H3="$(new_home http)"
    put_old_mcp "$H3" 0.2.0
    out="$(MESSAGE_MCP_DOWNLOAD_BASE="http://127.0.0.1:$port/" in_home "$H3" update --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
    check "downloads and verifies over HTTP" \
      bash -c '[ "$1" -eq 0 ] && [ "$("$2" --version)" = "message-mcp 0.3.0" ]' _ "$rc" "$(mcp_bin_of "$H3")"
    out="$(MESSAGE_MCP_DOWNLOAD_BASE="http://127.0.0.1:$port" in_home "$H3" update --stdiod-tag v0.6.23 --mcp-tag v0.3.1)"; rc=$?
    check "and refuses a mismatch over HTTP" bash -c '[ "$1" -ne 0 ] && grep -q "checksum mismatch" <<<"$2"' _ "$rc" "$out"
  else
    check "the loopback HTTP server starts" false
  fi
  kill "$HTTP_PID" 2>/dev/null; wait "$HTTP_PID" 2>/dev/null; HTTP_PID=""
else
  check "python3 is available for the loopback HTTP checks" false
fi

echo "== install with stubs: download, supervise, submit (409 -> suffixed name)"
H="$(new_home inst)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\nauthenticated_user_id = "abc123"\n' \
  >"$H/.config/sealgate-stdiod/profiles/release/config.toml"
LOG="$TMP/inst.log"; : >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_TAKEN=messages MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "install exits 0" test "$rc" -eq 0
check "it installed message-mcp at the stable path" test "$("$(mcp_bin_of "$H")" --version)" = "message-mcp 0.3.0"
check "the signed-in device is not logged in again" bash -c '! grep -q " login" "$1"' _ "$LOG"
check "the daemon is supervised under messages-release" grep -qx -- '--profile release install --installer messages-release' "$LOG"
check "a taken name is retried with the user suffix" has "retrying as 'messages-abc'" "$out"
check "the server command is the bare 'message-mcp'" \
  grep -qx -- "--profile release server add messages-abc --display-name Messages --command message-mcp" "$LOG"
check "~/.local/bin/message-mcp links to the stable binary" \
  test "$(readlink "$H/.local/bin/message-mcp")" = "$(mcp_bin_of "$H")"
check "another device's name is not withdrawn: remove found no request of ours" \
  bash -c 'grep -qx -- "--profile release server remove messages" "$1" && ! grep -q "withdrew this device" <<<"$2"' _ "$LOG" "$out"
check "a queued request asks for dashboard approval" has "action: approve 'messages-abc' as an admin" "$out"
check "the 409s it handled are not shown raw" lacks "HTTP 409" "$out"
check "a queued request links an account once approved" has "action: once 'messages-abc' is approved, ask your agent" "$out"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_ADD_OUT='Registered messages (auto-approved)' MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "an auto-approved server needs no dashboard step" \
  bash -c '[ "$1" -eq 0 ] && grep -q "no dashboard approval needed" <<<"$2" && ! grep -q "action: approve" <<<"$2"' _ "$rc" "$out"
check "a re-run keeps a current message-mcp" has 'message-mcp 0.3.0 is current' "$out"
check "an auto-approved server is linked now, not 'once approved'" \
  bash -c 'grep -q "action: ask your agent to link an account" <<<"$1" && ! grep -q "is approved, ask your agent" <<<"$1"' _ "$out"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_SERVERS='[{"name":"messages"}]' MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "a re-run over an approved server submits nothing" \
  bash -c '[ "$1" -eq 0 ] && grep -q "already approved and bound to this device" <<<"$2" && ! grep -q "server add" "$3"' _ "$rc" "$out" "$LOG"
check "and goes straight to linking an account" has "action: ask your agent to link an account" "$out"
out="$(STUB_CONNECT= MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" \
  in_home "$H" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "no server is submitted before the daemon connects" \
  bash -c '[ "$1" -eq 0 ] && grep -q "$2" <<<"$3"' _ "$rc" "not registering the 'messages' server: the daemon has not registered its device yet" "$out"
echo "== re-run over an earlier pending request (the 409 is this device's own)"
H5="$(new_home pending)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\nauthenticated_user_id = "abc123"\n' \
  >"$H5/.config/sealgate-stdiod/profiles/release/config.toml"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_TAKEN=messages STUB_PENDING=1 MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" \
  in_home "$H5" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "exits 0" test "$rc" -eq 0
check "says it withdrew its own pending request and resubmits" \
  has "withdrew this device's pending request for 'messages' (it may carry an older command); submitting it again with 'message-mcp'" "$out"
check "the name stays 'messages' (no suffix)" \
  bash -c '[ "$(grep -c -- "server add messages --display-name Messages --command message-mcp" "$1")" -eq 2 ] && ! grep -q "messages-abc" "$1"' _ "$LOG"
check "and the resubmitted request is reported" has "submitted 'messages' (message-mcp) for approval" "$out"
check "the raw 409 before the withdrawal is not shown" lacks "HTTP 409" "$out"

echo "== a 409 while the backend is still registering the device"
H7="$(new_home settle)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\nauthenticated_user_id = "abc123"\n' \
  >"$H7/.config/sealgate-stdiod/profiles/release/config.toml"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_UNREGISTERED=2 SETTLE_WAIT=0 STUB_ADD_OUT='Registered messages (auto-approved)' \
  MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" in_home "$H7" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "exits 0" test "$rc" -eq 0
check "the same name is retried, not renamed" \
  bash -c '[ "$(grep -c -- "server add messages --display-name" "$1")" -eq 3 ] && ! grep -q "messages-abc" "$1"' _ "$LOG"
check "and lands auto-approved" has "'messages' (message-mcp) is registered; no dashboard approval needed" "$out"
check "nothing about another device holding it" lacks "held by another device" "$out"
: >"$LOG"; rm -f "$H7/.stub-adds"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_TAKEN=messages SETTLE_WAIT=0 \
  MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" in_home "$H7" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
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
  out="$(STUB_LOG="$LOG" STUB_CONNECT=1 STUB_PID="$1" STUB_CHILD_PID="$2" MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" \
    in_home "$H8" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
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

echo "== the ~/.local/bin link"
H6="$(new_home link)"
printf 'backend_url = "https://sg.example"\nclient_access_token = "x"\n' >"$H6/.config/sealgate-stdiod/profiles/release/config.toml"
printf '#!/bin/sh\necho "message-mcp 9.9.9"\n' >"$H6/.local/bin/message-mcp"; chmod +x "$H6/.local/bin/message-mcp"
: >"$LOG"
out="$(STUB_LOG="$LOG" STUB_CONNECT=1 MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" \
  in_home "$H6" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "a foreign file at ~/.local/bin/message-mcp is left alone" \
  bash -c '[ "$1" -eq 0 ] && [ ! -L "$2" ] && [ "$("$2")" = "message-mcp 9.9.9" ]' _ "$rc" "$H6/.local/bin/message-mcp"
check "with a warning that approval is then manual" has 'cannot auto-approve the server: an admin approves it by hand' "$out"
check "and the server is registered by the absolute path" \
  grep -qx -- "--profile release server add messages --display-name Messages --command $(mcp_bin_of "$H6")" "$LOG"
out="$(in_home "$H6" uninstall --yes --sg-backend https://sg.example)"
check "uninstall keeps a link it does not own" test -e "$H6/.local/bin/message-mcp"
H7="$(new_home relink)"
ln -s "$TMP/nowhere/message-mcp" "$H7/.local/bin/message-mcp"
out="$(MESSAGE_MCP_DOWNLOAD_BASE="$BASE_URL" in_home "$H7" install --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"
check "an existing symlink elsewhere is re-pointed at ours" test "$(readlink "$H7/.local/bin/message-mcp")" = "$(mcp_bin_of "$H7")"
check "install reports where the daemon finds it" has "the daemon runs 'message-mcp' from $H7/.local/bin/message-mcp" "$out"
mkdir -p "$H7/brew/bin"
printf '#!/bin/sh\necho "message-mcp 0.1.0"\n' >"$H7/brew/bin/message-mcp"; chmod +x "$H7/brew/bin/message-mcp"
out="$(in_home "$H7" doctor --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"
check "doctor warns when a copy earlier on the daemon's PATH shadows ours" \
  has "another message-mcp shadows this script's: the daemon runs $H7/brew/bin/message-mcp" "$out"
check "and gives the fix" has 'action: remove or rename' "$out"
out="$(in_home "$H7" status)"
check "status warns about it too" has 'shadows' "$out"
rm -f "$H7/brew/bin/message-mcp"
out="$(in_home "$H7" uninstall --yes --sg-backend https://sg.example)"
check "uninstall removes its own link" bash -c '[ ! -e "$1" ] && [ ! -L "$1" ]' _ "$H7/.local/bin/message-mcp"

H4="$(new_home nodeps)"
out="$(in_home "$H4" install --no-install-deps --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"; rc=$?
check "--no-install-deps stops at a missing message-mcp with the fix" \
  bash -c '[ "$1" -ne 0 ] && grep -q "message-mcp. is not installed" <<<"$2" && grep -q "re-run with --install-deps" <<<"$2"' _ "$rc" "$out"

echo "== doctor and status"
out="$(STUB_SERVERS='[{"name":"messages-abc"}]' in_home "$H" doctor --sg-backend https://sg.example --stdiod-tag v0.6.23 --mcp-tag v0.3.0)"
check "doctor reports the binary, its path and receipt" has "message-mcp 0.3.0 at $(mcp_bin_of "$H") (installed from v0.3.0)" "$out"
check "doctor compares it with the release" has 'message-mcp 0.3.0 is current' "$out"
check "doctor has no Beeper probe" bash -c '! grep -qi beeper <<<"$1"' _ "$out"
out="$(in_home "$H" status)"
check "status shows message-mcp" has "message-mcp 0.3.0: $(mcp_bin_of "$H")" "$out"

echo "== the no-release message"
fn="$(awk '/^die_no_mcp_tag\(\) \{/,/^}/' "$SCRIPT")"
out="$(bash -c "die() { printf '%s | %s\n' \"\$1\" \"\$2\"; exit 1; }; $fn
  MCP_LOOKUP=none MESSAGE_MCP_REPO=Edison-Watch/message-mcp PROG=prog; die_no_mcp_tag install")"
check "no release yet is said plainly, with no fallback" has '^message-mcp has no release yet' "$out"
out="$(bash -c "die() { printf '%s | %s\n' \"\$1\" \"\$2\"; exit 1; }; $fn
  MCP_LOOKUP=unreachable MESSAGE_MCP_REPO=Edison-Watch/message-mcp PROG=prog; die_no_mcp_tag update")"
check "an unreachable GitHub is not reported as no release" \
  bash -c 'grep -q "could not look up" <<<"$1" && grep -q "prog update --mcp-tag" <<<"$1"' _ "$out"

echo "== uninstall: a daemon shared with other servers"
data_dir() { case "$(uname -s)" in Darwin) printf '%s/Library/Application Support/message-mcp' "$1";; *) printf '%s/.config/message-mcp' "$1";; esac; }
u_home() {   # a HOME with message-mcp installed and some data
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
check "removes the message-mcp binary" test ! -e "$H/.local/share/sealgate/message-mcp"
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
