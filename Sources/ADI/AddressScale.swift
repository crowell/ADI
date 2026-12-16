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
        for section in info.sections where section.size > 0 {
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

    func position(_ address: UInt64) -> Double? {
        guard let segment = segments.first(where: { $0.section.contains(address) }) else { return nil }
        return (segment.offset + Double(address - segment.section.address)) / count
    }

    func address(_ fraction: Double) -> UInt64? {
        let offset = max(0, min(1, fraction)) * count
        guard let segment = segments.last(where: { $0.offset <= offset }) else { return nil }
        let delta = UInt64(min(Double(UInt64.max).nextDown, max(0, offset - segment.offset)))
        return segment.section.address &+ min(segment.section.size - 1, delta)
    }
}
