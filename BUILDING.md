# Building ADI

Choose [macOS with Xcode](#build-the-mac-app), [Linux](#build-the-linux-app) or [Windows x64](#build-the-windows-app).

## Optional Kuna decompiler

All platforms use radare2 for analysis and built-in pseudocode. For pseudocode editing, you can install r2ghidra, [Kuna](https://github.com/Noelo-Lab/kuna/releases) or both. ADI runs Kuna locally as a separate process. No rebuild is needed.

1. Download the standalone Kuna CLI archive for your OS and CPU. ADI uses `kuna decompile --json --tokens` and `--assert` for type assignments. It was tested with [v1.1022](https://github.com/Noelo-Lab/kuna/releases/tag/v1.1022).
2. Extract `kuna` or `kuna.exe` into a directory on `PATH`. On macOS and Linux, ADI also checks `~/.local/bin`. To select a specific executable, set `ADI_KUNA` to its absolute path before launching ADI.
3. Open a binary, [select Kuna](docs/USAGE.md#choose-a-decompiler) in the status bar and press **F5**. The first run can take longer while Kuna prepares its processor specifications.

To run the optional integration tests with both engines, set `ADI_KUNA` to the executable and `ADI_SAMPLE` to a local, unoptimized WordCount binary built from [Examples/WordCount.c](Examples/WordCount.c) with symbols, then run `swift test --filter Kuna`. On macOS, `make app` builds the sample at `.build/Examples/WordCount`.

## Build the Mac app

Install the full Xcode 26 or later and select it in **Xcode → Settings → Locations → Command Line Tools**. The layered app icon uses Xcode’s asset compiler. ADI targets macOS 14 or later and builds for the host architecture.

```sh
git clone https://github.com/crowell/ADI.git
cd ADI
make app
```

The result is a locally signed `dist/ADI.app` with the icon and a WordCount sample. The default build needs only Xcode and its command-line tools. It does not link against radare2 or require any other source checkouts.

### Run it

Install [radare2](https://github.com/radareorg/radare2#installation) for analysis and pseudocode. For editing, optionally install [r2ghidra](https://github.com/radareorg/r2ghidra#installing), [Kuna](#optional-kuna-decompiler) or both. Register typing in ADI View requires r2ghidra. With Homebrew, run

```sh
brew install radare2
# Optional, for r2ghidra editing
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

### Develop and test

Open `Package.swift` in Xcode or use Swift Package Manager. The integration tests compile temporary Mach-O files from [Examples](Examples) and use your installed radare2 and r2ghidra. Some tests require Apple silicon.

```sh
make app CONFIG=debug
make test
ADI_TEST_DEBUGGER=1 make test
```

The last command also launches the test fixture under LLDB. For a quick Swift-only build without the icon and sample, run `swift build`.

The [macOS workflow](.github/workflows/macos.yml) builds and verifies the signed app bundle on Apple silicon. To repeat its tests on macOS 26, run `sh .github/scripts/test-macos.sh`. The script verifies and extracts radare2 and r2ghidra 6.2.6 into a temporary directory and removes it after testing.

### Optional native plugin

When you select r2ghidra, the standard build uses your installed plugin. It can update function arguments and save temporary type overrides. For a second decompilation pass that propagates register-only temporary types, build ADI’s [optional plugin](Native/README.md). This requires Python 3 and a compatible, already built r2ghidra source tree with its object files intact.

```sh
make app NATIVE_TYPES=1
make test NATIVE_TYPES=1
```

The build looks for the source under `$(r2pm -H R2PM_GITDIR)/r2ghidra/src`. Set `R2GHIDRA_SRC` to the checkout’s `src` directory to override it. This bundle still needs compatible radare2 libraries and SLEIGH processor files. See [RELEASING.md](RELEASING.md) for distribution notes.

## Build the Linux app

ADI opens a native Qt 6 window on your Linux desktop. Swift Package Manager fetches the pinned [QtSwiftUI](https://github.com/crowell/QtSwiftUI) dependency automatically.

### Install dependencies on Ubuntu 24.04

Install [Swift 6.2 for Linux](https://www.swift.org/install/linux/). With [Swiftly](https://docs.swift.org/latest/documentation/swiftlydocs/use-toolchains/), run `swiftly install 6.2.4` and `swiftly use 6.2.4` to select the tested toolchain. Then install the development packages and [Wayland plugin](https://packages.ubuntu.com/en/noble/libs/qt6-wayland).

```sh
sudo apt update
sudo apt install build-essential git curl unzip pkg-config \
    qt6-base-dev qt6-wayland libx11-dev libssl-dev fonts-dejavu-core
swift --version
pkg-config --modversion Qt6Widgets libcrypto
```

ADI prefers r2ghidra when installed and can use radare2’s built-in `pdc` without plugins. If you already have radare2 and do not need r2ghidra, skip to [Build and launch](#build-and-launch). For r2ghidra with [radare2 6.2.6](https://github.com/radareorg/radare2/releases/tag/6.2.6), install its matching plugin from the same user account that will run ADI.

```sh
r2pm -U
r2pm -bi r2ghidra
```

<details>
<summary>Install radare2 and r2ghidra on x86-64 or ARM64</summary>

Run these commands as your regular user. They verify the [radare2 6.2.6](https://github.com/radareorg/radare2/releases/tag/6.2.6) and [r2ghidra 6.2.6](https://github.com/radareorg/r2ghidra/releases/tag/6.2.6) downloads, install the radare2 package system-wide and extract the plugin into your user directory.

```sh
(
set -e
arch=$(dpkg --print-architecture)
case "$arch" in
  amd64)
    cpu=x86
    r2_hash=0dddf90e217e38a6a658881b9ec7e217198487c75b7f82a332b3cbd30834636f
    plugin_hash=eba7384221594308a434eedda958e16f07c95fdf3938474e16b3978c0d3d053b
    ;;
  arm64)
    cpu=arm
    r2_hash=527a8c8a970d5d5013d46ba20d50ef884e33650285c9b3ced64f225b87b7573d
    plugin_hash=91053ea6d56900ee422d0854907d430fa689fed8059d880073ba9569d04d747d
    ;;
  *) echo "No prebuilt package listed for $arch" >&2; exit 1 ;;
esac
deb="radare2_6.2.6_${arch}.deb"
zip="r2ghidra-6.2.6-linux-$cpu-64.zip"
curl -fLO "https://github.com/radareorg/radare2/releases/download/6.2.6/$deb"
curl -fLO "https://github.com/radareorg/r2ghidra/releases/download/6.2.6/$zip"
printf '%s  %s\n' "$r2_hash" "$deb" "$plugin_hash" "$zip" | sha256sum -c -
sudo apt install "./$deb"
plugins=$(r2 -H R2_USER_PLUGINS)
mkdir -p "$plugins"
unzip -q "$zip" 'plugins/*' -d "$(dirname "$plugins")"
)
```

</details>

### Build and launch

Run these commands in a terminal on your Linux desktop. The final two commands compile [WordCount](Examples/WordCount.c) beside ADI and open it for analysis.

```sh
git clone https://github.com/crowell/ADI.git
cd ADI
swift build -c release --product ADI
clang -g -O0 Examples/WordCount.c -o .build/release/WordCount
.build/release/ADI --sample
```

Use **Open** to select another binary, a [radare2 project](docs/USAGE.md#save-and-open-radare2-projects) (`.rprj`) or an ADI database (`.adi`). You can also supply a path directly with `.build/release/ADI /bin/ls`. ADI saves edits under `$XDG_DATA_HOME/ADI/Databases`, which defaults to `~/.local/share/ADI/Databases`. Keep the original binary at the same path when reopening a database.

![WordCount on Linux with a control-flow graph, pseudocode and hex bytes showing the same instruction](docs/linux.png)

Press **Space** to switch between graph and text, or **F5** for pseudocode. To recreate this layout, drag **Pseudocode-A** to the upper right and **Hex View-1** to the lower right. Drag the dividers to resize them. You can also [move or detach Functions and Output](docs/USAGE.md#linux-and-windows). ADI remembers the layout automatically. Use [Desktop → Save Desktop](docs/USAGE.md#remember-a-desktop) to keep a fixed startup layout.

### Verify the setup

- If ADI cannot find radare2, set `ADI_R2` to the absolute path of the `r2` executable. To check which decompilers radare2 detects, run `r2 -Nq -c 'LDj' /bin/true`.
- For debugging, check `command -v lldb-dap` in the shell that launches ADI. **F9** asks before starting a local ELF executable under LLDB. Only run programs you trust.
- Run `swift test` for the Linux suite. Use `ADI_TEST_DEBUGGER=1 swift test` to include the LLDB test on a locally compiled sample.

The [Linux workflow](.github/workflows/linux.yml) runs on x86-64 and ARM64. To repeat the unit tests and the Xvfb desktop checks for decompilation, docking and layout restoration on your architecture, run

~~~sh
docker build --target test -t adi:test .
docker run --rm --network none adi:test
~~~

## Build the Windows app

ADI opens a native Qt window on Windows x64. Install Git, Visual Studio 2022 with **Desktop development with C++** and the Windows SDK, [Swift 6.2.4 for Windows](https://www.swift.org/install/windows/) and the **Qt 6.8.3 MSVC 2022 64-bit** kit. Only Qt Base is needed. SwiftPM fetches [QtSwiftUI](https://github.com/crowell/QtSwiftUI).

### Build and open WordCount

Run these commands in PowerShell. Set the Qt path to the kit directory containing `lib\Qt6Widgets.lib`.

~~~powershell
git clone https://github.com/crowell/ADI.git
cd ADI
swift package resolve
. .\.build\checkouts\QtSwiftUI\Scripts\WindowsQt.ps1 'C:\Qt\6.8.3\msvc2022_64'
swift build --build-tests -j 4
clang -O0 Examples\WordCount.c -o .build\debug\WordCount.exe
. .\Windows\Backend.ps1
.\.build\debug\ADI.exe --sample
~~~

The leading dots load settings into the current shell. In a new PowerShell window, run both dot-sourced scripts again from the checkout before launching ADI. If you see a missing Qt DLL or platform plugin error, check that the selected kit has `bin\Qt6Widgets.dll` and `plugins\platforms\qwindows.dll`.

[Backend.ps1](Windows/Backend.ps1) downloads Windows x64 builds of radare2 and r2ghidra 6.2.6, verifies their SHA-256 checksums and extracts them under `.build\windows-r2`. To use your own installation, skip that script and put `radare2.exe` on `PATH` or set `ADI_R2` to its full path. For pseudocode editing, install the matching r2ghidra plugin or [Kuna](#optional-kuna-decompiler).

Select `main` and press **F5** for pseudocode. Drag a tab or the **Functions** or **Output** header to a highlighted edge to split the workspace. ADI [remembers the layout](docs/USAGE.md#remember-a-desktop) and stores databases under `%LOCALAPPDATA%\ADI\Databases`. If the disassembly columns look uneven, install a fixed-width font such as [Cascadia Mono](https://github.com/microsoft/cascadia-code/releases) and reopen ADI.

![WordCount.exe open in ADI on Windows x64](docs/windows.png)

### Check the Windows build

Close ADI and run these commands in the same PowerShell session to test PE analysis, decompilation, database edits and desktop restoration.

~~~powershell
$env:ADI_SAMPLE = (Resolve-Path .build\debug\WordCount.exe).Path
$env:ADI_REQUIRE_DECOMPILER = '1'
swift test --skip-build
~~~

Debugging is experimental on Windows. ADI looks for `lldb-dap.exe` on `PATH`. Check with `Get-Command lldb-dap.exe`. The [Windows test workflow](.github/workflows/windows.yml) does not launch a debugger.

### Optional containers

Both options use the build and backend from the PowerShell steps above.

- **Windows container** — With Docker in Windows container mode on a host compatible with Windows Server LTSC 2022, run `.\Windows\Container.ps1`. It builds the [test image](Windows/Dockerfile), checks r2ghidra and writes a headless capture to `.build\captures\desktop.png`.
- **Browser preview** — Run `.\Windows\Container.ps1 -StageOnly` to prepare a private directory with the Windows executables, runtime libraries, Qt plugins and backend. Follow the [browser setup](Windows/Preview/README.md) to run it with Wine and noVNC in a Linux container.

The `windows-x64-preview` CI artifact contains only `ADI.exe` and `WordCount.exe`. It requires the matching runtime and backend files above.
