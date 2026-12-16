import Foundation
import SwiftUI

enum RegionKind: String, CaseIterable {
    case library = "Library function"
    case regular = "Regular function"
    case code = "Instruction"
    case data = "Data"
    case unknown = "Unexplored"
    case external = "External symbol"
    var color: Color {
        switch self {
        case .library: Color(red: 0.51, green: 0.97, blue: 0.99)
        case .regular: Color(red: 0.0, green: 0.63, blue: 0.9)
        case .code: Color(red: 0.76, green: 0.47, blue: 0.33)
        case .data: Color(white: 0.75)
        case .unknown: Color(red: 0.71, green: 0.72, blue: 0.37)
        case .external: Color(red: 1, green: 0.61, blue: 1)
        }
    }
}

// Omit unmapped virtual address gaps, which can dwarf all the loaded segments combined.
struct AddressScale {
    struct Segment {
        var section: SectionInfo
        var offset: Double
    }
    struct Span {
        var offset: Double
        var count: Double
        var kind: RegionKind
    }
    var segments = [Segment]()
    var spans = [Span]()
    var count: Double = 0

    init(info: BinaryInfo) {
        for section in Self.mappedSections(info) {
            let title = section.shortName.lowercased()
            let content: RegionKind
            if title.contains("stub") || title.contains("plt") { content = .external }
            else if title.contains("text") || title.contains("code") { content = .code }
            else if title.contains("bss") || title == "file" { content = .unknown }
            else { content = .data }
            segments.append(.init(section: section, offset: count))
            spans.append(.init(offset: count, count: Double(section.size), kind: content))
            count += Double(section.size)
        }
        count = max(count, 1)
        for function in info.functions {
            guard let segment = segments.first(where: { $0.section.contains(function.address) }) else { continue }
            let relative = function.address - segment.section.address
            let size = min(segment.section.size - relative, max(function.size, 1))
            spans.append(.init(offset: segment.offset + Double(relative), count: Double(size),
                               kind: function.isImport ? .external : .regular))
        }
    }

    // Virtual section sizes can overlap or include holes. Give each mapped
    // byte just one position, shared by drawing, hit testing and the cursor.
    private static func mappedSections(_ info: BinaryInfo) -> [SectionInfo] {
        var result = [SectionInfo]()
        // The engine sorts sections and merges adjacent mappings at load time.
        let mappings = info.mappings.isEmpty ? [UInt64.min...UInt64.max] : info.mappings
        var firstMap = 0
        for section in info.sections where section.size > 0 {
            let end = section.address + min(section.size - 1, .max - section.address)
            var start = section.address
            if let last = result.last {
                let previousEnd = last.address + (last.size - 1)
                guard previousEnd < end else { continue }
                start = max(start, previousEnd + 1)
            }
            while firstMap < mappings.count && mappings[firstMap].upperBound < start { firstMap += 1 }
            for mapping in mappings[firstMap...] {
                guard mapping.lowerBound <= end else { break }
                var part = section
                part.address = max(start, mapping.lowerBound)
                part.size = min(end, mapping.upperBound) - part.address + 1
                result.append(part)
            }
        }
        return result
    }

    func position(_ address: UInt64) -> Double? {
        guard let segment = segments.first(where: { $0.section.contains(address) }) else { return nil }
        return (segment.offset + Double(address - segment.section.address)) / count
    }

    func address(_ fraction: Double) -> UInt64? {
        guard fraction.isFinite, let last = segments.last else { return nil }
        if fraction >= 1 { return last.section.address + (last.section.size - 1) }
        var offset = max(0, fraction) * count
        // A position divided by count and multiplied back can land just
        // below a section boundary, on the other side of a large address gap.
        if offset.rounded() / count == fraction { offset = offset.rounded() }
        guard let segment = segments.last(where: { $0.offset <= offset }) else { return nil }
        let delta = UInt64(min(Double(UInt64.max).nextDown, max(0, offset - segment.offset)))
        return segment.section.address + min(segment.section.size - 1, delta)
    }

    func destination(_ fraction: Double, in info: BinaryInfo, from tab: Subview) -> Location? {
        guard let value = address(fraction) else { return nil }
        // The containing function determines which pane can display this byte.
        // Keep the address shown in the hover preview, including inside code.
        if tab != .hex, info.function(at: value) != nil {
            return Location(address: value, tab: tab == .pseudo ? .pseudo : .disassembly)
        }
        return Location(address: value, tab: .hex)
    }
}
