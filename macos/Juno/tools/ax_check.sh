#!/bin/zsh
# Accessibility regression check: no window state may crash Juno when an accessibility client reads it.
# Builds a separate test copy (bundle id local.personaplex.juno.axtest, ad hoc signed, scratch vault and
# JUNO_HOME, never /Applications), then walks the whole accessibility tree with tools/walk_accessibility.swift:
#   demo  (default) no engine: every sidebar area and the island idle / compact / expanded
#   live  also loads the engine (GPU, ~12 GB): a typed turn, then reads while the reply arrives. This is the
#         case that crashed on 6 Dec 2026 (label on selectable text). The test copy's engine page gets a silent
#         input stream instead of the microphone, so no microphone prompt appears.
# Needs: this terminal allowed in Privacy & Security > Accessibility; `orca` CLI for the live typing step.
# Usage: macos/Juno/tools/ax_check.sh [demo|live]
set -uo pipefail
MODE="${1:-demo}"
HERE="${0:A:h}"; JUNO="${HERE:h}"
WORK="${AX_CHECK_DIR:-${TMPDIR:-/tmp}/juno-ax-check}"
APP="$WORK/JunoAXTest.app"
mkdir -p "$WORK/home" "$WORK/vault"
fail=0

echo "==> Building test copy"
JUNO_SIGN_IDENTITY=- JUNO_BUNDLE_ID=local.personaplex.juno.axtest "$JUNO/build.sh" >"$WORK/build.log" 2>&1 || { echo "build failed: $WORK/build.log"; exit 1; }
rm -rf "$APP"; cp -R "$JUNO/build/Juno.app" "$APP"
xcrun swiftc -O -o "$WORK/walk" "$HERE/walk_accessibility.swift" -framework AppKit || exit 1

stop() { pkill -f "$APP/Contents/MacOS/Juno"; sleep 1 }
launch() {   # launch through LaunchServices so macOS attributes any prompt to the test copy
  stop
  open -n -g --env JUNO_HOME="$WORK/home" --stdout "$WORK/app.log" --stderr "$WORK/app.err" "$APP" --args -JunoVault "$WORK/vault" -junoOnboarded YES "$@"
  for _ in {1..20}; do PID=$(pgrep -f "$APP/Contents/MacOS/Juno" | head -1); [[ -n "$PID" ]] && break; sleep 0.5; done
}
check() {    # check <label> <walker args...>
  local label=$1; shift
  if "$WORK/walk" "$PID" "$@" >"$WORK/walk-$label.txt" 2>&1; then echo "PASS $label"; else echo "FAIL $label (see $WORK/walk-$label.txt)"; fail=1; fi
}

if [[ $MODE == demo ]]; then
  launch -JunoDemo speaking -JunoIslandDemo YES; sleep 6; check main-areas 2 --areas
  for st in thinking-panel rich confirm hearing; do launch -JunoDemo $st -JunoIslandDemo YES; sleep 5; check "demo-$st" 2; done
  for mode in compact expanded; do launch -JunoIslandPreview YES -JunoDemo speaking -JunoIslandMode $mode; sleep 3; check "island-$mode" 3; done
else
  sed -i '' 's#mic = await navigator.mediaDevices.getUserMedia([^;]*;#mic = ctx.createMediaStreamDestination().stream;#' "$APP/Contents/Resources/ui/index.html"
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1
  : > "$WORK/home/Library/Logs/Juno/server.log" 2>/dev/null
  launch -JunoNoPrompts YES -JunoAutoSay "Count from one to three."
  # Wait for the first reply to be fully spoken before typing the second turn.
  for _ in {1..120}; do grep -q "JUNO_LATENCY" "$WORK/home/Library/Logs/Juno/server.log" 2>/dev/null && break; sleep 2; done
  sleep 12
  wid=""; idx=""
  for _ in {1..5}; do
    orca computer list-windows --app pid:$PID --json > "$WORK/windows.json" 2>&1
    wid=$(python3 -c "import json,sys;print(next(w['id'] for w in json.load(open(sys.argv[1]))['result']['windows'] if w['title']=='Juno'))" "$WORK/windows.json" 2>/dev/null) && break
    sleep 2
  done
  [[ -n "$wid" ]] || { echo "FAIL orca could not list the main window: $(head -c 300 "$WORK/windows.json")"; stop; exit 1; }
  orca computer get-app-state --app pid:$PID --window-id $wid --query "text field" --no-screenshot --json > "$WORK/field.json" 2>&1
  idx=$(python3 -c "import json,sys,re;t=json.load(open(sys.argv[1]))['result']['snapshot']['treeText'];print([re.match(r'\s*(\d+)',l).group(1) for l in t.splitlines() if 'text field' in l and not l.startswith('The')][0])" "$WORK/field.json" 2>/dev/null)
  [[ -n "$idx" ]] || { echo "FAIL could not find the type field: $(head -c 300 "$WORK/field.json")"; stop; exit 1; }
  orca computer type-text --app pid:$PID --window-id $wid --element-index $idx --text "Count from four to six." --no-screenshot --json > "$WORK/type.json"
  # Submit: click the field and press Return (needs the test window on the current Space);
  # otherwise press Return on the focused field through accessibility.
  orca computer click --app pid:$PID --window-id $wid --element-index $idx --no-screenshot --json >/dev/null 2>&1
  if ! orca computer press-key --app pid:$PID --window-id $wid --key Return --no-screenshot --json 2>/dev/null | grep -q '"ok": true'; then
    "$WORK/walk" "$PID" 0 --confirm >/dev/null 2>&1
  fi
  sleep 1
  check live-typed-turn 1
  for i in {1..5}; do check "live-reply-$i" 1; done
  sleep 3
  if [[ $(grep -c "JUNO_ROUTE" "$WORK/home/Library/Logs/Juno/server.log") -lt 2 ]]; then
    echo "FAIL the typed turn was not submitted (is the test window on another Space?), so the live case was not exercised"; fail=1
  fi
fi
stop
[[ $fail == 0 ]] && echo "OK: no window state crashed Juno" || echo "FAILED"
exit $fail
