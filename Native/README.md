# ADI local decompiler extension

The [standard build](../BUILDING.md) uses the installed r2ghidra plugin. For native type propagation on register temporaries and direct field metadata, build the optional plugin with the same radare2 and r2ghidra versions you use at runtime.

You need `r2` and Python 3 on your PATH, installed SLEIGH processor files and a configured, built r2ghidra source tree that still has its object files. ADI looks under `$(r2pm -H R2PM_GITDIR)/r2ghidra/src`. To use a separate checkout, set `R2GHIDRA_SRC` to its `src` directory. Run these commands from the ADI project root.

```sh
make test NATIVE_TYPES=1
make app NATIVE_TYPES=1
```

Run `make native-types` to build just the plugin. Each invocation regenerates `core_ghidra.cpp` and `CodeXMLParse.cpp` in `.build/Native` and compiles `SleighAsm.cpp` with runtime processor discovery, omitting the build user's SLEIGH path. The linker reuses the remaining r2ghidra object files. ADI writes `.build/NativePlugins/core_ghidra.dylib` and stages license notices in `.build/NativeLicenses`. The installed plugin and its sources stay intact.

If the generator reports an unsupported revision, use the tested r2ghidra revision below with a compatible radare2 build or run `make app` for the standard bundle. The enhanced plugin still requires matching radare2 shared libraries on the destination Mac.

## Changes dated 2026-12-15

ADI keeps the original R2IDA configuration and JSON keys for compatibility. The enhanced test target sets `ADI_TEST_NATIVE=1` to check that the plugin propagates types during decompilation.

ADI adds a per-request second decompilation pass to the JSON output. After validating an assignment against the original function's XML, ADI passes a temporary name, type name, pointer depth and const flag in `r2ghidra.r2ida`. The private plugin applies type and name locks to the corresponding local Ghidra symbol, preserving its register use points. A merged variable can cover several definitions. The plugin adds mappings only for explicit instances of the selected variable at the same register address and width.

`r2ida_typed` in the resulting JSON lists the names that Ghidra linked to the requested types in the second pass. Consumers should discard this pass if the list omits any requested name. Overlapping storage, unmatched dynamic hashes and incompatible value widths can prevent native type propagation. A 32-bit register can retain its recovered width when reinterpreted as a pointer on a 64-bit target. Ghidra's type parser can omit C qualifiers when printing the result.

The JSON output also includes `r2ida_fields`. Each field token records its immediate parent type (`owner`), member `name`, byte `offset` (−1 if unknown), and UTF-8 byte range [`start`, `end`) in the untrimmed `code` string. The markup parser captures these ranges as it renders the text. If a token has a corresponding operation, `address` records its instruction address. When a field address leads to a single load or store, the plugin reports that instruction and the corresponding `access` of `read` or `write`. Other expressions, including address-taking, leave `access` for the client to classify.

## Credits and licenses

ADI's private plugin modifications are under LGPL-3.0-only, the license of r2ghidra. The build was tested with r2ghidra 6.2.6, revision `1cfd5a7`, by thestr4ng3r, pancake and contributors. Ghidra's native decompiler provides symbol remapping and type propagation under Apache-2.0. The sequence follows Ghidra's `IfcRetype` implementation. The plugin also links zlib. Their license texts are copied from the local source tree when this target runs.
