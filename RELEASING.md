# Releasing ADI on macOS

## Choose the package

For the first public build, use the external backend. Users install radare2 and r2ghidra, and the download contains ADI and its WordCount example. This is the simplest way to support different radare2 installation prefixes. Choose the enhanced build if native register retyping is essential, and complete the portability work below before distributing that build.

| Package | Backend supplied by the user | What changes |
| --- | --- | --- |
| External, `NATIVE_TYPES=0` | `r2` plus r2ghidra and its SLEIGH processor files for decompilation | Member X uses stock JSON and XML. Register-only type overrides persist as display declarations when the plugin cannot propagate them. |
| Enhanced, `NATIVE_TYPES=1` | The current build still needs a compatible `r2`, shared libraries and SLEIGH processor files | The app adds a custom r2ghidra plugin for native temporary typing and direct field metadata. |

Both builds run an external `r2` process and communicate over stdin/stdout using NUL-delimited r2pipe messages. The Swift executable links Apple system libraries. See [Engine.swift](Sources/ADI/Engine.swift) and [the private plugin build](Native/LocalTypes.mk). Debugging separately uses `xcrun lldb-dap` from Xcode. Neither IDA nor the Ghidra desktop application is needed.

## Build a fresh external package

Follow [BUILDING.md](BUILDING.md) to install the tools and backend. Run the commands below from the project root. The Swift app targets macOS 14 and builds for the host architecture. Test the oldest supported OS and compatible backend versions before advertising support.

Edit [ADI.icon](App/ADI.icon) in Icon Composer. The build compiles its vector layers into `Assets.car` and generates `ADI.icns` for older systems. [ADI.png](App/ADI.png) is the README preview.

Use a new directory each time to avoid including stale plugins, old branding or local analysis files. Package only the new bundle.

```sh
set -e
mkdir -p dist
stage=$(mktemp -d dist/stage.XXXXXX)
app="$stage/ADI.app"
ADI_TEST_DEBUGGER=1 make test NATIVE_TYPES=0
make app NATIVE_TYPES=0 APP="$app"
test ! -e "$app/Contents/PlugIns/core_ghidra.dylib"

codesign --verify --deep --strict --verbose=2 "$app"
otool -L "$app/Contents/MacOS/ADI"
find "$app" -type f
```

The release build strips local Swift debug paths before signing the app and preserves the WordCount example’s debug symbols. The strip warning about invalidating the initial signature is expected. The LLDB test launches only the test fixture. Use `make test NATIVE_TYPES=0` to skip that opt-in test.

## Sign and notarize for direct download

Use the same shell as above. Pick the bundle ID and version in [Info.plist](App/Info.plist) before building. Set `SIGN_ID` to the exact Developer ID Application identity from `security find-identity -v -p codesigning`. Sign executable components inside out, including WordCount. Use the hardened runtime and a secure timestamp. These commands are for the external package. See [Apple’s signing guide](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac) and [notarization requirements](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

```sh
codesign --force --timestamp --options runtime --sign "${SIGN_ID:?Set SIGN_ID}" "$app/Contents/Resources/WordCount"
codesign --force --timestamp --options runtime --sign "$SIGN_ID" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
ditto -c -k --keepParent "$app" "$stage/submission.zip"
```

The next step sends the ZIP to Apple. Configure the Keychain profile once with `xcrun notarytool store-credentials ADI-notary`. Use [Apple’s notarytool workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) to check the result.

```sh
xcrun notarytool submit "$stage/submission.zip" --keychain-profile ADI-notary --wait
```

Continue only after the status is **Accepted**. Staple the ticket to the app and create a fresh archive for download.

```sh
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict --verbose=2 "$app"
spctl --assess --type execute --verbose=4 "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
arch=$(lipo -archs "$app/Contents/MacOS/ADI")
zip="$stage/ADI-$version-$arch-external.zip"
ditto -c -k --keepParent "$app" "$zip"
shasum -a 256 "$zip"
```

Test a downloaded copy on another Mac or clean VM. Launch ADI from Finder, check the icon and window title, open Sample, try graph view and F5, verify X on a typed field across functions, then save and reopen an `.adi` database. Test an upgrade separately with a copy of an older `.r2ida` database and its original binary. Test debugging with a local program built for debugging. Developer ID signing can affect debugger attachment. Publish the final ZIP, checksum, tested configurations, and installation notes only after these checks.

## Installation notes for external builds

Install [radare2](https://github.com/radareorg/radare2#installation) and [r2ghidra](https://github.com/radareorg/r2ghidra#installing) for that same installation. See [runtime discovery](BUILDING.md#run-it) for custom installation paths.

```sh
r2 -v
r2pm -U
r2pm -ci r2ghidra
```

After updating radare2, rebuild the plugin if the ABI changes. Debugging needs an Xcode installation for which `xcrun --find lldb-dap` succeeds.

## Enhanced build and redistribution

The enhanced bundle is intended for local development. Its plugin inherits the architecture, library dependencies and deployment target of the r2ghidra build. The destination machine also needs matching radare2 libraries and SLEIGH data.

For a full-featured release, build the plugin against each supported backend or ship a matched, relocatable backend. Pin the radare2, r2ghidra, ghidra-native, zlib and processor-data revisions. Build for a consistent minimum OS and architecture. Check each executable and dylib with `otool -L` and `xcrun vtool -show-build`. Include the full runtime library and data dependencies if bundling the backend, and make the launcher select that runtime and its SLEIGH directory explicitly. Sign nested components before the app. Test without the development checkout or a preinstalled backend.

The [native build notes](Native/README.md) identify our changes. [r2ghidra is LGPL-3.0-only](https://github.com/radareorg/r2ghidra/blob/master/LICENSE.md). If distributing the modified binary online, provide the exact corresponding source and build scripts alongside the download at no additional charge, including required dependency sources, changes and notices. Keep the GPL and LGPL texts and applicable Apache and zlib notices. Review [LGPLv3](https://github.com/radareorg/r2ghidra/blob/master/LESSER.md) and [GPLv3 section 6](https://github.com/radareorg/r2ghidra/blob/master/COPYING) for the chosen distribution method. Check [radare2’s component licensing](https://github.com/radareorg/radare2/blob/master/COPYING.md) separately if shipping its binaries.

For a source release, choose the Swift app’s license explicitly. Preserve the separate notices for the native extension. Archive the intended source files, examples, tests and build instructions from a reviewed revision. Exclude local build products, private databases and user files.
