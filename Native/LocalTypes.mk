# SPDX-License-Identifier: LGPL-3.0-only
# Run from the built r2ghidra src directory using its flags and object list.
# Keep ADI paths in quoted recipes so make never splits directory names.
ifndef ADI_ROOT
$(error Run make native-types from the ADI project root)
endif
ADI_NATIVE := $(ADI_ROOT)/Native
ADI_PLUGIN_DIR := $(ADI_ROOT)/.build/NativePlugins
ADI_WORK := $(ADI_ROOT)/.build/Native
ADI_NOTICES := $(ADI_ROOT)/.build/NativeLicenses
ADI_PLUGIN := $(ADI_PLUGIN_DIR)/core_ghidra.dylib
ADI_OBJECTS := $(filter-out CodeXMLParse.o SleighAsm.o,$(R2GHIDRA_OBJS)) $(GHIDRA_OBJS) anal_ghidra.o core_ghidra_plugin.o anal_ghidra_plugin.o

# Keep r2ghidra's runtime SLEIGH discovery without its build-user fallback.
ADI_CXXFLAGS := $(filter-out -DR2GHIDRA_SLEIGHHOME_DEFAULT=%,$(CXXFLAGS)) \
	-I"$(ADI_NATIVE)" -ffile-prefix-map="$(ADI_ROOT)"=.

# The selected checkout (and ABI) can change between builds. Recompile the
# three private objects and relink without ever rebuilding upstream targets.
.PHONY: adi
adi:
	@for file in ../config.mk ../subprojects/zlib/libz.a $(ADI_OBJECTS); do \
		test -f "$$file" || { echo "Missing $$file. Rebuild r2ghidra before running make native-types." >&2; exit 1; }; \
	done
	@mkdir -p "$(ADI_WORK)" "$(ADI_PLUGIN_DIR)" "$(ADI_NOTICES)"
	python3 "$(ADI_NATIVE)/generate.py" core_ghidra.cpp "$(ADI_WORK)/core_ghidra.cpp"
	python3 "$(ADI_NATIVE)/generate.py" CodeXMLParse.cpp "$(ADI_WORK)/CodeXMLParse.cpp"
	$(CXX) $(ADI_CXXFLAGS) -c "$(ADI_WORK)/core_ghidra.cpp" -o "$(ADI_WORK)/core_ghidra.o"
	$(CXX) $(ADI_CXXFLAGS) -c "$(ADI_WORK)/CodeXMLParse.cpp" -o "$(ADI_WORK)/CodeXMLParse.o"
	$(CXX) $(ADI_CXXFLAGS) -c SleighAsm.cpp -o "$(ADI_WORK)/SleighAsm.o"
	@$(CXX) -shared -Wl,-install_name,@rpath/core_ghidra.dylib -o "$(ADI_PLUGIN)" $(ADI_OBJECTS) "$(ADI_WORK)/core_ghidra.o" \
		"$(ADI_WORK)/CodeXMLParse.o" "$(ADI_WORK)/SleighAsm.o" \
		$(R2_LDFLAGS) $(ZLIB_LDFLAGS) $(LDFLAGS) $(ADI_CXXFLAGS)
	codesign --force --sign - "$(ADI_PLUGIN)"
	@cp ../COPYING ../LESSER.md ../LICENSE.md "$(ADI_NATIVE)/README.md" "$(ADI_NOTICES)/"
	@cp ../subprojects/ghidra-native/LICENSE "$(ADI_NOTICES)/ghidra-native.txt"
	@cp ../subprojects/zlib/LICENSE "$(ADI_NOTICES)/zlib.txt"
