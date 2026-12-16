#!/bin/bash
set -eu

# VNC accepts eight password bytes. Keep them out of the URL and process list.
password=$(python3 -c 'import secrets; print(secrets.token_urlsafe(6))')
file=$(mktemp)
trap 'rm -f "$file"; kill $(jobs -pr) 2>/dev/null || true' EXIT
trap 'exit 0' INT TERM HUP
printf '%s\n' "$password" > "$file"

openbox --sm-disable &
x11vnc -quiet -localhost -no6 -forever -shared -rfbport 5900 -passwdfile "rm:$file" &
websockify --web=/usr/share/novnc 0.0.0.0:6080 127.0.0.1:5900 &
/opt/adi/bin/ADI "$@" &

printf 'Open http://127.0.0.1:6080/vnc.html?autoconnect=1&resize=scale\n'
printf 'Enter this session password when prompted: %s\n' "$password"
wait -n
