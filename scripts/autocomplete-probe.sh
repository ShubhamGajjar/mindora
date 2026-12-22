#!/bin/bash
# Spike S2 (docs/specs/S2.md): what autocomplete sees of the field you're typing in, in the app you're
# testing. Mindora must be running (it holds the Accessibility grant); this only talks to its socket.
#
# Prints lengths, roles, rectangles, timings and flags only, never the field's text, and appends one
# row to ~/Library/Application Support/Mindora/spikes/S2/matrix.md for the S2 matrix.
#
#   scripts/autocomplete-probe.sh                  probe only
#   scripts/autocomplete-probe.sh --overlay        also show grey ghost text at the caret and ask where it landed
#   scripts/autocomplete-probe.sh --tabs           also check Tab capture (you press Tab, then ⌥Tab)
#   scripts/autocomplete-probe.sh --all            both
#   options: --label "Gmail in Chrome"   --delay 5 (seconds to click into the field)
#
# Use a new, empty draft, note or message you can throw away: the ⌥Tab step types a real Tab.
set -euo pipefail

SOCK="$HOME/Library/Application Support/Mindora/run/mindora.sock"
OUT_DIR="$HOME/Library/Application Support/Mindora/spikes/S2"
overlay=0 tabs=0 delay=5 label=""
while (($#)); do
  case "$1" in
    --overlay) overlay=1 ;;
    --tabs) tabs=1 ;;
    --all) overlay=1 tabs=1 ;;
    --delay) delay="$2"; shift ;;
    --label) label="$2"; shift ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done

[[ -S "$SOCK" ]] || { echo "Mindora isn't running (no socket at $SOCK). Open it, then try again." >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is needed (it comes with Xcode's command line tools)." >&2; exit 1; }

# One JSON-RPC call over the socket; prints the reply's result (or exits with its error).
call() {
  python3 -I - "$SOCK" "$1" "${2:-{\}}" "${3:-30}" <<'PY'
import json, socket, sys
path, method, params, timeout = sys.argv[1], sys.argv[2], json.loads(sys.argv[3]), float(sys.argv[4])
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(timeout)
s.connect(path)
s.sendall((json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}) + "\n").encode())
buf = b""
while b"\n" not in buf:
    chunk = s.recv(65536)
    if not chunk:
        break
    buf += chunk
reply = json.loads(buf.split(b"\n")[0])
if "error" in reply:
    sys.stderr.write("Mindora: %s\n" % reply["error"].get("message"))
    sys.exit(1)
print(json.dumps(reply.get("result")))
PY
}

countdown() {
  local n=$1
  while ((n > 0)); do printf '\r  %s… ' "$n"; sleep 1; ((n--)); done
  printf '\r          \r'
}

echo "Click into a text field in the app you're testing and put the caret after a few words."
echo "Probing in $delay seconds; don't switch back to the terminal."
countdown "$delay"
probe=$(call autocomplete.probe)

# Only these fields are printed; the probe returns no text, and this keeps it that way.
python3 -I - "$probe" <<'PY'
import json, sys
p = json.loads(sys.argv[1])
def rect(r):
    return "-" if not r else "x %g y %g w %g h %g" % (r["x"], r["y"], r["width"], r["height"])
rows = [
    ("app", "%s (%s)" % (p.get("appName"), p.get("bundleID"))),
    ("adapter / policy", "%s / %s" % (p.get("adapter"), p.get("policy"))),
    ("role", "%s %s" % (p.get("role"), p.get("subrole") or "")),
    ("secure / secure input", "%s / %s" % (p.get("secure"), p.get("secureEventInput"))),
    ("editable", p.get("editable")),
    ("electron / AXManualAccessibility", "%s / %s" % (p.get("electron"), p.get("manualAccessibility") or "not needed")),
    ("in browser", p.get("inBrowser")),
    ("field length / selection", "%s / %s+%s" % (p.get("fieldLength"), p.get("selectionLocation"), p.get("selectionLength"))),
    ("chars before / after caret", "%s / %s" % (p.get("beforeLength"), p.get("afterLength"))),
    ("caret", "%s via %s" % (rect(p.get("caret")), p.get("caretMethod"))),
    ("field frame", rect(p.get("elementFrame"))),
    ("window frame", rect(p.get("windowFrame"))),
    ("trust", "%s → %s %s" % (p["trust"]["score"], p["trust"]["placement"], " ".join(p["trust"].get("reasons", [])))),
    ("font", "-" if not p.get("font") else "%s %s pt" % (p["font"].get("name"), p["font"].get("size"))),
    ("hints", ", ".join("%s:%d chars" % (h["kind"], h["length"]) for h in p.get("hints", [])) or "-"),
    ("window title length", p.get("windowTitleLength")),
]
for name, value in rows:
    print("  %-34s %s" % (name, value))
