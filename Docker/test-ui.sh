#!/bin/sh
# Run inside the test image. Each run owns its X server, clipboard and database.
set -eu
if [ "${1:-}" != "--inside-xvfb" ]; then
    # Keep xvfb-run out of PID 1 so it receives Xvfb's readiness signal.
    xvfb-run -a -s "-screen 0 1440x900x24 -nolisten tcp" sh "$0" --inside-xvfb
    exit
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

wait_for_ghidra() {
    # Newer r2 builds may route the plugin through pdc.
    wait_for_request '\(pdgj @\|pdcj @ .* @e:cmd.pdc=pdg\)'
}

# xdotool returns once the keys are sent. Qt may still be updating the
# filter and xclip exits immediately if nobody owns the selection yet.
check_filter() {
    xdotool key --delay 50 ctrl+a ctrl+c
    for i in $(seq 1 50); do
        actual=$(timeout 1 xclip -selection clipboard -o 2>/dev/null || true)
        if [ "$actual" = "$1" ]; then return; fi
        kill -0 "$app"
        sleep 0.1
    done
    echo "$2 filter: expected '$1' on the clipboard, got '$actual'" >&2
    exit 1
}

wait_for_request "agfj @"
window=$(timeout 5 xdotool search --sync --onlyvisible --name '^ADI$')
xdotool windowfocus --sync "$window" mousemove --window "$window" 556 102 click 1
wait_for_request "pxj "
check_hex_copy() {
    for i in $(seq 1 30); do
        xdotool key ctrl+c sleep 0.1
        copied=$(timeout 1 xclip -selection clipboard -o 2>/dev/null || true)
        if echo "$copied" | grep -Eq "^([0-9A-F]{2} ){$(($1 - 1))}[0-9A-F]{2}$"; then return; fi
    done
    echo "Expected $1 hex bytes on the clipboard, got '$copied'" >&2
    exit 1
}
# Adjacent ASCII cells are closer than the system tap threshold.
xdotool mousemove 1035 142 mousedown 1 sleep 0.1 mousemove 1043 142 sleep 0.1 mouseup 1 sleep 0.3
check_hex_copy 2
xdotool mousemove 1035 142 click 1 sleep 0.3
check_hex_copy 1
# Drag down two rows at the same byte column. Both endpoints are included.
xdotool mousemove 660 142 mousedown 1 sleep 0.1 mousemove 675 162 sleep 0.15 \
        mousemove 660 182 sleep 0.15 mouseup 1 sleep 0.5
check_hex_copy 33
echo "ADI UI passed: ASCII click, short drag and multi-row hex selection and copy"
xdotool windowfocus --sync "$window" mousemove --window "$window" 680 102 click 1
wait_for_request tfj
xdotool mousemove --window "$window" 368 136 click 1 type --delay 60 xnyg
check_filter xnyg "Local Types"

# Create a known layout, filter the list, then click the third member.
# Y must leave the filter unchanged and open the editor for digitCount.
: >"$home/requests"
xdotool mousemove --window "$window" 579 136 click 1 sleep 0.4
printf '%s' 'struct WordStats { int words; int letters; int digitCount; };' | xclip -selection clipboard
xdotool key ctrl+v sleep 0.2 mousemove --window "$window" 944 560 click 1
wait_for_request tfj
xdotool mousemove --window "$window" 368 136 click 1 key ctrl+a type --delay 50 WordStats
xdotool sleep 0.3 mousemove --window "$window" 880 328 click 1 sleep 0.3 key y sleep 0.5
check_filter int "Member type"
: >"$home/requests"
xdotool type --delay 50 float
xdotool key Return
wait_for_request tfj
xdotool mousemove --window "$window" 368 136 click 1
check_filter WordStats "Local Types after editing"

: >"$home/requests"
xdotool mousemove --window "$window" 330 102 click 1
wait_for_request "agfj @"
: >"$home/requests"
xdotool key F5
wait_for_ghidra
xdotool key semicolon sleep 0.3 type --delay 40 "adi ui check"
xdotool key Return

