// SPDX-License-Identifier: LGPL-3.0-only
#pragma once

#include "CodeXMLParse.h"
#include <r_util/r_xml.h>

namespace ADI {

// The upstream parser already decoded entities, indentation, and whitespace
// when it visits each token. Capture that stream's byte range before the
// markup is discarded, including the type of the immediate parent field.
struct FieldToken {
	size_t start, end;
	std::string owner, name;
	int offset;
	ut64 address = UT64_MAX;
	const char *access = nullptr;
};

using Fields = std::vector<FieldToken>;

inline void addField(Fields &fields, RXmlNode *node, size_t start, size_t end,
		const ghidra::PcodeOp *op, bool bitfield) {
	const char *owner = rxml_dom_get_attribute (node, "name");
	const char *name = rxml_dom_child_value (node);
	if (!owner || !*owner || !name || start >= end || end - start != strlen (name)) return;
	// R2TypeFactory uses byte offsets as field IDs. Bit field IDs aren't offsets.
	auto &field = fields.emplace_back (FieldToken{start, end, owner, name,
		bitfield ? -1 : rxml_dom_attr_int (node, "off", -1)});
	if (!op) return;
	field.address = op->getAddr ().getOffset ();

	// A field's opref often names a PTRSUB, not the access itself. Follow only
	// unambiguous address calculations up to the first load/store. In a chain
	// like p->link->count = 1, the load of link must stay a read.
	using namespace ghidra;
	while (op->code () == CPUI_PTRSUB || op->code () == CPUI_PTRADD || op->code () == CPUI_CAST) {
		auto *value = op->getOut ();
		if (!value || !value->isImplied ()) return;
		op = value->loneDescend ();
		if (!op) return;
		if (op->code () == CPUI_LOAD || op->code () == CPUI_STORE) {
			if (op->getIn (1) == value) {
				field.address = op->getAddr ().getOffset ();
				field.access = op->code () == CPUI_LOAD ? "read" : "write";
			}
			return;
		}
		if (op->numInput () == 0 || op->getIn (0) != value) return;
	}
}

inline void printFields(PJ *pj, const Fields &fields) {
	pj_ka (pj, "r2ida_fields");
	for (const auto &field : fields) {
		pj_o (pj);
		pj_kn (pj, "start", field.start);
		pj_kn (pj, "end", field.end);
		pj_ks (pj, "name", field.name.c_str ());
		pj_ks (pj, "owner", field.owner.c_str ());
		pj_ki (pj, "offset", field.offset);
		if (field.address != UT64_MAX) pj_kn (pj, "address", field.address);
		if (field.access) pj_ks (pj, "access", field.access);
		pj_end (pj);
	}
	pj_end (pj);
}

} // namespace ADI

RCodeMeta *ParseCodeXML(ghidra::Funcdata *func, const char *xml, CodeOffsets offsets, ADI::Fields *fields);
