public import AppKit

extension PanelState {
    /// Expanded multi-row scrollable candidate drawer: visible rows (only the active
    /// row carries 1–9 labels), fixed body width, and scroll thumb metrics.
    public struct Drawer: Sendable, Equatable {
        public var rows: [[Candidate]]
        public var highlightedRow: Int
        public var highlightedColumn: Int
        public var visibleRows: Int
        public var firstRow: Int
        public var totalRows: Int
        public var hasMore: Bool
        public var bodyWidth: Double
        public var labelReserveWidth: Double
        public var showsMenuButton: Bool
        public var hint: String

        public init(
            rows: [[Candidate]],
            highlightedRow: Int,
            highlightedColumn: Int,
            visibleRows: Int,
            firstRow: Int,
            totalRows: Int,
            hasMore: Bool,
            bodyWidth: Double,
            labelReserveWidth: Double,
            showsMenuButton: Bool = false,
            hint: String = "1-9 选当前行 · 空格上屏 · Esc 收起"
        ) {
            self.rows = rows
            self.highlightedRow = highlightedRow
            self.highlightedColumn = highlightedColumn
            self.visibleRows = visibleRows
            self.firstRow = firstRow
            self.totalRows = totalRows
            self.hasMore = hasMore
            self.bodyWidth = bodyWidth
            self.labelReserveWidth = labelReserveWidth
            self.showsMenuButton = showsMenuButton
            self.hint = hint
        }
    }
}

extension CandidateView {
    public struct DrawerMeasurements: Sendable, Equatable {
        public var widths: [Double]
        public var gap: Double
        public var labelReserve: Double
    }

    private struct DrawerLayoutMetrics {
        var padX: Double
        var rowHeight: Double
        var rowGap: Double
    }

    /// Fixed body width for the expanded multi-row candidate drawer.
    public func drawerBodyWidth(maxContentWidth: CGFloat) -> CGFloat {
        let insetX = theme.borderWidth + 2
        let available = maxContentWidth > 0 ? maxContentWidth - insetX * 2 - 10 : 520
        return floor(max(360, min(available, 520)))
    }

    /// Measures candidates with the same Core Text attributes used by `layoutDrawer`,
    /// reserving digit-label space uniformly on every item so row breaks never shift.
    public func measureDrawerCandidates(_ candidates: [PanelState.Candidate], bodyWidth: CGFloat) -> DrawerMeasurements {
        let padX = max(4, theme.hilitedCornerRadius * 0.9)
        let gap = max(0, theme.spacing - padX)
        let sampleLabel = CTLineCreateWithAttributedString(NSAttributedString(string: "8", attributes: [
            .font: font(theme.labelFontFace, theme.labelFontPoint)
        ]))
        let labelReserve = ceil(CTLineGetTypographicBounds(sampleLabel, nil, nil, nil)) + 5
        var widths: [Double] = []
        widths.reserveCapacity(candidates.count)
        for candidate in candidates {
            let line = CTLineCreateWithAttributedString(candidateLine(candidate, highlighted: false, dropLabel: true))
            let textWidth = ceil(CTLineGetTypographicBounds(line, nil, nil, nil))
            widths.append(min(Double(bodyWidth), textWidth + labelReserve + padX * 2))
        }
        return DrawerMeasurements(widths: widths, gap: gap, labelReserve: labelReserve)
    }

    /// Adaptive multi-row scrollable candidate drawer with fixed width and active-row labels.
    func layoutDrawer(_ drawer: PanelState.Drawer, insetX: Double, insetY: Double) {
        rowMetrics = nil
        let padX = max(4, theme.hilitedCornerRadius * 0.9), padY = 3.0
        var cursorY = insetY
        if !state.preedit.isEmpty, forcePreedit || !theme.inlinePreedit {
            cursorY = layoutDrawerPreedit(bodyWidth: drawer.bodyWidth, insetX: insetX, padX: padX, cursorY: cursorY)
        }

        let metrics = DrawerLayoutMetrics(
            padX: padX,
            rowHeight: ceil(lineMetrics.height) + padY * 2 + 2,
            rowGap: max(3.0, theme.lineSpacing)
        )
        let gridTop = cursorY
        layoutDrawerRows(drawer, insetX: insetX, gridTop: gridTop, metrics: metrics)
        layoutDrawerFooter(drawer, insetX: insetX, insetY: insetY, gridTop: gridTop, metrics: metrics)
    }

