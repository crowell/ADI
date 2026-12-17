<p align="center"><img src="App/ADI.png" alt="ADI logo" width="96"></p>
<h1 align="center">ADI</h1>

ADI uses radare2 for disassembly and defaults to r2ghidra when installed. The built-in `pdc` works without plugins. [Choose a decompiler](docs/USAGE.md#choose-a-decompiler) in the status bar to switch to Kuna or another radare2 plugin. ADI runs on macOS with SwiftUI and on Linux and Windows x64 with [QtSwiftUI](https://github.com/crowell/QtSwiftUI).

With r2ghidra or [Kuna](BUILDING.md#optional-kuna-decompiler), press **N** to rename a local, argument or struct field, **Y** to change its type or [edit a called function’s prototype](docs/USAGE.md#edit-a-function-prototype), and **X** to find references. You can also [edit fields in ADI View and Local Types](docs/USAGE.md#change-a-field-type). ADI saves local edits per decompiler and shares struct definitions and function prototypes between them.

Open and save [native radare2 projects](docs/USAGE.md#save-and-open-radare2-projects) (`.rprj`) or keep using `.adi` databases.

With [r2ai](docs/USAGE.md#chat-with-r2ai), open parallel chat tabs about the current analysis, choose a provider or ACP agent, and review tool requests. The decompiler menu also supports `r2ai -d` and `decai -d`.

[Build for macOS](BUILDING.md#build-the-mac-app) · [Build for Linux](BUILDING.md#build-the-linux-app) · [Build for Windows](BUILDING.md#build-the-windows-app) · [User guide](docs/USAGE.md)

![Control-flow graph of WordCount’s main function in ADI](docs/graph.png)

![ARM64 disassembly and pseudocode side by side, with X9 highlighted and WordStats fields resolved](docs/pseudocode.png)
