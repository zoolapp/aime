@testable import AIMECore
import Testing

struct CandidateDrawerTests {
    @Test func packRowsRespectsWidthGapAndMaxPerRow() {
        #expect(CandidateDrawer.packRows(widths: [], maxRowWidth: 200, gap: 8).isEmpty)

        // 4 items of width 50 with gap 10 fit up to 3 in maxRowWidth 170 (50+10+50+10+50 = 170).
        let packed = CandidateDrawer.packRows(widths: [50, 50, 50, 50], maxRowWidth: 170, gap: 10)
        #expect(packed.map(\.range) == [0..<3, 3..<4])

        // 12 narrow items pack at most 9 per row.
        let maxNine = CandidateDrawer.packRows(widths: Array(repeating: 10, count: 12), maxRowWidth: 500, gap: 4)
        #expect(maxNine.map(\.range) == [0..<9, 9..<12])

        // Oversized single candidate stays on its own row without splitting.
        let oversized = CandidateDrawer.packRows(widths: [60, 400, 60], maxRowWidth: 200, gap: 8)
        #expect(oversized.map(\.range) == [0..<1, 1..<2, 2..<3])
    }

    @Test func navigatesInTwoDimensionsAndPreservesPreferredColumn() {
        let rows = [
            CandidateDrawer.Row(range: 0..<4),  // col 0..3
            CandidateDrawer.Row(range: 4..<6),  // col 0..1 (short ragged row)
            CandidateDrawer.Row(range: 6..<10) // col 0..3
        ]
        var drawer = CandidateDrawer(rows: rows, highlightedIndex: 3, visibleRows: 2, hasMore: false)
        #expect(drawer.highlightedPosition == (0, 3))
        #expect(drawer.preferredColumn == 3)

        // Row 0 moveUp collapses back to single-row bar.
        let upAtTop = drawer.moveUp()
        #expect(upAtTop == .collapse)

        // Moving down to short row clamps column to 1, but moving down again restores col 3.
        let down1 = drawer.moveDown()
        #expect(down1 == .moved(5))
        #expect(drawer.highlightedPosition == (1, 1))
        #expect(drawer.preferredColumn == 3)

        let down2 = drawer.moveDown()
        #expect(down2 == .moved(9))
        #expect(drawer.highlightedPosition == (2, 3))
        #expect(drawer.firstRow == 1)

        // At last row, moveDown is unchanged.
        let downAtBottom = drawer.moveDown()
        #expect(downAtBottom == .unchanged)

        // Horizontal left/right updates preferredColumn and wraps across rows.
        let rightAtEnd = drawer.moveRight()
        #expect(rightAtEnd == .unchanged)
        let left1 = drawer.moveLeft()
        #expect(left1 == .moved(8))
        #expect(drawer.preferredColumn == 2)
        let up1 = drawer.moveUp()
        #expect(up1 == .moved(5))
        let up2 = drawer.moveUp()
        #expect(up2 == .moved(2))
        #expect(drawer.firstRow == 0)
    }

    @Test func pageUpPageDownAndScrollRowsKeepHighlightVisible() {
        let rows = (0..<8).map { CandidateDrawer.Row(range: ($0 * 3)..<(($0 + 1) * 3)) }
        var drawer = CandidateDrawer(rows: rows, highlightedIndex: 1, visibleRows: 3, hasMore: true)
        #expect(drawer.visibleRowRange == 0..<3)

        let pgDown = drawer.pageDown()
        #expect(pgDown == .moved(10)) // row 3, col 1
        #expect(drawer.firstRow == 3)
        #expect(drawer.visibleRowRange == 3..<6)

        let pgUp = drawer.pageUp()
        #expect(pgUp == .moved(1)) // row 0, col 1
        #expect(drawer.firstRow == 0)

        // Scrolling down past the highlighted row pushes highlight into the new viewport.
        let scrolledDown = drawer.scrollRows(4)
        #expect(scrolledDown)
        #expect(drawer.firstRow == 4)
        #expect(drawer.highlightedPosition == (4, 1))
        #expect(drawer.needsMoreCandidates)

        // Scrolling up past the highlighted row pulls highlight up into viewport.
        let scrolledUp = drawer.scrollRows(-3)
        #expect(scrolledUp)
        #expect(drawer.firstRow == 1)
        #expect(drawer.highlightedPosition == (3, 1))
    }

    @Test func digitMappingAndLazyLoadUpdate() {
        let rows = [
            CandidateDrawer.Row(range: 0..<3),
            CandidateDrawer.Row(range: 3..<5)
        ]
        var drawer = CandidateDrawer(rows: rows, highlightedIndex: 0, visibleRows: 5, hasMore: true)
        #expect(drawer.needsMoreCandidates)
        #expect(drawer.candidateIndex(forDigit: 1) == 0)
        #expect(drawer.candidateIndex(forDigit: 3) == 2)
        #expect(drawer.candidateIndex(forDigit: 4) == nil)
        #expect(drawer.candidateIndex(forDigit: 0) == nil)

        _ = drawer.moveDown()
        #expect(drawer.candidateIndex(forDigit: 1) == 3)
        #expect(drawer.candidateIndex(forDigit: 2) == 4)
        #expect(drawer.candidateIndex(forDigit: 3) == nil)

        let expanded = rows + (0..<8).map { CandidateDrawer.Row(range: (5 + $0 * 3)..<(8 + $0 * 3)) }
        drawer.updateRows(expanded, hasMore: false)
        #expect(drawer.highlightedIndex == 3)
        #expect(!drawer.needsMoreCandidates)

        drawer.updateRows([CandidateDrawer.Row(range: 0..<2)], hasMore: false)
        #expect(drawer.highlightedIndex == 1)
        #expect(drawer.firstRow == 0)
    }

    @Test func handlesEmptyAndBoundaryNavigation() {
        var empty = CandidateDrawer(rows: [], highlightedIndex: 0)
        #expect(empty.totalCount == 0)
        #expect(empty.activeRowRange == nil)
        let e1 = empty.moveLeft(), e2 = empty.moveRight(), e3 = empty.moveUp(), e4 = empty.moveDown()
        let e5 = empty.pageUp(), e6 = empty.pageDown(), e7 = empty.scrollRows(1)
        #expect(e1 == .unchanged && e2 == .unchanged && e3 == .unchanged && e4 == .unchanged)
        #expect(e5 == .unchanged && e6 == .unchanged && !e7)
        #expect(empty.candidateIndex(forDigit: 1) == nil)

        let packed = CandidateDrawer.packRows(widths: Array(repeating: 10.0, count: 12), maxRowWidth: 500, gap: 4, maxPerRow: 5)
        #expect(packed.map(\.range) == [0..<5, 5..<10, 10..<12])

        var nav = CandidateDrawer(rows: packed, highlightedIndex: 5, visibleRows: 2)
        let nLeft = nav.moveLeft()
        #expect(nLeft == .moved(4) && nav.highlightedPosition == (0, 4))
        let nRight = nav.moveRight()
        #expect(nRight == .moved(5) && nav.highlightedPosition == (1, 0))
        let nPgUp = nav.pageUp()
        #expect(nPgUp == .moved(0))
        let nLeftAtStart = nav.moveLeft(), nPgUpAtTop = nav.pageUp(), nUpAtTop = nav.moveUp()
        #expect(nLeftAtStart == .unchanged && nPgUpAtTop == .unchanged && nUpAtTop == .collapse)
        let sBack = nav.scrollRows(-2), sDown = nav.scrollRows(1), sEnd = nav.scrollRows(5)
        #expect(!sBack && sDown && !sEnd)
    }
}
