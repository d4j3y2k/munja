#!/bin/bash
# End-to-end check of ⌘↵ into a Rex pane, read back byte for byte.
# Needs a --dev build of Munja (./run.sh --dev) with Accessibility permission.
#
#   Tests/send-e2e.sh [runs]
#   SEND_KEY=hid Tests/send-e2e.sh [runs]   # press ⌘↵ through the HID tap, held 120 ms
#
# Opens a NEW Rex app window (your windows keep their sessions), shows a
# scratch session running Tests/paste-echo.py in it, then for each run puts a
# multi-line draft in Munja, summons it, presses ⌘↵ and compares what arrived.
# Checks: exact text, inside bracketed-paste markers, nothing after it (no
# Return), editor cleared, clipboard restored. Closes the window and the
# scratch session at the end.
#
# Every step that could reach your own windows is gated on Accessibility:
# Rex's focused window title must name the scratch session before a session
# switch, a send or a window close, or the test stops without acting.
set -uo pipefail
cd "$(dirname "$0")/.."
RUNS="${1:-3}"
CTL=./munjactl
CLIENT="${MUNJA_REX_CLIENT:-$(rex client ls --json | jq -r --arg pid "$(pgrep -x Rex | head -1)" '.clients[] | select(.info.kind=="app" and ((.principal.pid // 0)|tostring)==$pid) | .client_id' | head -1)}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/munja-e2e.XXXXXX")"
OUT="$WORK/paste.bin"

die() { echo "FAIL: $*" >&2; exit 1; }
[[ "$($CTL ping)" == pong ]] || die "no --dev Munja running"
$CTL state | grep -q '"axTrusted":true' || die "Munja has no Accessibility permission"
[[ -n "$CLIENT" ]] || die "no Rex app client found"

sessions() { rex ls --json | jq -r '.sessions[].session_id' | sort; }
focused() { $CTL axwindows | awk '/^\* /{sub(/^\* (main|    ) /,""); print; exit}'; }
wait_for() { local what="$1" cond="$2"; for _ in $(seq 1 100); do eval "$cond" && return 0; sleep 0.1; done; echo "FAIL: timed out waiting for $what" >&2; return 1; }

[[ "$($CTL axwindows | head -1)" == "frontmost: Rex"* ]] || die "Rex is not the frontmost app; not touching anything"
USER_TITLE="$(focused)"
[[ -n "$USER_TITLE" ]] || die "could not read Rex's focused window"
before="$(sessions)"
created="$(rex new munja-scratch --json -- python3 "$PWD/Tests/paste-echo.py" "$OUT")"
S="$(jq -r .session_id <<<"$created")"
LABEL="$(jq -r .label <<<"$created")"
B="$(jq -r '.initial_windows[0].block_ids[0]' <<<"$created")"
AUTO=""
OWN_WINDOW=no
cleanup() {
  # Close the window only if the focused one is verifiably the scratch window.
  if [[ $OWN_WINDOW == yes && "$(focused)" == *"$LABEL"* ]]; then rex -C "$CLIENT" do client.window.close >/dev/null 2>&1 || true; fi
  rex kill "$S" >/dev/null 2>&1 || true
  [[ -n "$AUTO" ]] && { rex kill "$AUTO" >/dev/null 2>&1 || true; }
}
trap cleanup EXIT

# A new Rex window (it comes with a fresh session of its own). Wait until it
# is the focused window, so the session switch below can only land in it.
rex -C "$CLIENT" do client.window.new >/dev/null || die "could not open a Rex window"
wait_for "the new Rex window" '[[ "$($CTL axwindows | grep -c "^[* ] ")" -ge 2 && "$(focused)" != "$USER_TITLE" ]]' || exit 1
OWN_WINDOW=yes
wait_for "the new window's session" '[[ -n "$(comm -13 <(echo "$before") <(sessions) | grep -v "^$S$")" ]]' || exit 1
AUTO="$(comm -13 <(echo "$before") <(sessions) | grep -v "^$S$" | head -1)"
rex -C "$CLIENT" do session.select session_id="$S" >/dev/null
wait_for "the scratch session in the new window" '[[ "$(focused)" == *"$LABEL"* ]]' || exit 1
$CTL axwindows | grep -qF -- "$USER_TITLE" || die "your window title changed; stopping"
wait_for "paste-echo" 'rex capture -s "$S" -b "$B" --trim 2>/dev/null | grep -q "waiting for a paste"' || exit 1
echo "scratch window: $(focused)"

TEXT=$'Munja e2e: first line\n  indented second line\twith a tab\nquotes "double" \'single\' `back` $(not run) \\ backslash\nunicode: café ✓ 🙂\n\nlast line after a blank, no trailing newline'
esc="$(printf '%s' "$TEXT" | sed -e 's/\\/\\\\/g' | awk 'NR>1{printf "\\n"} {printf "%s", $0}')"
clip_before="$(pbpaste)"
pass=0
for i in $(seq 1 "$RUNS"); do
  : > "$OUT"
  $CTL "settext $esc" >/dev/null
  $CTL show >/dev/null
  sleep 0.4
  target="$($CTL state | jq -r .target)"
  if [[ "$target" != "Rex" ]]; then $CTL hide >/dev/null; die "Munja's target is '$target', not Rex; not sending"; fi
  if [[ "$(focused)" != *"$LABEL"* ]]; then $CTL hide >/dev/null; die "Rex's focused window is '$(focused)', not the scratch one; not sending"; fi
  if [[ "${SEND_KEY:-}" == hid ]]; then $CTL hidkey cmd+return 120 >/dev/null   # through the system, released 120 ms later
  else $CTL key cmd+return >/dev/null; fi
  for _ in $(seq 1 100); do grep -q $'\e\\[201~' "$OUT" 2>/dev/null && break; sleep 0.05; done
  sleep 0.4
  verdict="$(python3 - "$OUT" "$TEXT" <<'PY'
import sys
got = open(sys.argv[1], "rb").read(); want = sys.argv[2].encode()
start, end = b"\x1b[200~", b"\x1b[201~"
if not got: print("nothing arrived"); sys.exit(1)
ok = got.startswith(start) and got.endswith(end) and got.count(start) == 1
body = got[len(start):-len(end)] if ok else got
nl = "CR" if b"\r" in body and b"\n" not in body else ("LF" if b"\n" in body else "none")
same = body.replace(b"\r", b"\n") == want
print(f"{len(got)} bytes, bracketed {'yes' if ok else 'NO'}, newlines {nl}, exact {'yes' if same else 'NO'}, nothing after {'yes' if ok else 'NO'}")
if not (ok and same): print("got:", repr(got)[:300]); sys.exit(1)
PY
)"; rc=$?
  sleep 0.2
  [[ "$($CTL text)" == '""' ]] && cleared=yes || cleared=NO
  [[ "$(pbpaste)" == "$clip_before" ]] && restored=yes || restored=NO
  echo "run $i: $verdict | editor cleared $cleared | clipboard restored $restored"
  [[ $rc == 0 && $cleared == yes && $restored == yes ]] && pass=$((pass+1))
  $CTL log | grep "send:" | tail -3 | sed 's/^/    /'
done
$CTL stats | jq -c '.sendToTarget'
echo "passed $pass of $RUNS"
[[ $pass == "$RUNS" ]]
