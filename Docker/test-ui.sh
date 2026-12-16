#!/bin/sh
# Run inside the test image. Each run owns its X server, clipboard and database.
set -eu
if [ "${1:-}" != "--inside-xvfb" ]; then
    exec xvfb-run -a -s "-screen 0 1440x900x24 -nolisten tcp" sh "$0" --inside-xvfb
fi

home=$(mktemp -d)
export HOME="$home" XDG_DATA_HOME="$home/data" XDG_CACHE_HOME="$home/cache"
export XDG_CONFIG_HOME="$home/config" XDG_RUNTIME_DIR="$home/run"
export QT_QPA_PLATFORM=xcb QT_SCALE_FACTOR=1
mkdir -m 700 "$XDG_RUNTIME_DIR"

# Observe commands sent to the real backend. This also verifies that F5
# actually requests decompilation, independent of the host architecture.
export real_r2="$ADI_R2"
cat >"$home/r2" <<'SH'
#!/bin/sh
tee -a "$HOME/requests" | "$real_r2" "$@"
SH
chmod +x "$home/r2"
ADI_R2="$home/r2" /src/.build/debug/ADI --sample &
app=$!
trap 'kill "$app" 2>/dev/null || true; wait "$app" 2>/dev/null || true; rm -rf "$home"' EXIT

wait_for_request() {
    for i in $(seq 1 150); do
        if grep -qs "^$1" "$home/requests"; then
            sleep 0.4  # Allow Qt to lay out the response.
            return
        fi
        kill -0 "$app"
        sleep 0.1
    done
    echo "Timed out waiting for $1" >&2
    exit 1
}

wait_for_request "agfj @"
window=$(timeout 5 xdotool search --sync --onlyvisible --name '^ADI$')
xdotool windowfocus --sync "$window" mousemove --window "$window" 680 102 click 1
wait_for_request tfj
xdotool mousemove --window "$window" 368 136 click 1 type --delay 60 xnyg
xdotool key ctrl+a ctrl+c
if [ "$(timeout 3 xclip -selection clipboard -o)" != xnyg ]; then
    echo "Local Types filter did not keep the shortcut keys" >&2
    exit 1
fi

: >"$home/requests"
xdotool mousemove --window "$window" 330 102 click 1
wait_for_request "agfj @"
: >"$home/requests"
xdotool key F5
wait_for_request "pdgj @"
xdotool key semicolon sleep 0.3 type --delay 40 "adi ui check"
xdotool key Return

python3 - <<'PY'
import json, os, pathlib, time
folder = pathlib.Path(os.environ["XDG_DATA_HOME"]) / "ADI/Databases"
for _ in range(100):
    for path in folder.glob("*.adi"):
        saved = json.loads(path.read_text())
        if saved["path"] == os.environ["ADI_SAMPLE"] and "adi ui check" in saved["comments"]:
            print("ADI UI passed: Local Types filter, F5, comment autosave")
            raise SystemExit(0)
    time.sleep(0.1)
raise SystemExit("Comment was not saved for WordCount")
PY

# Drag pseudocode to the right edge. A real split renders both views.
sleep 0.4
: >"$home/requests"
xdotool mousemove 440 102 mousedown 1 sleep 0.1 mousemove 850 205 sleep 0.1 \
        mousemove 1230 365 sleep 0.2 mouseup 1
wait_for_request "agfj @"
wait_for_request "pdgj @"

# Drag the split header to the center to detach it, then click Dock.
xdotool mousemove 955 102 mousedown 1 sleep 0.1 mousemove 830 210 sleep 0.1 \
        mousemove 765 315 sleep 0.2 mouseup 1
window_count() {
    for i in $(seq 1 50); do
        if [ "$(xdotool search --onlyvisible --name '^ADI$' | wc -l)" -eq "$1" ]; then
            # Mapping/unmapping precedes Qt's layout of the new controls.
            sleep 0.4
            return
        fi
        sleep 0.1
    done
    echo "Expected $1 ADI windows" >&2
    exit 1
}
window_count 2
panel=$(xdotool search --onlyvisible --name '^ADI$' | grep -vx "$window")
xdotool mousemove --window "$panel" 785 16 click 1
window_count 1
kill -0 "$app"
echo "ADI UI passed: split, float, redock"

# The returned pseudocode pane and the new lower-right hex pane must
# both follow the graph when a new function is chosen.
: >"$home/requests"
xdotool mousemove 388 102 mousedown 1 sleep 0.1 mousemove 815 262 sleep 0.1 \
        mousemove 1210 540 sleep 0.2 mouseup 1
wait_for_request "pxj "
: >"$home/requests"
xdotool mousemove 65 512 click 1
wait_for_request "pdgj @"
wait_for_request "agfj @"
wait_for_request "pxj "

# Detach both tools simultaneously. Their controls still belong to this
# workspace and should accept text, including ADI shortcut characters.
xdotool mousemove 52 100 mousedown 1 sleep 0.1 mousemove 350 180 sleep 0.1 \
        mousemove 680 315 sleep 0.2 mouseup 1
window_count 2
functions=$(xdotool search --onlyvisible --name '^ADI$' | grep -vx "$window")
xdotool windowfocus "$functions" mousemove --window "$functions" 123 50 click 1 type xnygfilter
xdotool key ctrl+a ctrl+c
if [ "$(timeout 3 xclip -selection clipboard -o)" != xnygfilter ]; then
    echo "The floating Functions filter did not keep the shortcut keys" >&2
    exit 1
fi
xdotool key BackSpace
xdotool mousemove 48 699 mousedown 1 sleep 0.1 mousemove 300 558 sleep 0.1 \
        mousemove 650 366 sleep 0.2 mouseup 1
window_count 3
console=$(xdotool search --onlyvisible --name '^ADI$' | grep -vx "$window" | grep -vx "$functions")
xdotool windowfocus "$console" mousemove --window "$console" 200 552 click 1 type 'px 24'
xdotool key Return
wait_for_request "px 24 @"
xdotool mousemove --window "$console" 785 16 click 1
window_count 2
# Drag the floating Functions header back into the left dock across native
# windows. Position the window so that the destination remains exposed.
xdotool windowmove "$functions" 325 120 sleep 0.2
xdotool mousemove --window "$functions" 58 16 mousedown 1 sleep 0.1 \
        mousemove 312 156 sleep 0.15 mousemove 155 210 sleep 0.2 mouseup 1
window_count 1
xdotool windowfocus --sync "$window" mousemove 60 137 click 1 key ctrl+a
xdotool type --delay 40 count_char
xdotool key ctrl+a ctrl+c sleep 0.1
if [ "$(timeout 3 xclip -selection clipboard -o)" != count_char ]; then
    echo "The Functions filter did not accept input after redocking" >&2
    exit 1
fi
kill -0 "$app"
echo "ADI UI passed: independent splits, detached Functions and Output, console input and docking"