python3 - <<'PY'
import json, os, pathlib, time
folder = pathlib.Path(os.environ["XDG_DATA_HOME"]) / "ADI/Databases"
for _ in range(100):
    for path in folder.glob("*.adi"):
        saved = json.loads(path.read_text())
        if saved["path"] == os.environ["ADI_SAMPLE"] and "adi ui check" in saved["comments"]:
            declarations = saved["typeEdits"]["declarations"]
            assert any("struct WordStats" in d and "float digitCount;" in d for d in declarations), declarations
            print("ADI UI passed: Local Types filter, member type shortcut, F5, comment autosave")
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
wait_for_ghidra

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
wait_for_ghidra
wait_for_request "agfj @"
wait_for_request "pxj "

# Detach both tools simultaneously. Their controls still belong to this
# workspace and should accept text, including ADI shortcut characters.
xdotool mousemove 52 100 mousedown 1 sleep 0.1 mousemove 350 180 sleep 0.1 \
        mousemove 680 315 sleep 0.2 mouseup 1
window_count 2
functions=$(xdotool search --onlyvisible --name '^ADI$' | grep -vx "$window")
xdotool windowfocus "$functions" mousemove --window "$functions" 123 50 click 1 type xnygfilter
check_filter xnygfilter "Floating Functions"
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
check_filter count_char "Redocked Functions"
kill -0 "$app"
echo "ADI UI passed: independent splits, detached Functions and Output, console input and docking"

# Rearrange the desktop, then quit with two independent native windows.
# Move Local Types to the first tab and give the right splits custom sizes.
xdotool mousemove 897 263 mousedown 1 sleep 0.1 mousemove 845 263 sleep 0.15 \
        mousemove 798 263 sleep 0.2 mouseup 1 sleep 0.3
xdotool mousemove 1110 382 mousedown 1 sleep 0.1 mousemove 1110 420 sleep 0.15 \
        mousemove 1110 457 sleep 0.2 mouseup 1 sleep 0.3
xdotool mousemove 381 101 mousedown 1 sleep 0.1 mousemove 337 101 sleep 0.15 \
        mousemove 292 101 sleep 0.2 mouseup 1 sleep 0.4
xdotool mousemove 240 102 click 1
window_count 2
functions=$(xdotool search --onlyvisible --name '^ADI$' | grep -vx "$window")
xdotool windowsize "$functions" 490 480 windowmove "$functions" 220 122 sleep 0.4
xdotool mousemove 1297 699 click 1
window_count 3
console=$(xdotool search --onlyvisible --name '^ADI$' | grep -vx "$window" | grep -vx "$functions")
xdotool windowsize "$console" 590 231 windowmove "$console" 725 465 sleep 0.4
xdotool windowsize "$window" 1390 855 windowmove "$window" 20 27 sleep 0.6
xdotool windowfocus --sync "$window" sleep 0.3 mousemove --window "$window" 46 101 click 1 sleep 0.2 key ctrl+q
window_count 0
wait "$app"

: >"$home/requests"
ADI_R2="$home/r2" /src/.build/debug/ADI --sample &
app=$!
window_count 3
wait_for_request tfj
wait_for_ghidra
wait_for_request "pxj "
python3 - <<'PY'
import json, os, pathlib, subprocess
settings = pathlib.Path(os.environ["XDG_CONFIG_HOME"]) / "ADI/desktop.json"
desktop = json.loads(settings.read_text())["desktop"]
assert desktop["tab"] == desktop["layout"]["order"][0] == "Local Types"
sizes = iter(desktop["sizes"])
assert dict(zip(sizes, sizes)) == {"Right": 519, "Lower right": 219}
windows = subprocess.check_output(["xdotool", "search", "--onlyvisible", "--name", "^ADI$"], text=True)
frames = set()
for window in windows.split():
    rows = subprocess.check_output(["xdotool", "getwindowgeometry", "--shell", window], text=True)
    frame = dict(row.split("=") for row in rows.splitlines())
    frames.add(tuple(int(frame[key]) for key in ("X", "Y", "WIDTH", "HEIGHT")))
assert frames == {(20, 27, 1390, 855), (220, 122, 490, 480), (725, 465, 590, 231)}, frames
print("ADI UI passed: restored tab order, active view, splits and independent window frames after restart")
PY