    private func layoutDrawerPreedit(bodyWidth: Double, insetX: Double, padX: Double, cursorY: Double) -> Double {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let line = NSMutableAttributedString(string: state.preedit, attributes: [
            .font: font(theme.fontFace, theme.fontPoint * 0.88),
            .foregroundColor: nsColor(theme.textColor),
            .paragraphStyle: paragraph
        ])
        let selection = NSIntersectionRange(state.preeditSelection, NSRange(location: 0, length: line.length))
        if selection.length > 0 {
            line.addAttribute(.foregroundColor, value: nsColor(theme.hilitedTextColor), range: selection)
            line.addAttribute(.backgroundColor, value: nsColor(theme.hilitedBackColor), range: selection)
        }
        let maxPreeditWidth = max(24.0, bodyWidth - padX * 2)
        let size = line.size()
        preeditLine = line
        preeditRect = NSRect(
            x: insetX + padX,
            y: cursorY + 1,
            width: min(ceil(size.width), maxPreeditWidth),
            height: ceil(size.height)
        )
        return preeditRect.maxY + theme.lineSpacing + 2
    }

    private func layoutDrawerRows(_ drawer: PanelState.Drawer, insetX: Double, gridTop: Double, metrics: DrawerLayoutMetrics) {
        let bodyWidth = drawer.bodyWidth
        let gap = max(0, theme.spacing - metrics.padX)
        let maxTextWidth = max(24.0, bodyWidth - drawer.labelReserveWidth - metrics.padX * 2)

        for (rowIdx, rowCandidates) in drawer.rows.enumerated() {
            let rowY = gridTop + CGFloat(rowIdx) * (metrics.rowHeight + metrics.rowGap)
            let isActiveRow = rowIdx == drawer.highlightedRow
            if isActiveRow {
                activeRowBandRect = NSRect(x: insetX, y: rowY, width: bodyWidth, height: metrics.rowHeight)
            }
            var x = insetX
            for (colIdx, candidate) in rowCandidates.enumerated() {
                let highlighted = isActiveRow && colIdx == drawer.highlightedColumn
                if highlighted { resolvedHighlightedIndex = items.count }

                let labelLine = isActiveRow && !candidate.label.isEmpty
                    ? drawerLabelLine(candidate.label, highlighted: highlighted)
                    : nil
                var line = CTLineCreateWithAttributedString(candidateLine(candidate, highlighted: highlighted, dropLabel: true))
                var textWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
                if textWidth > maxTextWidth, let truncated = truncatedDrawerLine(line, maxWidth: maxTextWidth, highlighted: highlighted) {
                    line = truncated
                    textWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
                }
                let ceilTextWidth = ceil(textWidth)
                let cellWidth = min(bodyWidth, ceilTextWidth + drawer.labelReserveWidth + metrics.padX * 2)
                let rect = NSRect(x: x, y: rowY, width: cellWidth, height: metrics.rowHeight)
                items.append(Item(
                    line: line, rect: rect, textSize: NSSize(width: ceilTextWidth, height: lineMetrics.height),
                    ascent: lineMetrics.ascent, labelLine: labelLine, labelWidth: CGFloat(drawer.labelReserveWidth)
                ))
                x = rect.maxX + gap
            }
        }
    }

    private func drawerLabelLine(_ label: String, highlighted: Bool) -> CTLine {
        let labelAttr = NSAttributedString(string: label, attributes: [
            .font: font(theme.labelFontFace, theme.labelFontPoint),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                nsColor(highlighted ? theme.hilitedCandidateLabelColor : theme.labelColor).cgColor
        ])
        return CTLineCreateWithAttributedString(labelAttr)
    }

