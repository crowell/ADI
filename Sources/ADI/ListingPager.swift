import Foundation
import Observation

enum ListingDirection: Hashable, Sendable {
    case earlier, later
}

/// Keep scroll traffic separate from navigation. Loading rows must not seek
/// the workspace, change history or reload any of the synchronized panes.
@MainActor @Observable
final class ListingPager {
    private nonisolated static let maximumMargin = 96

    nonisolated static func prefetch(viewport: CGRect, contentHeight: CGFloat, lineHeight: CGFloat,
                                     request: (ListingDirection, Int) -> Void) {
        guard !viewport.isEmpty, lineHeight > 0 else { return }
        let count = Int(ceil(viewport.height / lineHeight))
        let margin = min(CGFloat(maximumMargin) * lineHeight, max(32 * lineHeight, viewport.height * 1.5))
        if viewport.minY <= margin { request(.earlier, count) }
        if contentHeight - viewport.maxY <= margin { request(.later, count) }
    }

    private(set) var lines = [Instruction]()
    private(set) var generation: UInt64 = 0
    private var retained: Instruction?
    @ObservationIgnored private var requests = [ListingDirection: Task<Void, Never>]()
    @ObservationIgnored private var exhausted = Set<ListingDirection>()

    func cancel() {
        for request in requests.values { request.cancel() }
        requests.removeAll()
    }

    func reset(_ lines: [Instruction] = []) {
        cancel()
        exhausted.removeAll()
        retained = nil
        generation &+= 1
        self.lines = lines
    }

    func line(at address: UInt64) -> Instruction? {
        if let line = lines.first(where: { $0.contains(address) }) { return line }
        return retained?.contains(address) == true ? retained : nil
    }

    func request(_ direction: ListingDirection, engine: R2Engine, info: BinaryInfo, combineAddresses: Bool,
                 visibleRows: Int, selection: @escaping () -> UInt64?,
                 updateStrings: @escaping ([SymbolRow]) -> Void, onError: @escaping (String) -> Void) {
        // A quick drag to the opposite end can overtake an in-flight read.
        // Do not let the old request trim away the rows now on screen.
        if lines.count > visibleRows + 2 * Self.maximumMargin {
            requests.removeValue(forKey: direction == .earlier ? .later : .earlier)?.cancel()
        }
        guard requests[direction] == nil, !exhausted.contains(direction),
              let edge = direction == .earlier ? lines.first : lines.last else { return }
        requests[direction] = Task { [weak self] in
            do {
                let page = try await engine.listingPage(from: edge, direction: direction, info: info,
                                                        combineAddresses: combineAddresses)
                // Decoding short or interior strings can add new labels to
                // the session. Keep Jump and Rename in sync with those rows.
                let strings = page.contains { $0.stringLiteral != nil } ? try? await engine.strings() : nil
                guard let self, !Task.isCancelled else { return }
                self.requests[direction] = nil
                if let strings { updateStrings(strings) }
                self.extend(page, from: edge, direction: direction, selection: selection(), visibleRows: visibleRows)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.requests[direction] = nil
                // Don't replace a usable listing with an error or retry every
                // pixel of a trackpad gesture. A fresh render resets the edge.
                self.exhausted.insert(direction)
                onError(error.localizedDescription)
            }
        }
    }

    func extend(_ page: [Instruction], from edge: Instruction, direction: ListingDirection,
                selection: UInt64?, visibleRows: Int = 0) {
        guard (direction == .earlier ? lines.first : lines.last)?.address == edge.address else { return }
        guard !page.isEmpty else {
            exhausted.insert(direction)
            return
        }
        // Leave room for a page and both prefetch margins even on a large
        // display at minimum zoom, so adding one side never exposes the other.
        let limit = max(768, visibleRows + 2 * Self.maximumMargin + 256)
        let earlier = direction == .earlier
        var next = earlier ? page + lines : lines + page
        if next.count > limit {
            let excess = next.count - limit
            if earlier { next.removeLast(excess) } else { next.removeFirst(excess) }
            exhausted.remove(earlier ? .later : .earlier)
            // The selection can remain offscreen indefinitely. Keep its
            // operands and folded-instruction metadata available to commands.
            retained = selection.flatMap { line(at: $0) }
        }
        lines = next
    }
}

extension BinaryInfo {
    /// Only copy headers in the loaded interval, even for huge symbol tables.
    func functions(in lines: [Instruction]) -> [FunctionInfo] {
        guard let start = lines.first?.address, let end = lines.last?.address else { return [] }
        var low = 0, high = functions.count
        while low < high {
            let mid = (low + high) / 2
            if functions[mid].address < start { low = mid + 1 } else { high = mid }
        }
        return Array(functions[low...].prefix { $0.address <= end })
    }
}
