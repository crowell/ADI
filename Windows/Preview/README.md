# Preview the Windows build in a browser

Use the [native Windows app](../../BUILDING.md#build-the-windows-app) for everyday use. This optional preview runs the same x64 executable under Wine in a Linux container. It streams a private desktop to your browser with noVNC. Fonts, window frames and performance can differ from Windows.

## Stage the files on Windows

Follow the Windows build instructions through the WordCount build and backend setup. In the same PowerShell session at the root of the repository, run

```powershell
.\Windows\Container.ps1 -StageOnly
```

The command prints a new directory containing ADI, WordCount, the runtime DLLs, Qt plugins and the analysis backend. Copy that directory to the preview host as `.build/windows-preview` in your ADI checkout. Its top level should contain `ADI.exe`. Keep the staged files private.

## Start the preview on macOS or Linux

Use Docker with Linux x86-64 support. From the root of the checkout, run

```sh
docker build --platform linux/amd64 -t adi:windows-browser Windows/Preview
docker run --rm --platform linux/amd64 \
  --mount "type=bind,src=$PWD/.build/windows-preview,dst=/opt/adi,readonly" \
  -p 127.0.0.1:6082:6080 adi:windows-browser
```

Wait for the session password in the terminal, then [open the preview](http://127.0.0.1:6082/vnc.html?autoconnect=1&resize=scale) and enter it. ADI opens WordCount automatically. Keep the port bound to localhost. Closing the browser tab leaves the session running. Quit ADI or press Ctrl+C in the terminal to stop it and discard the session, including changes to the desktop layout.
