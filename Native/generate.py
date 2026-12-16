# SPDX-License-Identifier: LGPL-3.0-only
"""Extend a private copy of r2ghidra's JSON emitter and markup parser."""

import sys
from pathlib import Path

source, output = map(Path, sys.argv[1:])
text = source.read_text(encoding="utf-8")


def replace(marker, replacement):
    global text
    if text.count(marker) != 1:
        raise SystemExit(f"Unsupported r2ghidra revision in {source.name} at {marker!r}. See Native/README.md.")
    text = text.replace(marker, replacement)


if source.name == "CodeXMLParse.cpp":
    replace('#include "CodeXMLParse.h"', '#include "FieldTokens.hh"')
    replace("struct ParseCodeXMLContext {", """struct ParseCodeXMLContext {
	ADI::Fields *fields = nullptr;""")
    replace("const size_t end = stream.tellp ();", """const size_t end = stream.tellp ();
	if (ctx->fields && (name == "field" || name == "bitfield")) {
		ADI::addField (*ctx->fields, node, start, end, op, name == "bitfield");
	}""")
    signature = "RCodeMeta *ParseCodeXML(ghidra::Funcdata *func, const char *xml, CodeOffsets offsets)"
    replace(signature + " {", signature + """ {
	return ParseCodeXML (func, xml, offsets, nullptr);
}

""" + signature[:-1] + ", ADI::Fields *fields) {")
    replace("ParseCodeXMLContext ctx (func, offsets);", """ParseCodeXMLContext ctx (func, offsets);
	ctx.fields = fields;""")
    output.write_text("// Modified for ADI, 2026-12-15. See Native/FieldTokens.hh.\n" + text, encoding="utf-8")
    sys.exit(0)

replace('#include "CodeXMLParse.h"', '#include "FieldTokens.hh"')
replace("static void Decompile(RCore *core,",
        '#include "LocalTypes.hh"\n\nstatic void Decompile(RCore *core,')
replace("arch.getCore()->sleepBegin ();\n\tauto action =",
        """const auto assignments = cfg_adi.GetString (core->config);
	std::set<std::string> applied;
	arch.getCore()->sleepBegin ();
	auto action =""")
replace("res = PerformWithSnapshot (*action, *func, capture);",
        """res = PerformWithSnapshot (*action, *func, capture);
		if (res >= 0 && mode == DecompileMode::JSON && !capture && !assignments.empty ()) {
			res = ADI::apply (arch, *func, *action, assignments, applied);
		}""")
replace("std::ostream &stream, const PcodeSnapshot *snapshot) {",
        "std::ostream &stream, const PcodeSnapshot *snapshot, const std::set<std::string> &applied, const ADI::Fields &fields) {")
replace('pj_ka (pj, "pcode_ops");', """pj_ka (pj, "r2ida_typed");
	for (const auto &name : applied) pj_s (pj, name.c_str ());
	pj_end (pj);
	ADI::printFields (pj, fields);
	pj_ka (pj, "pcode_ops");""")
replace("*out_code = ParseCodeXML (func, out_stream.str ().c_str (), offsets);",
        """ADI::Fields fields;
			*out_code = ParseCodeXML (func, out_stream.str ().c_str (), offsets,
				mode == DecompileMode::JSON ? &fields : nullptr);""")
replace("PrintCodeJSON (*func, *out_code, out_stream, capture);",
        "PrintCodeJSON (*func, *out_code, out_stream, capture, applied, fields);")
output.write_text("// Modified for ADI, 2026-12-15. See Native/LocalTypes.hh and Native/FieldTokens.hh.\n" + text,
                  encoding="utf-8")
