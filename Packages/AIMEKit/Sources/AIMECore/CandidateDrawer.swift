/// Pure state and layout/navigation model for the expandable multi-row scrollable
/// candidate drawer (多行卷轴候选窗).
public struct CandidateDrawer: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public var range: Range<Int>

        public init(range: Range<Int>) {
            self.range = range
        }
    }

    public enum MoveResult: Sendable, Equatable {
        case moved(Int)
        case collapse
        case unchanged
    }

    public static let defaultVisibleRows = 5
    public static let maxItemsPerRow = 9

    public var rows: [Row]
    public var visibleRows: Int
    public var firstRow: Int
    public var highlightedIndex: Int
    public var preferredColumn: Int
    public var hasMore: Bool

    /// Greedily packs measured candidate widths into contiguous rows bounded by
    /// `maxRowWidth` and `maxPerRow` items per row.
    public static func packRows(
        widths: [Double],
        maxRowWidth: Double,
        gap: Double,
        maxPerRow: Int = maxItemsPerRow
    ) -> [Row] {
        guard !widths.isEmpty else { return [] }
        let limit = max(1, maxPerRow)
        let rowCap = max(0, maxRowWidth)
        let spacing = max(0, gap)

        var result: [Row] = []
        var start = 0
        var rowCount = 0
        var currentX = 0.0

        for (index, rawWidth) in widths.enumerated() {
            let width = max(0, rawWidth)
            if rowCount > 0 && (rowCount >= limit || (rowCap > 0 && currentX + spacing + width > rowCap)) {
                result.append(Row(range: start..<index))
                start = index
                rowCount = 1
                currentX = width
            } else {
                currentX = rowCount == 0 ? width : (currentX + spacing + width)
                rowCount += 1
            }
        }
        result.append(Row(range: start..<widths.count))
        return result
    }

    public init(
        rows: [Row],
        highlightedIndex: Int = 0,
        visibleRows: Int = defaultVisibleRows,
        hasMore: Bool = false
    ) {
        self.rows = rows.filter { !$0.range.isEmpty }
        self.visibleRows = max(1, visibleRows)
        self.hasMore = hasMore
        let total = self.rows.last?.range.upperBound ?? 0
        self.highlightedIndex = total > 0 ? max(0, min(highlightedIndex, total - 1)) : 0
        self.firstRow = 0
        self.preferredColumn = 0
        let pos = highlightedPosition
        self.preferredColumn = pos.column
        ensureHighlightedVisible()
    }

    public var totalCount: Int { rows.last?.range.upperBound ?? 0 }
    public var visibleRowCount: Int { min(rows.count, visibleRows) }
    public var maxFirstRow: Int { max(0, rows.count - visibleRows) }
    public var visibleRowRange: Range<Int> {
        let lower = max(0, min(firstRow, rows.count))
        let upper = min(rows.count, lower + visibleRows)
        return lower..<upper
    }

    public var highlightedPosition: (row: Int, column: Int) {
        for (rowIdx, row) in rows.enumerated() where row.range.contains(highlightedIndex) {
            return (rowIdx, highlightedIndex - row.range.lowerBound)
        }
        return (0, 0)
    }

    public var activeRowRange: Range<Int>? {
        guard !rows.isEmpty else { return nil }
        let row = highlightedPosition.row
        return rows.indices.contains(row) ? rows[row].range : nil
    }

    public var needsMoreCandidates: Bool {
        guard hasMore else { return false }
        let remainingAfterViewport = rows.count - (firstRow + visibleRows)
        return remainingAfterViewport <= 2 || highlightedPosition.row >= max(0, rows.count - 2)
    }

    public mutating func updateRows(_ newRows: [Row], hasMore: Bool) {
        rows = newRows.filter { !$0.range.isEmpty }
        self.hasMore = hasMore
        let total = totalCount
        highlightedIndex = total > 0 ? max(0, min(highlightedIndex, total - 1)) : 0
        firstRow = max(0, min(firstRow, maxFirstRow))
        ensureHighlightedVisible()
    }

    public mutating func moveLeft() -> MoveResult {
        guard totalCount > 0, highlightedIndex > 0 else { return .unchanged }
        highlightedIndex -= 1
        preferredColumn = highlightedPosition.column
        ensureHighlightedVisible()
        return .moved(highlightedIndex)
    }

    public mutating func moveRight() -> MoveResult {
        guard totalCount > 0, highlightedIndex + 1 < totalCount else { return .unchanged }
        highlightedIndex += 1
        preferredColumn = highlightedPosition.column
        ensureHighlightedVisible()
        return .moved(highlightedIndex)
    }

    public mutating func moveUp() -> MoveResult {
        guard !rows.isEmpty else { return .unchanged }
        let (row, _) = highlightedPosition
        if row == 0 { return .collapse }
        selectRow(row - 1, preservingColumn: preferredColumn)
        return .moved(highlightedIndex)
    }

    public mutating func moveDown() -> MoveResult {
        guard !rows.isEmpty else { return .unchanged }
        let (row, _) = highlightedPosition
        guard row + 1 < rows.count else { return .unchanged }
        selectRow(row + 1, preservingColumn: preferredColumn)
        return .moved(highlightedIndex)
    }

    public mutating func pageUp() -> MoveResult {
        guard !rows.isEmpty else { return .unchanged }
        let oldIndex = highlightedIndex
        let oldFirst = firstRow
        let (row, _) = highlightedPosition
        let targetRow = max(0, row - visibleRows)
        firstRow = max(0, firstRow - visibleRows)
        selectRow(targetRow, preservingColumn: preferredColumn)
        return (highlightedIndex != oldIndex || firstRow != oldFirst) ? .moved(highlightedIndex) : .unchanged
    }

    public mutating func pageDown() -> MoveResult {
        guard !rows.isEmpty else { return .unchanged }
        let oldIndex = highlightedIndex
        let oldFirst = firstRow
        let (row, _) = highlightedPosition
        let targetRow = min(rows.count - 1, row + visibleRows)
        firstRow = min(maxFirstRow, firstRow + visibleRows)
        selectRow(targetRow, preservingColumn: preferredColumn)
        return (highlightedIndex != oldIndex || firstRow != oldFirst) ? .moved(highlightedIndex) : .unchanged
    }

    @discardableResult
    public mutating func scrollRows(_ delta: Int) -> Bool {
        let oldFirst = firstRow
        let oldIndex = highlightedIndex
        firstRow = max(0, min(maxFirstRow, firstRow + delta))
        if !rows.isEmpty {
            let (row, _) = highlightedPosition
            let range = visibleRowRange
            if !range.isEmpty {
                if row < range.lowerBound {
                    selectRow(range.lowerBound, preservingColumn: preferredColumn)
                } else if row >= range.upperBound {
                    selectRow(range.upperBound - 1, preservingColumn: preferredColumn)
                }
            }
        }
        return firstRow != oldFirst || highlightedIndex != oldIndex
    }

    public func candidateIndex(forDigit digit: Int) -> Int? {
        guard (1...9).contains(digit), let range = activeRowRange else { return nil }
        let index = range.lowerBound + (digit - 1)
        return range.contains(index) ? index : nil
    }

    private mutating func selectRow(_ row: Int, preservingColumn column: Int) {
        let clampedRow = max(0, min(row, rows.count - 1))
        let range = rows[clampedRow].range
        let clampedCol = max(0, min(column, range.count - 1))
        highlightedIndex = range.lowerBound + clampedCol
        ensureHighlightedVisible()
    }

    private mutating func ensureHighlightedVisible() {
        guard !rows.isEmpty else {
            firstRow = 0
            return
        }
        let row = highlightedPosition.row
        if row < firstRow {
            firstRow = row
        } else if row >= firstRow + visibleRows {
            firstRow = row - visibleRows + 1
        }
        firstRow = max(0, min(firstRow, maxFirstRow))
    }
}
