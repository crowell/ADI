CONFIG ?= release
APP ?= dist/ADI.app
CONTENTS := $(APP)/Contents
ICON_DIR := .build/AppIcon
# The standard bundle only needs Xcode. Resolve r2pm's source tree on demand.
NATIVE_TYPES ?= 0
NATIVE_NOTICES := COPYING LESSER.md LICENSE.md README.md ghidra-native.txt zlib.txt
R2GHIDRA_SRC ?= $(shell r2pm -H R2PM_GITDIR 2>/dev/null || printf '%s' "$$HOME/.local/share/radare2/r2pm/git")/r2ghidra/src

.DEFAULT_GOAL := app
.PHONY: app run test native-types
ifeq ($(NATIVE_TYPES),1)
app test: native-types
else ifneq ($(NATIVE_TYPES),0)
$(error NATIVE_TYPES must be 0 or 1)
endif

native-types:
	@command -v r2 >/dev/null && command -v python3 >/dev/null || \
		{ echo "The optional native plugin requires r2 and python3 on PATH." >&2; exit 1; }
	@test -f "$(R2GHIDRA_SRC)/Makefile" && test -f "$(R2GHIDRA_SRC)/core_ghidra.dylib" || \
		{ echo "Set R2GHIDRA_SRC to the src directory of a built r2ghidra checkout. See Native/README.md." >&2; exit 1; }
	$(MAKE) -C "$(R2GHIDRA_SRC)" -f Makefile -f "$(CURDIR)/Native/LocalTypes.mk" ADI_ROOT="$(CURDIR)" adi

app: $(ICON_DIR)/ADI.icns .build/Examples/WordCount
	swift build -c $(CONFIG)
	mkdir -p "$(CONTENTS)/MacOS" "$(CONTENTS)/Resources"
	cp "$$(swift build -c $(CONFIG) --show-bin-path)/ADI" "$(CONTENTS)/MacOS/"
ifeq ($(CONFIG),release)
	xcrun strip -S "$(CONTENTS)/MacOS/ADI"
endif
	cp App/Info.plist "$(CONTENTS)/"
	cp $(ICON_DIR)/ADI.icns $(ICON_DIR)/Assets.car .build/Examples/WordCount "$(CONTENTS)/Resources/"
	ditto .build/Examples/WordCount.dSYM "$(CONTENTS)/Resources/WordCount.dSYM"
ifeq ($(NATIVE_TYPES),1)
	mkdir -p "$(CONTENTS)/PlugIns" "$(CONTENTS)/Resources/NativeLicenses"
	cp .build/NativePlugins/core_ghidra.dylib "$(CONTENTS)/PlugIns/"
	cp $(addprefix .build/NativeLicenses/,$(NATIVE_NOTICES)) "$(CONTENTS)/Resources/NativeLicenses/"
else
	# Switching modes in the same bundle must also switch decompilers.
	rm -f "$(CONTENTS)/PlugIns/core_ghidra.dylib"
	@for file in $(NATIVE_NOTICES); do \
		rm -f "$(CONTENTS)/Resources/NativeLicenses/$$file" || exit 1; \
	done
endif
	codesign --force --sign - "$(APP)"
	touch "$(APP)"

ifeq ($(wildcard .build/Examples/WordCount.dSYM/Contents/Resources/DWARF/WordCount),)
.PHONY: .build/Examples/WordCount
endif
.build/Examples/WordCount: Examples/WordCount.c Makefile
	mkdir -p "$(@D)"
	xcrun clang -mmacosx-version-min=14 -g -O0 -fdebug-prefix-map="$(CURDIR)"=. -fdebug-compilation-dir=. -o "$@" "$<"
	# Keep the dSYM beside the sample, drop the linker's temporary object path.
	xcrun strip -S "$@"
	codesign --force --sign - "$@"

# actool builds the layered catalog and the legacy icon together. macOS
# ships Make 3.81, so force a rebuild if the second output is missing.
ifeq ($(wildcard $(ICON_DIR)/Assets.car),)
.PHONY: $(ICON_DIR)/ADI.icns
endif
$(ICON_DIR)/ADI.icns: Makefile App/ADI.icon/icon.json App/ADI.icon/Assets $(wildcard App/ADI.icon/Assets/*)
	@xcrun --find actool >/dev/null || { echo "Select Xcode 26 or later to build the layered icon." >&2; exit 1; }
	mkdir -p $(ICON_DIR)
	xcrun actool --compile "$(abspath $(ICON_DIR))" --platform macosx --minimum-deployment-target 14.0 \
		--app-icon ADI --output-partial-info-plist "$(abspath $(ICON_DIR))/Info.plist" \
		--output-format human-readable-text "$(CURDIR)/App/ADI.icon"

run: app
	open "$(APP)"

test:
ifeq ($(NATIVE_TYPES),1)
	R2_LIBR_PLUGINS="$(CURDIR)/.build/NativePlugins" ADI_TEST_NATIVE=1 swift test
else
	swift test
endif
