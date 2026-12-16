// SPDX-License-Identifier: LGPL-3.0-only
// ADI additions to r2ghidra. Adapted from Ghidra's IfcRetype sequence.
#include "R2TypeFactory.h"
#include <funcdata.hh>
#include <set>
#include <sstream>

static const ConfigVar cfg_adi ("r2ida", "", "ADI temporary type assignments for pdgj");

namespace ADI {

static bool identifier(const std::string &s) {
	return !s.empty () && s.size () <= 128 && !(s[0] >= '0' && s[0] <= '9') &&
		s.find_first_not_of ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_") == std::string::npos;
}

// Swift resolves saved identities against the *unmodified* symbol map first.
// This pass runs only inside that function, preserving the original use point
// so another local or parameter in the same register retains its own type.
static bool lockType(R2Architecture &arch, Funcdata &func, const std::string &item, std::string &name, Datatype *&type) {
	std::istringstream parts (item);
	std::string base, depth, qualifier;
	if (!std::getline (parts, name, ':') || !std::getline (parts, base, ':') ||
		!std::getline (parts, depth, ':') || !std::getline (parts, qualifier) ||
		!identifier (name) || !identifier (base) || (depth != "0" && depth != "1" && depth != "2") ||
		(qualifier != "0" && qualifier != "1")) return false;

	auto *scope = func.getScopeLocal ();
	std::vector<Symbol *> found;
	scope->queryByName (name, found);
	if (found.size () != 1) return false;
	Symbol *sym = found[0];
	if (sym->getScope () != scope || sym->getCategory () != -1 || sym->isTypeLocked () || sym->numEntries () != 1) return false;
	auto *entry = sym->getFirstWholeMap ();
	if (!entry || entry->isAddrTied () || entry->getFirstUseAddress ().isInvalid ()) return false;
	if (auto *map = dynamic_cast<MapEntry *> (entry)) {
		auto *space = map->getAddr ().getSpace ();
		if (space->getType () != IPTR_INTERNAL && space->getName () != "register") return false;
	} else if (!entry->isDynamic ()) return false;

	const auto spelling = (qualifier == "1" ? "const " : "") + base + std::string (depth[0] - '0', '*');
	type = arch.getTypeFactory ()->fromCString (spelling);
	if (!type) return false;
	const auto size = sym->getType ()->getSize ();
	if (type->getSize () != size) {
		// Model a narrow pointer at the recovered width, never expand a
		// register mapping into the neighboring variable's storage.
		auto *pointer = dynamic_cast<TypePointer *> (type);
		if (!pointer || (size != 4 && size != 8)) return false;
		type = arch.types->getTypePointer (size, pointer->getPtrTo (), pointer->getWordSize ());
	}
	// Ghidra can merge multiple definitions into one displayed variable.
	// Reuse only explicit instances that already belong to this high variable.
	std::set<Address> additional;
	auto *reg = dynamic_cast<MapEntry *> (entry);
	if (reg && !entry->isConflict ()) {
		auto *high = func.findHigh (name);
		if (!high || high->getSymbol () != sym) return false;
		for (int4 i = 0; i < high->numInstances (); ++i) {
			auto *vn = high->getInstance (i);
			if (!vn->isWritten () || !vn->isExplicit () || vn->isTypeLock () ||
				vn->getSize () != size || vn->getAddr () != reg->getAddr () ||
				func.detectSymbolConflicts (vn)) continue;
			Address pc = vn->getUsePoint (func);
			if (!pc.isInvalid () && !scope->queryByAddr (reg->getAddr (), pc)) additional.insert (pc);
		}
	} else {
		func.remapConflictSymbol (sym);
	}
	scope->retypeSymbol (sym, type);
	scope->setAttribute (sym, Varnode::typelock | Varnode::namelock);
	for (const auto &pc : additional) scope->addMapPoint (sym, reg->getAddr (), pc);
	return true;
}

static int apply(R2Architecture &arch, Funcdata &func, Action &action, const std::string &assignments,
		std::set<std::string> &applied) {
	std::istringstream entries (assignments);
	std::string item, name;
	std::map<std::string, Datatype *> locked;
	while (std::getline (entries, item, ',')) {
		try {
			Datatype *type = nullptr;
			if (lockType (arch, func, item, name, type)) locked.emplace (name, type);
		} catch (const LowlevelError &) {
			// A dynamic varnode without a unique hash cannot be relinked.
		}
	}
	if (locked.empty ()) return 0;
	arch.clearAnalysis (&func);
	int result = PerformWithSnapshot (action, func, nullptr);
	if (result < 0) return result;
	for (const auto &[key, expected] : locked) {
		auto *high = func.findHigh (key);
		Symbol *sym = high ? high->getSymbol () : nullptr;
		if (sym && sym->getName () == key && sym->isTypeLocked () && high->getType () == expected && sym->getType () == expected) {
			applied.insert (key);
		}
	}
	return result;
}

} // namespace ADI
