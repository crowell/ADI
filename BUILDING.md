# Building ADI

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
