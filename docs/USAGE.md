# Using ADI

On **Linux and Windows**, choose **Open WordCount** if you built the sample. Use **Ctrl+O** to open a binary, radare2 project or ADI database. Press **Ctrl+S** to save a copy. Windows builds of WordCount may show generated names such as `sub_140001070`. Start with `main`.

On **macOS**, choose **Sample** to inspect WordCount. Use **New** or **⌘O** to open a binary, application bundle, radare2 project or ADI database. You can also drag a file onto the window. Open **ADI → About ADI** to check the version and build number.

## Save and open radare2 projects

Press **⌘S** on macOS or **Ctrl+S** on Linux and Windows to save a native `.rprj` project. Open it again with **Open** or load it in radare2 with `prj load example.rprj` while the original binary is open. To bring work from radare2 into ADI, run `prj save example.rprj` in radare2 and open that file in ADI.

Keep the original binary in place. ADI supports RPRJ versions 5 and 6 with one local binary. The first export from a binary or ADI database runs analysis again in a project session. Reopening an existing project loads its saved analysis directly, including function names, comments, types and breakpoints. ADI stores its display annotations in the same project. Subsequent edits automatically update the open project.

If you edit a struct in radare2, reopen the project in ADI to pick up the new layout. ADI preserves breakpoint commands and conditions in the project file without running them. Removing a breakpoint also removes its saved actions.

To save a separate `.adi` database, choose **File → Save ADI Database As** (**⇧⌘S**) on macOS. On Linux and Windows, use **Ctrl+S** and change the extension to `.adi`. This format keeps ADI annotations and reruns analysis when opened.

## Choose a decompiler

Open a binary and press **F5**. On first use, ADI selects r2ghidra if installed. Otherwise it uses radare2’s built-in `pdc`. Click the decompiler name at the bottom right to switch in place. On macOS you can also use **Options → Decompiler**.