print("  attempts:")
for a in p.get("attempts", []):
    print("    %-20s %-32s %6.2f ms  %s" % (a["method"], rect(a.get("rect")), a["milliseconds"], a.get("error") or a.get("note") or ""))
t = p["timings"]
print("  timings (ms): focus %.1f, attributes %.1f, text %.1f, caret %.1f, font %.1f, hints %.1f, total %.1f"
      % (t["focus"], t["attributes"], t["text"], t["caret"], t["font"], t["hints"], t["total"]))
if not p.get("accessibilityTrusted"):
    print("\n  Mindora doesn't have Accessibility: System Settings → Privacy & Security → Accessibility.")
PY

overlay_result="-"
if ((overlay)); then
  echo
  echo "Overlay: click back into the same field (caret where it was). Grey text appears for 4 seconds."
  countdown 3
  shown=$(call autocomplete.overlay '{"text": "ghost text here", "seconds": 4}')
  python3 -I -c 'import json,sys; r=json.loads(sys.argv[1]); print("  shown: %s (%s, trust %s → %s)%s" % (r["shown"], r["caretMethod"], r["trust"]["score"], r["trust"]["placement"], "" if r["shown"] else ", " + str(r.get("reason"))))' "$shown"
  read -r -p "  Did \"ghost text here\" start right after the caret, on its line? [y = exact / n = off / c = close but off by a little] " answer
  overlay_result="${answer:-?}"
fi

tabs_result="-" option_result="-"
if ((tabs)); then
  echo
  echo "Tab capture: click back into the field, then press Tab three times (and nothing else) within 8 seconds."
  echo "Mindora swallows them, so nothing should happen in the app."
  countdown 3
  t=$(call autocomplete.tabtest '{"seconds": 8}' 20)
  tabs_result=$(python3 -I -c 'import json,sys; r=json.loads(sys.argv[1]); print("caught %d, app got them: %s%s" % (r["caught"], {True: "yes", False: "no", None: "can'"'"'t tell"}[r.get("appReceivedTabs")], "" if not r.get("error") else ", " + r["error"]))' "$t")
  echo "  $tabs_result"
  read -r -p "  Now check ⌥Tab passes through (it types a real Tab)? [y/N] " again
  if [[ "$again" == [yY]* ]]; then
    echo "  Click back into the field and press ⌥Tab once within 5 seconds."
    countdown 3
    t=$(call autocomplete.tabtest '{"seconds": 5}' 15)
    option_result=$(python3 -I -c 'import json,sys; r=json.loads(sys.argv[1]); print("⌥Tab passed %d, Tab caught %d, field changed: %s" % (r["optionTabPassed"], r["caught"], r.get("fieldBefore") != r.get("fieldAfterTabs")))' "$t")
    echo "  $option_result"
  fi
fi

mkdir -p "$OUT_DIR"
matrix="$OUT_DIR/matrix.md"
[[ -f "$matrix" ]] || {
  echo "| Date | App | Bundle ID | Adapter | Policy | Role | Caret method | Trust → placement | Overlay by eye | Tab | ⌥Tab | Font pt | Read ms |"
  echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|"
} >"$matrix"
row=$(python3 -I - "$probe" "$label" "$overlay_result" "$tabs_result" "$option_result" <<'PY'
import datetime, json, sys
p = json.loads(sys.argv[1])
label = sys.argv[2] or p.get("appName") or "?"
font = (p.get("font") or {}).get("size")
print("| %s | %s | %s | %s | %s | %s | %s | %s → %s | %s | %s | %s | %s | %.0f |" % (
    datetime.date.today().isoformat(), label.replace("|", "/"), p.get("bundleID"), p.get("adapter"), p.get("policy"),
    p.get("role"), p.get("caretMethod"), p["trust"]["score"], p["trust"]["placement"], sys.argv[3], sys.argv[4], sys.argv[5],
    font if font is not None else "-", p["timings"]["total"]))
PY
)
echo "$row" >>"$matrix"
echo
echo "Added to $matrix:"
echo "$row"
