import Foundation

/// Keep the direction for Shift extension, but display and copy in address order.
struct HexSelection: Equatable {
    let anchor: UInt64
    let cursor: UInt64

    var range: ClosedRange<UInt64> { min(anchor, cursor)...max(anchor, cursor) }

    func bytes(in page: [UInt8], base: UInt64) -> ArraySlice<UInt8> {
        guard range.lowerBound >= base, range.upperBound - base < UInt64(page.count) else { return [] }
        return page[Int(range.lowerBound - base)...Int(range.upperBound - base)]
    }
}

extension ArraySlice where Element == UInt8 {
    var hexText: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
    var asciiText: String { String(map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." }) }
}

/// Hit test in document coordinates so one gesture can span many rows.
struct HexGrid {
    let base: UInt64
    let count: Int
    let columns: Int
    let digits: Int
    let characterWidth: CGFloat
    let rowHeight: CGFloat

    var hexStart: Int { digits + 2 }
    var asciiStart: Int { hexColumn(columns - 1) + 5 }
    func hexColumn(_ index: Int) -> Int { hexStart + 3 * index + index / 8 }

    func address(at point: CGPoint, clamping: Bool = false) -> UInt64? {
        guard count > 0 else { return nil }
        let row = Int(floor(point.y / rowHeight))
        let column = Int(floor(point.x / characterWidth))
        let byte: Int
        if column < hexStart {
            byte = 0
        } else if column >= asciiStart {
            byte = column - asciiStart
        } else {
            let x = column - hexStart
            // The extra space after byte 7 belongs to the preceding byte.
            byte = x / 25 * 8 + min(7, x % 25 / 3)
        }
        let index = row * columns + min(columns - 1, byte)
        if !clamping {
            guard column >= 0, byte < columns, (0..<count).contains(index),
                  column < hexColumn(columns - 1) + 2 || column >= asciiStart else { return nil }
        }
        return base + UInt64(min(count - 1, max(0, index)))
    }

    func selection(from start: CGPoint, to end: CGPoint) -> HexSelection? {
        guard let anchor = address(at: start), let cursor = address(at: end, clamping: true) else { return nil }
        return HexSelection(anchor: anchor, cursor: cursor)
    }
}
