#!/bin/bash
set -eu
umask 077
for file in ADI.exe WordCount.exe platforms/qwindows.dll r2/bin/radare2.exe plugins/core_r2ghidra.dll; do
    if [ ! -r "/opt/adi/$file" ]; then
        echo "Missing /opt/adi/$file. Mount the output of Container.ps1 -StageOnly at /opt/adi." >&2
        exit 1
    fi
done

openbox --sm-disable &
wine cmd /c ver
ln -sfn /opt/adi "$WINEPREFIX/drive_c/ADI"
export ADI_R2='C:\ADI\r2\bin\radare2.exe'
export ADI_SAMPLE='C:\ADI\WordCount.exe'
export R2_LIBR_PLUGINS='C:\ADI\plugins'
export SLEIGHHOME='C:\ADI\plugins\r2ghidra_sleigh'

# x11vnc accepts eight password bytes. Keep the password out of process arguments.
file=$(mktemp)
python3 -c 'import secrets; print(secrets.token_urlsafe(6))' > "$file"
echo "Browser preview password: $(cat "$file")"
x11vnc -quiet -localhost -no6 -forever -shared -rfbport 5900 -passwdfile "rm:$file" &
websockify --web=/usr/share/novnc 0.0.0.0:6080 127.0.0.1:5900 &
cd "$WINEPREFIX/drive_c/ADI"
wine ADI.exe --sample &
wait -n
