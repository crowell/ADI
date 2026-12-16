import Foundation

/// A live, naturally aligned C layout. radare2 owns the saved layout and can
/// report a different size for an array or a struct with trailing padding.
struct StructLayout {
    struct Field {
        var offset: Int?
        var size: Int?
        var padding: Int
        var problem: String?
    }

    struct Catalog {
        let pointerSize: Int
        let longSize: Int
        let longDoubleSize: Int
        let choices: [String]
        fileprivate let types: [String: TypeInfo]

        init(bits: Int = 64, format: String = "Mach-O", arch: String = "arm64",
             types: [TypeInfo] = [], declarations: [String] = []) {
            pointerSize = bits == 32 ? 4 : 8
            longSize = format == "PE" ? 4 : pointerSize
            longDoubleSize = format == "PE" || (format == "Mach-O" && arch.hasPrefix("arm")) ? 8 : 16
            var known = [String: TypeInfo]()
            for type in types where type.kind != "Prototype" { known[type.name] = type }
            // A decompiler sheet can open before Local Types has been loaded.
            for source in declarations {
                guard let local = try? LocalDeclaration(source) else { continue }
                known[local.name] = TypeInfo(name: local.name, kind: local.kind.capitalized,
                                             size: nil, declaration: local.source)
            }
            self.types = known
            choices = known.values.compactMap { type -> String? in
                switch type.kind {
                case "Enum", "Struct", "Union": return type.kind.lowercased() + " " + type.name
                case "Typedef": return type.name
                default: return nil
                }
            }.sorted()
        }
    }

    var fields = [UUID: Field]()
    var size: Int?
    var alignment: Int?
    var padding: Int?

    init(_ form: TypeDraft.Form, catalog: Catalog = Catalog()) {
        var resolver = Resolver(catalog: catalog)
        resolver.visiting.insert(form.name)
        self.init(form, resolver: &resolver)
    }

    private init(_ form: TypeDraft.Form, resolver: inout Resolver) {
        var cursor: Int? = 0
        var maximumAlignment = 1
        var occupied = 0
        var names = Set<String>()
        for row in form.rows {
            let count = row.value.isEmpty ? 1 : (Int(row.value) ?? 0)
            let metrics = resolver.resolve(row.type)
            let validCount = (1...1_048_576).contains(count)
            var problem: String?
            if row.name.isEmpty { problem = "Enter a member name." }
            else if !names.insert(row.name).inserted { problem = "Duplicate name “\(row.name)”." }
            else if row.type.isEmpty { problem = "Enter a C type." }
            else if !validCount { problem = "Array lengths must be between 1 and 1,048,576." }

            var size: Int?
            if validCount, let metrics {
                let product = metrics.size.multipliedReportingOverflow(by: count)
                if !product.overflow { size = product.partialValue }
            }
            let offset = form.union ? 0 : metrics.flatMap { Self.round(cursor, to: $0.alignment) }
            let gap = form.union ? 0 : offset.map { $0 - (cursor ?? 0) } ?? 0
            fields[row.id] = Field(offset: offset, size: size, padding: gap, problem: problem)
            guard let metrics, let cursorValue = cursor, let offset, let size, size <= Int.max - offset else {
                cursor = nil
                continue
            }
            maximumAlignment = max(maximumAlignment, metrics.alignment)
            cursor = form.union ? max(cursorValue, size) : offset + size
            occupied = form.union ? max(occupied, size) : occupied + size
        }
        if !form.rows.isEmpty, let total = Self.round(cursor, to: maximumAlignment) {
            size = total
            alignment = maximumAlignment
            padding = total - occupied
        }
    }

    private static func round(_ value: Int?, to alignment: Int) -> Int? {
        guard let value else { return nil }
        let extra = (alignment - value % alignment) % alignment
        return value <= Int.max - extra ? value + extra : nil
    }

    private struct Metrics {
        let size: Int
        let alignment: Int
    }

    private struct Resolver {
        let catalog: Catalog
        var visiting = Set<String>()
        var cache = [String: Metrics]()

        mutating func resolve(_ input: String) -> Metrics? {
            var name = input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if name.hasPrefix("const ") { name.removeFirst(6) }
            if name.hasSuffix("*") { return scalar(catalog.pointerSize) }
            if name.hasPrefix("enum ") { return scalar(4) }
            if name.hasPrefix("struct ") || name.hasPrefix("union ") {
                name = String(name.drop(while: { $0 != " " }).dropFirst())
            }
            switch name {
            case "char", "signed char", "unsigned char", "uint8_t", "int8_t", "bool", "_Bool": return scalar(1)
            case "short", "short int", "unsigned short", "unsigned short int", "uint16_t", "int16_t": return scalar(2)
            case "int", "signed", "signed int", "unsigned", "unsigned int", "float", "int32_t", "uint32_t": return scalar(4)
            case "long", "long int", "unsigned long", "unsigned long int": return scalar(catalog.longSize)
            case "long long", "long long int", "unsigned long long", "unsigned long long int",
                 "double", "int64_t", "uint64_t": return scalar(8)
            case "long double": return scalar(catalog.longDoubleSize)
            case "size_t", "ssize_t", "ptrdiff_t", "intptr_t", "uintptr_t": return scalar(catalog.pointerSize)
            default: break
            }
            if let cached = cache[name] { return cached }
            guard let type = catalog.types[name], visiting.count < 32, visiting.insert(name).inserted else { return nil }
            defer { visiting.remove(name) }
            let result: Metrics?
            switch type.kind {
            case "Enum": result = scalar(4)
            case "Basic":
                guard let bytes = type.size, bytes > 0 else { return nil }
                result = scalar(bytes)
            case "Typedef":
                guard let parsed = try? LocalDeclaration(type.declaration) else { return nil }
                result = resolve(String(parsed.source.dropFirst("typedef ".count).dropLast(name.count + 2)))
            case "Struct", "Union":
                guard let parsed = try? LocalDeclaration(type.declaration) else { return nil }
                let nested = StructLayout(.from(parsed), resolver: &self)
                guard let size = nested.size, let alignment = nested.alignment else { return nil }
                result = Metrics(size: size, alignment: alignment)
            default: return nil
            }
            cache[name] = result
            return result
        }

        private func scalar(_ size: Int) -> Metrics {
            Metrics(size: size, alignment: catalog.pointerSize == 4 ? min(size, 4) : size)
        }
    }
}