The menu includes decompilers that radare2 reports, such as **r2ghidra** (`pdg`), **r2dec** (`pdd`), **r2dq** (`pdq`) and **r2zword** (`pdw`). Reopen the file after installing a plugin. [Kuna](../BUILDING.md#optional-kuna-decompiler) runs separately on the local binary. ADI remembers your choice. If the preferred decompiler is missing or a conventional radare2 plugin returns no code, ADI falls back to `pdc` without changing that preference.

For AI pseudocode, select **r2ai (-d)** or **decai (-d)**, [enable AI](#chat-with-r2ai) and click **Decompile function**. ADI only sends the function on request. Browsing functions or restoring a saved layout won’t submit anything. **Regenerate** requests another result. Both plugins produce read-only text. r2ai uses your chat settings and runs asynchronously. decai uses its own `~/.config/r2ai/decai.txt` settings and occupies the radare2 session until the command returns.

For editing, select **r2ghidra** or **Kuna**. In either one, click an argument or local in its declaration or in the function body. Press **N** to rename it, **Y** to set its C type or **X** to see its uses. Clear the name to restore the original. Choose **Use inferred type** to remove a type assignment.

For example, in Kuna's WordCount `_main`, set the second argument to `char **` and name it `argv`. Kuna may combine two locals into `char *v1`. Click `v1` and press **N** to name it `inputText`. ADI updates its declaration and every use. In `count_char`, assign [WordStats](#work-with-types) as `WordStats *` to the first argument and press **X** on `digitCount` to find [reads and writes](#find-variable-and-member-references) across functions.

ADI saves local names and type assignments separately for each decompiler in the analysis database. Function names, [function prototypes](#edit-a-function-prototype) and Local Types are shared. If Kuna declines a type or a change would split a local with saved edits, ADI keeps the previous assignments. Clear the affected local's edits before changing the type that produced it.

## Chat with r2ai

1. Install the radare2 plugin with `r2pm -Uci r2ai` and reopen the binary. Use a version whose `r2ai -s?` lists `-sj` and `-sc`. For the independent decai decompiler, install `r2pm -Uci decai`.
2. Click the **r2ai** toolbar button or use **View → r2ai Chat** (**⇧⌘L**) on macOS. Choose **Enable AI for this file** only for trusted inputs. ADI needs a radare2 session without `-S` to run agents and contact providers. It replays your analysis edits when switching sessions and keeps the binary read-only. Closing the file ends access.
3. Open **Settings** to choose a provider, model and optional API base URL. On macOS or Linux, choose **acp** and enter an agent command such as `pmai --acp` or `codex-acp`. Install and sign in to the agent separately. It runs with your permissions. Connection changes apply to new chats and r2ai decompilation for the open file.
4. Leave **API key** blank to use the provider’s existing key. Entering a key replaces its entry in r2ai’s shared plaintext file `~/.config/r2ai/apikeys.txt`. A provider environment variable such as `OPENAI_API_KEY` takes priority.

Each message includes the current address, function name if available, and architecture. **Attach function** includes the selected function’s code with the first question. **Tools** lets the model request read-only queries against your live session. Review the command and address, then choose **Allow once** to send the result to the provider or **Decline**. ADI accepts queries such as `afi`, `pd 16` and `pdf @ 0x1000`. It blocks command chains, writes and shell commands.

Use **+** to run another chat while a reply or tool approval is pending. Tabs keep separate drafts, provider connections and conversation history. Click a message address to return to it. **Stop** interrupts the current request. Closing a tab releases its agent session. Hiding the pane keeps chats running until you close the file. ADI keeps chat history in memory.

## Arrange the desktop

### Linux and Windows

Follow the [Linux](../BUILDING.md#build-the-linux-app) or [Windows](../BUILDING.md#build-the-windows-app) build instructions to open WordCount. Press **F5** for pseudocode, then drag its tab to the upper right. Drag **Hex View-1** to the lower right. Selecting a function now updates all three views.

- Drag an analysis tab or the **Functions** or **Output** header. Drop on a highlighted upper or lower side, or along the bottom. Drag the dividers to resize the splits. Panes in the same group share a tab strip.
- Click **Float** or drop a pane in the middle of the workspace to detach it. Move the window by its system title bar. Drag the inner header back onto a highlighted area to dock there, or click **Dock** to return to the previous group. Right-click a title for all docking destinations.
- **Ctrl+F** focuses the function filter. **Ctrl+L** focuses the r2 console. The toolbar’s **Output** button hides or reveals the console.

Press **Esc** to return from the filter or console to the code. **Space** switches between graph and text. **Tab** switches between disassembly and pseudocode. Click an operand or name before pressing **X** for references, **N** to rename or **Y** to set its type. Use **Ctrl+I** to enter a C declaration.

#### Remember a desktop

ADI automatically remembers your last layout. Leave detached windows open when you quit with **Ctrl+Q** or close the main window. The next time you open a binary, ADI reopens those windows and restores their sizes, tab order, active tabs, split sizes, Output visibility, graph or text mode, and zoom. Closing an individual detached window docks its pane.

Use the **Desktop** menu at the right end of the toolbar to keep a preferred arrangement.

- **Save Desktop** makes the current layout your startup layout. Later changes are temporary until you save again.
- **Restore Saved Desktop** brings the saved layout back immediately, keeping your current address.
- **Restore Default Desktop** clears the saved arrangement, docks all panes, resets the splits and resumes automatic saving.

Desktop settings apply across binaries. On Windows they live in `%LOCALAPPDATA%\ADI\desktop.json`. On Linux they live in `$XDG_CONFIG_HOME/ADI/desktop.json`, usually `~/.config/ADI/desktop.json`. On Wayland the compositor may choose window positions.

### macOS

In **ADI View-A**, press **F5** on a function, then **⇧⌘D** to float **Pseudocode-A**. You can keep the graph in the main window and move the C listing to another display. Select a different function to follow it in both views. The hex view shares the same selection down to the individual byte.

- Drag an editor tab or pane title to a highlighted edge. Each side has an upper and lower group. The bottom spans the window. Drop an editor over the top middle to put it back on the main tab bar. Drop in the middle or outside the workspace to float.
- Right-click the title or tab for **Dock to**. Drag the internal pane header when docking a floating window. The macOS title bar moves the window normally.
- Double-click a pane header or use the overlapping windows button to float or redock. The red macOS close button returns a floating pane to its previous group. The small × in the pane header hides it.
- Drag the dividers to resize groups. **Window → Save Desktop** saves the tabs, placements, pane sizes, debugger panes and display options for future sessions. **Restore Default Desktop** clears that saved layout. Floating window frames use macOS window autosave.

## Select bytes in Hex View

Drag through the hex digits or ASCII characters to select bytes across rows within the loaded page. Both columns highlight the same range. Click once to return to a single byte.

Press **⌘C** on macOS or **Ctrl+C** on Linux and Windows to copy the selection as space-separated hex bytes. On macOS, **Shift-click** or use **Shift** with the arrow keys to extend the selection. Right-click for **Copy selection as ASCII**. Nonprintable bytes appear as dots.

## Work with types

The following walkthroughs use the macOS menus, shortcuts and ARM64 sample. For the Qt desktop, see [Linux and Windows](#linux-and-windows).

Open **Local Types** with **⇧F1**. Press **⌃I** to add a type and **⌃E** to edit the selected local type or duplicate a supported library declaration. The **Struct** and **Enum** tabs let you add, reorder and remove members. Use **Create union** for overlapping fields or **Count** for fixed arrays. A structure with a specified byte size and no members becomes a byte array field. Switch to **Declaration** to inspect the generated C or paste a definition.

Choose **Edit → Parse Declarations** to add several types together. For example, try these declarations in the sample database.

~~~c
typedef unsigned int Counter;
struct WordStats {
    Counter words;
    Counter letters;
    Counter digitCount;
};
enum OutputStyle { Summary = 0, Detailed = 1 };
~~~

The member editor previews natural C alignment, field offsets, padding and sizes. Its row menus can insert members, duplicate a field or add explicit padding. The Local Types detail pane shows radare2’s saved layout. Array and nested structure offsets and trailing padding can differ from the preview.

### Apply a struct in pseudocode

1. In WordCount, go to **count_char** and press **F5**. Click `totals` in `totals->digits` and press **Y**. You can also right-click a variable and choose **Set struct type**.
2. Choose **WordStats** from the example above, or use **New struct…** to build a type without leaving the decompiler. **Edit…** changes a local definition. **Duplicate…** creates a local copy of a library or debug type. Saving a definition adds it to Local Types.
3. Choose **Pointer \*** for `totals`, then **Apply**. ADI updates the prototype and decompiles the function again. Rename a field in WordStats to see the changed member access. The **Apply to** menu also offers the return value and stack locals with known storage.

**Y** also works on register temporaries such as `iVar1`. Choose **Use inferred type** to remove the assignment. ADI identifies a temporary by its function, storage and defining instructions. If the plugin only exposes text tokens, the assignment requires matching decompiler output on reopen. Ambiguous matches are skipped and reported. A type still assigned to a temporary must be reset or replaced before the definition can be deleted.

For compatible types the private plugin runs Ghidra’s analysis again with the selected local type. Pointers keep the recovered register width. If the decompiler cannot propagate the full assignment, for example when a struct exceeds the recovered width, **Display type only** identifies the affected declaration. In that case expressions retain their inferred semantics.

### Edit a function prototype

In WordCount’s `_count_char`, click `_is_digit` in Kuna or `sym._is_digit` in r2ghidra. Press **Y**, check the selected function and change its declaration to `bool _is_digit(unsigned char value);`. Keep the function name shown in the editor. Confirm to reanalyze the call and stay in the caller.

ADI saves the prototype by function address. Both decompilers use it for the definition and resolved calls, including after a rename or a database reopen. Click the function name in its own declaration to edit it there. In Kuna, the editor includes earlier argument edits, and the new parameter list replaces those overrides. A call with no resolved target cannot change the enclosing function’s prototype.

### Rename an argument or local

In pseudocode, click an argument in the signature or any use in the body. Press **N**, type `stats` and press **Return**. For example, `arg1->digitCount` becomes `stats->digitCount`. The new name also appears in the function signature, **X** references and **Y** type picker. Right-clicking the variable offers the same rename action. Clear the name and press **Return** to restore the inferred name.

Each name is local to one function and saved with the analysis database. ADI matches arguments by position, stack locals by slot and register temporaries by their decompiler identity. When only text annotations are available, a temporary requires the same decompiler output on reopen. These are ADI display names. The input file and raw radare2 symbols stay unchanged.

### Name and type a stack variable in ADI View

In graph or linear view, click `var_10h` in an operand and press **N**. You can also select the variable in the graph’s frame list. Enter a unique name such as `savedFrame` and press **Return**. Press **X** on the new name to see its uses. Clear the name and press **Return** to restore the original.

ADI updates radare2’s in-memory stack frame and saves the function, base register, offset and names with the database. Other functions keep their own names. The decompiler can reuse a frame name when it recognizes the same slot. For a separately recovered local, use **N** in pseudocode.

Click a stack operand or its graph declaration and press **Y**. Check the name and location in **Apply to**, select a struct or union, and choose **Value**, **Pointer \*** or **Pointer \*\***. You can create or edit a definition in the same sheet. **Apply** updates the graph, linear listing and pseudocode. The assignment follows the slot through renames and reopens. Press **Y** again and choose **Use inferred type** to clear it.

In the ARM64 WordCount example, try `totals` in `count_words` (often `var_28h` without debug symbols). The picker shows which decompiler local shares its storage. Ghidra can use the assigned type to recover member accesses. If the type overlaps protected slots or cannot propagate, **Display type only** marks the declaration. In `main`, `var_10h` holds the saved frame and link registers. With no corresponding C local, ADI records the type in a **Stack frame** comment in pseudocode.

### Read struct fields in ADI View

Select `var_28h`, press **Y**, and apply `WordStats` as a **Value**. If `digitCount` is eight bytes into the struct, the load and store at `[SP, 0x30]` now show `[var_28h.digitCount]` in the graph and linear listing. This works even when radare2 gave the field its own name, such as `var_30h`. With the bundled sample’s debug symbols, look for `[totals.digits]`.

Click `var_28h` to edit the stack variable. Click `digitCount` to edit the field across all functions. For either selection, **N** renames it, **Y** changes its type and **X** lists references.

ADI labels direct ARM64 loads and stores and size-qualified x86 stack accesses at known field offsets. A stack slot holding a pointer still displays its own name. Padding, indexed accesses, register pairs, ambiguous fields and copies spanning multiple members keep their original operands.

### Type an ARM64 register in ADI View

In the graph or text listing for WordCount’s `count_char`, click `X9` in a load or store and press **Y**. Check the instruction address and the variable under **Apply to**. Choose **WordStats** and **Pointer \***, then click **Apply**. Press **F5** to see the updated argument and field accesses. ADI saves the variable type in the database.

ADI follows the value at the selected instruction. Reusing that register for a different variable leaves the other variable’s type alone. If ADI cannot identify one variable, choose a different instruction or use **Y** on the variable in pseudocode.

### Read fields through ARM64 registers

In pseudocode, click `arg1` in `count_char`, press **Y**, select `WordStats` and choose **Pointer \***. In ADI View, a direct load through `X0` now reads `LDR W8, [X0,#WordStats.digitCount]`. WordCount saves that argument across a call and reloads it into `X9`, so the field appears as `[X9,#WordStats.digitCount]` there. In the bundled sample, look for `[X9,#Counts.digits]`.

In the graph or text listing, click `WordStats.digitCount` and press **N** to rename the field, **Y** to [change its type](#change-a-field-type) or **X** to see its reads and writes. You can press **Y** immediately after renaming. Clicking `X9` selects the register separately.

ADI uses r2ghidra’s instruction address for each pointer access, checks the layout, width and access direction, and keeps the raw operand whenever it cannot verify a match.

### Rename a field or called function

In Kuna or r2ghidra, click `digitCount` in `stats->digitCount` and press **N**. Check the owning type in the dialog, for example `WordStats.digitCount`, then enter a new name and press **Return**. ADI updates the struct or union definition and all typed uses across functions in both decompilers. Press **X** on the renamed field to see its reads and writes. Fields with the same name on unrelated types stay unchanged.

Clicking `stats` instead renames only the variable in the current function. You can also select a member under **Local Types** and press **N**. If a field still appears as a raw offset, use **Y** to assign the struct or pointer type first.

ADI saves local declarations and imported field name changes in the analysis database. For an imported layout, ADI verifies the original field, position and type information before restoring a rename. The original executable and its debug files stay unchanged.

In a call like `sym._is_digit(c)`, click the function name and press **N** to rename the called function or **X** to see its callers. Clicking the name in the function declaration targets the function you are viewing. If ADI can’t resolve a call, it leaves Rename disabled.

### Change a field type

In **Local Types**, select `WordStats`, click the `digitCount` row in the member list and press **Y**. The dialog shows `WordStats.digitCount` and its current C type. Enter just the new type, such as `int`, `float`, `char *` or `char[16]`, then press **Return**. You can do this without opening a function.

The same shortcut works in ADI View on `WordStats.digitCount` or the `digitCount` part of `var_28h.digitCount`. In r2ghidra or Kuna pseudocode, click `digitCount` in `stats->digitCount` or `stats.digitCount` and press **Y**. Clicking `stats` and pressing **Y** edits the variable in this function instead.

ADI updates **Local Types**, refreshes any open disassembly and pseudocode panes, and rebuilds **X** references on demand. Both decompilers use the updated definition across functions. The analysis database keeps the change across sessions. Unrelated structs with a field of the same name keep their own types.

Changing a local field’s size can move later fields. The instructions still access the original offsets, so some expressions may show casts or raw offsets. Imported debug layouts keep their original field sizes and offsets. To undo a type change, press **Y** on the field and enter its previous type.

### Find variable and member references

Click a variable in pseudocode and press **X**. The list includes the declaration and individual occurrences in that function, with the selected token highlighted in context. Access labels describe the displayed C expression. Use **Return** or double-click a row to select that occurrence in pseudocode. The disassembly and symbol tables continue to show address cross-references.

In `arg1->digitCount`, press **X** on `digitCount` to find uses of that member across all analyzed functions. The results show the owning type, function, line, address and access kind. **Reads** and **Writes** both include read/write operations. **All** also includes address-taking. Two uses on the same line are separate jump targets. Pressing **X** on `arg1` still lists that variable's references within the current function.

You can also start in **Local Types**. Select a struct or union, click a member in its layout, then press **X**. If your selected decompiler lacks field information, ADI uses r2ghidra or Kuna for the search. Jumping to a result shows that decompiler’s pseudocode and keeps your saved preference for the next session.

The first lookup decompiles functions as needed. Jump to a result or cancel at any time. Subsequent searches reuse the index until you switch decompilers, edit the analysis or change files. Results include accesses that the selected decompiler can associate with a named type and member. Identical field names on unrelated types stay separate. For untyped pointers that still show raw offsets, assign the struct with **Y** in those functions and repeat the search.

The parser accepts a subset of C with named types, pointers, fixed arrays and nonnegative 32-bit enum values. Define nested types separately. Preprocessor directives, function pointers, bitfields, explicit packing and C++ declarations are outside this subset. Local type dependencies are checked before applying changes.

## Debug a local executable

Use Xcode with an instruction-breakpoint capable LLDB adapter. Check availability with `xcrun --find lldb-dap`. Only start programs you trust. The launched program runs with your user permissions and can affect your files.

1. Choose **Sample**, press **F9** and review the application path, arguments and working directory. To pass a single string containing spaces, enter `"count 123"` in Parameters. Quotes group arguments without invoking a shell.
2. Click **Start** to stop at the analyzed entry point. The yellow arrow follows the current instruction. Registers and stack frames open beside the code. Use the tabs below those panels for locals, threads and breakpoints. The debugger drop-down can reopen hidden panels.
3. Select **analyze_text** in Functions and press **F4** to run there once. **F2** creates or removes a persistent breakpoint. Select a stack frame to inspect its registers and local variables. Addresses in the main image map back to the static listing even when the load address changes.
4. Press **F9** again to continue. WordCount prints its result in Output. **⌘F2** terminates a session early.

| Key | Debug action |
| --- | --- |
| F2, ⌥⌘B | Toggle a breakpoint, open Breakpoints |
| F4 | Run to cursor from a pause |
| F7, F8, ⌃F7 | Step into, step over, run until return |
| F9, F12, ⌘F2 | Start or continue, pause, terminate |

## Navigation

| Key | Action |
| --- | --- |
| Space | Switch between graph and linear disassembly |
| F5 | Decompile the current function, using Fn if required by your keyboard |
| Tab | Switch between pseudocode and disassembly |
| Enter or double-click | Follow a reference |
| Esc, ⌘] | Jump back, jump forward |
| G | Go to a function, symbol, section or hex address. Relative hex offsets such as +10 work too |
| X | List references to the selected operand, struct field, variable or address |
| N | Rename the selected field, local, stack variable, argument, string label, call target or current function |
| Y | Set the type of a struct field, variable or ARM64 register value, or edit a function prototype |
| ; | Add or remove a comment |
| ⇧F, ⇧S | Filter functions, open strings |
| ⌘F, ⌘G, ⇧⌘G | Find in the current view, next, previous |
| ⌘+, ⌘−, ⌘0 | Zoom in, zoom out, fit graph or reset font |
| ⌘L | Focus the r2 command line |
| ⌘S | Save a radare2 project (`.rprj`) |
| ⇧⌘S | Save an ADI database (`.adi`) |
| ⌘/ | Show the keyboard reference |

In **ADI View-A**, press **Space** to switch from the graph to the linear listing. Scroll up or down through neighboring functions in the same mapped section. ADI loads more instructions as you scroll and keeps your selection and jump history intact. Click an instruction to select it and synchronize the other views.

Pan by dragging the graph or the rectangle in Graph overview. Pinch or use Command-scroll to zoom. The small controls on a block change its color, edit a comment or collapse its instructions. These layout changes last for the current graph view.

In the graph or linear listing, click an operand to highlight matches. Press **X** on a string label, quoted string, call target or branch destination to see incoming references to that address. On a register, stack variable or constant, **X** lists matching instructions in the loaded part of the current function. These matches use the displayed operand spelling. Click the mnemonic or whitespace on a row to get references to the instruction itself.

On ARM64, WordCount shows `ADRL X1, aHelp ; "--help"` above the call to `_strcmp`. Click `aHelp` or `"--help"` and press **X** to see references to the string. Press **Return** to jump to a use. Double-click the instruction to see the string bytes, then press **Esc** to return. Use **⌘F** to find the text or label in the listing. Generated names also appear in Strings and Names and work with **G** and the command line (`s aHelp`).

To rename a string, click `aHelp` or its quoted literal in either disassembly view, press **N**, enter a label such as `helpOption` and press **Return**. The label follows that address in disassembly, cross-references, Strings, Names, Jump and `s helpOption`. The literal and binary stay unchanged. **N** also works on string rows in Strings and Names. Clear the field to restore the generated label. ADI saves labels with the analysis database.

**Options → Combine ARM64 ADRP + ADD into ADRL** controls folding of adjacent, same-register address loads. A separately targeted ADD stays visible. The combined row keeps both words, comments and breakpoint locations. LLDB still steps one machine instruction at a time. Turn folding off to edit each word separately.

Open **View → Open Subviews** for Names, Strings, Segments and closed tabs. A double-click on a symbol or string follows it to disassembly or hex. The navigation band skips unmapped gaps. Click or drag to the address shown in the preview, including inside a function. Data opens in Hex View. If Hex View is active, it stays active for code too.

The Output command line accepts a subset of read-only r2 queries. Type ? for the list. Queries run at the selected address. The commands pd and px accept a decimal count from 1 through 4096. The s command accepts a name or hex address. Up and Down recall commands.

## Storage and limits

- ADI opens binaries read-only. It automatically saves names, comments, types and breakpoints in `~/Library/Application Support/ADI/Databases`. When you open or save a project or database, further edits go to that file.
- An `.adi` database contains JSON annotations and the original binary’s path, size and modification time. Keep the binary in place. ADI checks the file identity before it reruns analysis and restores annotations.
- **Upgrading from R2IDA** — ADI copies your preferences once. If a binary has no ADI database, ADI looks for matching edits in `~/Library/Application Support/R2IDA/Databases`. You can also open a saved `.r2ida` file directly. Use [Save ADI Database As](#save-and-open-radare2-projects) to keep a separate `.adi` copy.
- radare2 selects the architecture and recovers functions, stack variables and types. Line mapping depends on the addresses supplied by the selected decompiler.
- Graphs above 1,000 blocks or 5,000 instructions fall back to linear disassembly. The linear listing keeps a window of instructions in memory as you scroll. Hex pages cover up to 2 KiB. Find operates on the loaded view or filters the active table.
- This version supports one active binary and one view of each kind. Docking uses fixed groups. The debugger launches local Mach-O executables supported by this Mac and its LLDB. Attaching to an existing process, remote debugging and disassembly of loaded system libraries are outside its scope.
- IDA databases, IDAPython, Lumina, and IDA plug-ins are unsupported.