    private func truncatedDrawerLine(_ line: CTLine, maxWidth: Double, highlighted: Bool) -> CTLine? {
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
            .font: font(theme.fontFace, theme.fontPoint),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                nsColor(highlighted ? theme.hilitedCandidateTextColor : theme.candidateTextColor).cgColor
        ]))
        return CTLineCreateTruncatedLine(line, maxWidth, .end, ellipsis)
    }

    private func layoutDrawerFooter(
        _ drawer: PanelState.Drawer, insetX: Double, insetY: Double, gridTop: Double, metrics: DrawerLayoutMetrics
    ) {
        let bodyWidth = drawer.bodyWidth
        let scrolls = drawer.totalRows > drawer.visibleRows || drawer.hasMore
        let rowsShown = max(1, drawer.rows.count)
        let gridHeight = CGFloat(rowsShown) * metrics.rowHeight + CGFloat(max(0, rowsShown - 1)) * metrics.rowGap
        if scrolls {
            let effectiveTotal = max(drawer.totalRows, drawer.visibleRows + (drawer.hasMore ? 1 : 0))
            let track = NSRect(x: insetX + bodyWidth + 6, y: gridTop, width: 3, height: gridHeight)
            let fraction = min(1, CGFloat(drawer.visibleRows) / CGFloat(max(1, effectiveTotal)))
            let thumbHeight = min(gridHeight, max(12, gridHeight * fraction))
            let travel = max(0, gridHeight - thumbHeight)
            let maxFirst = max(1, effectiveTotal - drawer.visibleRows)
            let ratio = min(1, max(0, CGFloat(drawer.firstRow) / CGFloat(maxFirst)))
            scrollThumb = (track, NSRect(x: track.minX, y: track.minY + travel * ratio, width: 3, height: thumbHeight))
        }

        let symbolSide = ceil(theme.fontPoint * 1.05)
        let buttonSide = min(metrics.rowHeight, symbolSide + 6)
        let footerTop = gridTop + gridHeight + 6
        let trailingEdge = insetX + bodyWidth
        if drawer.showsMenuButton {
            menuButtonRect = NSRect(x: trailingEdge - buttonSide, y: footerTop, width: buttonSide, height: buttonSide)
            expandButtonRect = NSRect(x: menuButtonRect.minX - 4 - buttonSide, y: footerTop, width: buttonSide, height: buttonSide)
        } else {
            expandButtonRect = NSRect(x: trailingEdge - buttonSide, y: footerTop, width: buttonSide, height: buttonSide)
        }

        if !drawer.hint.isEmpty {
            let hintFont = font(theme.labelFontFace, max(10, theme.fontPoint * 0.62))
            var hintCT = CTLineCreateWithAttributedString(NSAttributedString(string: drawer.hint, attributes: [
                .font: hintFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): nsColor(theme.commentTextColor).cgColor
            ]))
            let maxHintWidth = max(40, expandButtonRect.minX - (insetX + 2) - 8)
            if CTLineGetTypographicBounds(hintCT, nil, nil, nil) > maxHintWidth {
                let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                    .font: hintFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): nsColor(theme.commentTextColor).cgColor
                ]))
                hintCT = CTLineCreateTruncatedLine(hintCT, maxHintWidth, .end, ellipsis) ?? hintCT
            }
            let hintY = footerTop + (buttonSide - ceil(hintFont.ascender - hintFont.descender)) / 2 + hintFont.ascender
            hintLine = (hintCT, NSPoint(x: insetX + 2, y: hintY))
        }

        let bottom = footerTop + buttonSide
        let totalWidth = insetX + bodyWidth + (scrolls ? 10 : 0) + insetX
        contentSize = NSSize(width: ceil(totalWidth), height: ceil(bottom + insetY))
    }
}
