# Building ADI

Choose [macOS with Xcode](#build-the-mac-app) or [Linux with Docker](#linux-with-docker).

## Build the Mac app

Install the full Xcode 26 or later and select it in **Xcode → Settings → Locations → Command Line Tools**. The layered app icon uses Xcode’s asset compiler. ADI targets macOS 14 or later and builds for the host architecture.

```sh
git clone https://github.com/crowell/ADI.git
cd ADI
make app
```

The result is a locally signed `dist/ADI.app` with the icon and a WordCount sample. The default build needs only Xcode and its command-line tools. It does not link against radare2 or require any other source checkouts.

## Run it

Install [radare2](https://github.com/radareorg/radare2#installation) for analysis. Install [r2ghidra](https://github.com/radareorg/r2ghidra#installing) for pseudocode and register typing. With Homebrew, run

```sh
brew install radare2
r2pm -U
r2pm -ci r2ghidra
open dist/ADI.app
```

If you already installed radare2 from source, skip the Homebrew command. Use the `r2pm` that belongs to that installation. Rebuild the plugin after changing the radare2 ABI.

Click **Sample**, select a function and press **F5** to verify decompilation. Debugging uses Xcode’s `lldb-dap`. Check it with `xcrun --find lldb-dap`.

ADI runs `r2` as a subprocess. It checks `ADI_R2`, then absolute directories in `PATH`, then `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` and `/opt/local/bin`. If Finder cannot locate your installation, launch ADI from a shell where `r2 -v` works.

```sh
ADI_R2="$(command -v r2)" dist/ADI.app/Contents/MacOS/ADI
```

## Develop and test

Open `Package.swift` in Xcode or use Swift Package Manager. The integration tests compile temporary Mach-O files from [Examples](Examples) and use your installed radare2 and r2ghidra. Some tests require Apple silicon.

```sh
make app CONFIG=debug
make test
ADI_TEST_DEBUGGER=1 make test
```

The last command also launches the test fixture under LLDB. For a quick Swift-only build without the icon and sample, run `swift build`.

## Optional native plugin

The standard build uses your installed r2ghidra. It can update function arguments and save temporary type overrides. For a second decompilation pass that propagates register-only temporary types, build ADI’s [optional plugin](Native/README.md). This requires Python 3 and a compatible, already built r2ghidra source tree with its object files intact.

```sh
make app NATIVE_TYPES=1
make test NATIVE_TYPES=1
```

The build looks for the source under `$(r2pm -H R2PM_GITDIR)/r2ghidra/src`. Set `R2GHIDRA_SRC` to the checkout’s `src` directory to override it. This bundle still needs compatible radare2 libraries and SLEIGH processor files. See [RELEASING.md](RELEASING.md) for distribution notes.

## Linux with Docker

Use Docker with Compose and BuildKit. From this branch, run

```sh
docker compose up --build
```

Open the [local desktop](http://127.0.0.1:6080/vnc.html?autoconnect=1&resize=scale) and enter the session password printed in the terminal. A fresh password is generated on each start. To find it again, run `docker compose logs adi | grep 'session password' | tail -1`. Keep the port on loopback. The browser connection uses unencrypted noVNC.

The desktop runs inside Linux as an unprivileged user. [QtSwiftUI](https://github.com/crowell/QtSwiftUI) renders ADI with Qt 6. The image includes Swift 6.2, LLDB, radare2 and r2ghidra 6.2.6, and a native ELF build of [WordCount](Examples/WordCount.c). The Dockerfile selects the backend for ARM64 or x86-64 and checks the downloads against SHA-256 digests.

![WordCount graph and pseudocode docked side by side on Linux](docs/linux.png)

Drag a tab along the strip to reorder it. Drop it at the left, right or bottom edge of the analysis area to split the view, then drag the divider to resize. Dropping in the middle opens a separate Qt window. You can also right-click a tab for placement options. Click **Dock** or close a floating window to return it to its tab slot.

Press **Space** to switch between graph and text, or **F5** for pseudocode. Click an operand and press **X** for references, **N** to rename or **Y** to set its type. If your browser captures a shortcut, use the toolbar or the **Pseudocode-A** tab. **F9** asks for confirmation before launching an executable under LLDB. Only debug programs you trust.

### Open your own file

Stop the sample with **Ctrl+C** first. Mount a readable file at a stable path inside the container, for example

```sh
docker compose run --rm --service-ports -v "$PWD/example:/inputs/example:ro" adi /inputs/example
```

ADI keeps autosaves in `/home/adi/.local/share/ADI/Databases`. Compose persists the home directory in the `adi-home` volume. **Save** writes a separate `.adi` document. When reopening a document, mount its original binary at the same path. Run `docker compose down` to remove the container and keep the volume.

### Run the Linux tests

```sh
docker build --target test -t adi:test .
docker run --rm --network none -e ADI_TEST_DEBUGGER=1 adi:test
```

This runs Swift tests, a local LLDB session on WordCount and Qt keyboard and docking tests under Xvfb. Omit `-e ADI_TEST_DEBUGGER=1` to skip launching the debugger.

### Native Linux development

For a local Qt window on Ubuntu 24.04, install the Swift 6.2 toolchain, Git, `qt6-base-dev`, `pkg-config`, `libx11-dev`, `libssl-dev` and `fonts-dejavu-core`. Install matching versions of radare2 and r2ghidra, with `r2` and `lldb-dap` on `PATH`. From a graphical session, run

```sh
mkdir -p .build/Examples
clang -g -O0 Examples/WordCount.c -o .build/Examples/WordCount
swift run ADI --sample
```

SwiftPM fetches the pinned QtSwiftUI revision on Linux only. Docker also pins transitive Swift packages in [Docker/Package.resolved](Docker/Package.resolved).

Linux supports one split alongside the main tab strip and multiple floating analysis windows. The Functions and Output panes stay in the main window. Edit local types as C declarations. The graphical struct builder and optional second decompilation pass for register-only temporaries are currently macOS features. LLDB on Linux expects a compatible local ELF executable.
