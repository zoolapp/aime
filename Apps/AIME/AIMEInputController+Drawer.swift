import AIMECore
import AIMEPanel
import AppKit
import InputMethodKit
import RimeKit

struct CandidateDrawerSession {
    var candidates: [RimeCandidate]
    var widths: [Double]
    var gap: Double
    var labelReserve: Double
    var bodyWidth: Double
    var maxPerRow: Int
    var drawer: CandidateDrawer
}

/// Expandable multi-row scrollable candidate drawer (多行卷轴候选窗).
/// Expands from the default single-row horizontal bar via ↓ or clicking `chevron.down`.
extension AIMEInputController {
    static let drawerBatchSize = 80
    static let drawerMaxCandidates = 1000

    var drawerEnabled: Bool {
        engine.panel.theme.layout == .linear && engine.panel.theme.horizontalStyle == .drawer
    }

    func openCandidateDrawer(client: (any IMKTextInput)?, stepDown: Bool) -> Bool {
        guard isComposing, let session = liveSession, drawerEnabled else { return false }
        let requestedIndex = max(
            0, compositionContext.pageNumber * max(1, compositionContext.pageSize) + compositionContext.highlightedIndex
        )
        let fetchLimit = min(Self.drawerMaxCandidates, max(Self.drawerBatchSize, requestedIndex + Self.drawerBatchSize))
        let batch = session.fetchCandidates(from: 0, limit: fetchLimit)
        guard batch.candidates.count > 1 else { return false }

        let targetClient = client ?? textClient
        let cursor = cursorRect(client: targetClient)
        let screenWidth = (NSScreen.screens.first { $0.frame.contains(cursor.origin) } ?? NSScreen.main)?.visibleFrame.width ?? 1440
        let themeLimit = engine.panel.theme.maxWidth
        let maxContentWidth = floor(min(themeLimit > 0 ? themeLimit : .greatestFiniteMagnitude, screenWidth * 0.6))

        let view = engine.panel.view
        let bodyWidth = view.drawerBodyWidth(maxContentWidth: maxContentWidth)
        let panelCandidates = batch.candidates.map { PanelState.Candidate(label: "", text: $0.text, comment: $0.comment) }
        let measured = view.measureDrawerCandidates(panelCandidates, bodyWidth: bodyWidth)
        let configured = compositionContext.pageSize
        let maxPerRow = configured > 0 ? min(CandidateDrawer.maxItemsPerRow, configured) : CandidateDrawer.maxItemsPerRow
        let rows = CandidateDrawer.packRows(
            widths: measured.widths, maxRowWidth: Double(bodyWidth), gap: measured.gap, maxPerRow: maxPerRow
        )
        let hasMore = batch.hasMore && batch.candidates.count < Self.drawerMaxCandidates
        guard rows.count > 1 || hasMore else { return false }

        let startIndex = min(batch.candidates.count - 1, requestedIndex)
        var drawer = CandidateDrawer(rows: rows, highlightedIndex: startIndex, hasMore: hasMore)
        if stepDown, drawer.highlightedPosition.row == 0, drawer.rows.count > 1 {
            _ = drawer.moveDown()
        }

        engine.cancelStatus()
        candidateDrawer = CandidateDrawerSession(
            candidates: batch.candidates,
            widths: measured.widths,
            gap: measured.gap,
            labelReserve: measured.labelReserve,
            bodyWidth: Double(bodyWidth),
            maxPerRow: maxPerRow,
            drawer: drawer
        )
        loadMoreDrawerCandidatesIfNeeded()

        if let activeIndex = candidateDrawer?.drawer.highlightedIndex {
            session.highlightCandidate(at: activeIndex)
            compositionContext = session.context()
            syncDrawerMarkedText(client: targetClient)
        }
        showCandidateDrawer(client: targetClient, transition: .morph)
        return true
    }

    func closeCandidateDrawer(client: (any IMKTextInput)?, restorePanel: Bool = true) {
        guard candidateDrawer != nil else { return }
        candidateDrawer = nil
        guard restorePanel, ownsPanel, isComposing, quickMenu == nil, polish == nil else { return }
        engine.panel.pendingTransition = .fade
        sync(client: client ?? textClient)
    }

    func handleDrawerKey(_ event: NSEvent, client: (any IMKTextInput)?) -> Bool {
        guard candidateDrawer != nil else { return false }
        let plainModifiers = event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])

        if event.keyCode == 53, plainModifiers { // Esc collapses drawer
            closeCandidateDrawer(client: client)
            return true
        }
        guard plainModifiers else {
            candidateDrawer = nil
            return false
        }

        // Digits 1...9 select directly from the active highlighted row.
        if let chars = event.charactersIgnoringModifiers, chars.count == 1,
           let scalar = chars.unicodeScalars.first, (49...57).contains(scalar.value) {
            if let index = candidateDrawer?.drawer.candidateIndex(forDigit: Int(scalar.value - 48)) {
                selectDrawerCandidate(at: index, client: client)
            }
            return true
        }
        if let move = drawerNavigationMove(for: event) {
            return applyDrawerMove(move, client: client)
        }
        if [49, 36, 76].contains(event.keyCode) { // Space, Return, Keypad Enter -> commit highlighted
            if let index = candidateDrawer?.drawer.highlightedIndex {
                selectDrawerCandidate(at: index, client: client)
                return true
            }
        }
        candidateDrawer = nil
        return false
    }

    private func drawerNavigationMove(for event: NSEvent) -> ((inout CandidateDrawer) -> CandidateDrawer.MoveResult)? {
        if event.charactersIgnoringModifiers == "-" { return { $0.pageUp() } }
        if event.charactersIgnoringModifiers == "=" { return { $0.pageDown() } }
        switch event.keyCode {
        case 123: return { $0.moveLeft() }
        case 124: return { $0.moveRight() }
        case 126: return { $0.moveUp() }
        case 125: return { $0.moveDown() }
        case 116: return { $0.pageUp() }
        case 121: return { $0.pageDown() }
        default: return nil
        }
    }

    private func applyDrawerMove(_ move: (inout CandidateDrawer) -> CandidateDrawer.MoveResult, client: (any IMKTextInput)?) -> Bool {
        guard var sessionState = candidateDrawer else { return false }
        let result = move(&sessionState.drawer)
        candidateDrawer = sessionState
        switch result {
        case .collapse:
            closeCandidateDrawer(client: client)
            return true
        case .unchanged:
            return true
        case let .moved(index):
            loadMoreDrawerCandidatesIfNeeded()
            if let rimeSession = liveSession {
                rimeSession.highlightCandidate(at: index)
                compositionContext = rimeSession.context()
                syncDrawerMarkedText(client: client)
            }
            showCandidateDrawer(client: client, transition: .none)
            return true
        }
    }

    func scrollCandidateDrawer(rows delta: Int) {
        guard ownsPanel, delta != 0, var sessionState = candidateDrawer else { return }
        guard sessionState.drawer.scrollRows(delta) else { return }
        candidateDrawer = sessionState
        loadMoreDrawerCandidatesIfNeeded()
        if let activeIndex = candidateDrawer?.drawer.highlightedIndex, let rimeSession = liveSession {
            rimeSession.highlightCandidate(at: activeIndex)
            compositionContext = rimeSession.context()
            syncDrawerMarkedText(client: textClient)
        }
        showCandidateDrawer(client: textClient, transition: .none)
    }

    func selectDrawerVisibleItem(_ visibleIndex: Int) {
        guard ownsPanel, let sessionState = candidateDrawer else { return }
        var remaining = visibleIndex
        for rowIdx in sessionState.drawer.visibleRowRange {
            let range = sessionState.drawer.rows[rowIdx].range
            if remaining < range.count {
                selectDrawerCandidate(at: range.lowerBound + remaining, client: textClient)
                return
            }
            remaining -= range.count
        }
    }

    func selectDrawerCandidate(at globalIndex: Int, client: (any IMKTextInput)?) {
        candidateDrawer = nil
        guard let rimeSession = liveSession else { return }
        rimeSession.selectCandidate(at: globalIndex)
        sync(client: client ?? textClient)
    }

    func loadMoreDrawerCandidatesIfNeeded() {
        guard let rimeSession = liveSession else { return }
        while var sessionState = candidateDrawer,
              sessionState.drawer.needsMoreCandidates,
              sessionState.candidates.count < Self.drawerMaxCandidates {
            let remainingCapacity = Self.drawerMaxCandidates - sessionState.candidates.count
            let limit = min(Self.drawerBatchSize, remainingCapacity)
            let batch = rimeSession.fetchCandidates(from: sessionState.candidates.count, limit: limit)
            guard !batch.candidates.isEmpty else {
                sessionState.drawer.updateRows(sessionState.drawer.rows, hasMore: false)
                candidateDrawer = sessionState
                break
            }
            let newPanelItems = batch.candidates.map { PanelState.Candidate(label: "", text: $0.text, comment: $0.comment) }
            let measured = engine.panel.view.measureDrawerCandidates(newPanelItems, bodyWidth: CGFloat(sessionState.bodyWidth))
            sessionState.candidates.append(contentsOf: batch.candidates)
            sessionState.widths.append(contentsOf: measured.widths)
            let hasMore = batch.hasMore && sessionState.candidates.count < Self.drawerMaxCandidates
            let packed = CandidateDrawer.packRows(
                widths: sessionState.widths,
                maxRowWidth: sessionState.bodyWidth,
                gap: sessionState.gap,
                maxPerRow: sessionState.maxPerRow
            )
            sessionState.drawer.updateRows(packed, hasMore: hasMore)
            candidateDrawer = sessionState
            if !batch.hasMore { break }
        }
    }

    func showCandidateDrawer(client: (any IMKTextInput)?, transition: CandidatePanel.Transition) {
        guard let sessionState = candidateDrawer else { return }
        let drawer = sessionState.drawer
        let visibleRange = drawer.visibleRowRange
        let activePos = drawer.highlightedPosition
        let activeRelativeRow = activePos.row - visibleRange.lowerBound

        var visibleRows: [[PanelState.Candidate]] = []
        visibleRows.reserveCapacity(visibleRange.count)
        var flatHighlightedIndex = 0
        var runningCount = 0

        for rowIdx in visibleRange {
            let range = drawer.rows[rowIdx].range
            let isActive = rowIdx == activePos.row
            var rowItems: [PanelState.Candidate] = []
            rowItems.reserveCapacity(range.count)
            for (colOffset, candidateIdx) in range.enumerated() {
                let c = sessionState.candidates[candidateIdx]
                let label = isActive ? "\(colOffset + 1)" : ""
                if isActive, colOffset == activePos.column {
                    flatHighlightedIndex = runningCount
                }
                rowItems.append(PanelState.Candidate(label: label, text: c.text, comment: c.comment))
                runningCount += 1
            }
            visibleRows.append(rowItems)
        }

        let composition = compositionContext.composition
        let start = composition.utf16Offset(ofUTF8: composition.selectionStart)
        let end = composition.utf16Offset(ofUTF8: composition.selectionEnd)
        var state = PanelState(
            preedit: composition.preedit,
            preeditSelection: NSRange(location: start, length: max(0, end - start)),
            highlightedIndex: flatHighlightedIndex
        )
        let rangeHint = sessionState.maxPerRow == 1 ? "1" : "1-\(sessionState.maxPerRow)"
        state.drawer = PanelState.Drawer(
            rows: visibleRows,
            highlightedRow: activeRelativeRow,
            highlightedColumn: activePos.column,
            visibleRows: drawer.visibleRows,
            firstRow: drawer.firstRow,
            totalRows: drawer.rows.count,
            hasMore: drawer.hasMore,
            bodyWidth: sessionState.bodyWidth,
            labelReserveWidth: sessionState.labelReserve,
            showsMenuButton: engine.features.panelMenuButton,
            hint: "\(rangeHint) 选当前行 · 空格上屏 · Esc 收起"
        )

        let view = engine.panel.view
        view.onMenu = { [weak self] in self?.openMenu(client: nil) }
        view.onSelect = { [weak self] index in self?.selectDrawerVisibleItem(index) }
        view.onScrollRows = { [weak self] delta in self?.scrollCandidateDrawer(rows: delta) }
        view.onToggleExpand = { [weak self] in self?.closeCandidateDrawer(client: nil) }
        view.onPage = nil
        view.forcePreedit = !(appOptions.inline ?? engine.panel.theme.inlinePreedit)
        engine.panel.show(state, at: cursorRect(client: client), transition: transition)
    }

    private func syncDrawerMarkedText(client: (any IMKTextInput)?) {
        guard let client = client ?? textClient, isComposing else { return }
        let theme = engine.panel.theme
        let inline = appOptions.inline ?? theme.inlinePreedit
        let draftPrefix = draft.text
        let draftLength = draftPrefix.utf16.count
        let showsPreview = theme.inlineCandidate && compositionContext.commitTextPreview != nil
        let preedit = showsPreview ? compositionContext.commitTextPreview! : compositionContext.composition.preedit
        let body = inline ? preedit : " "
        let display = draftPrefix + body
        let caret = draftLength + (!inline ? 0
            : showsPreview ? body.utf16.count
            : min(compositionContext.composition.utf16Offset(ofUTF8: compositionContext.composition.cursorPosition), body.utf16.count))
        let attributed = markedText(
            display,
            converted: draftLength + (showsPreview ? body.utf16.count
                : compositionContext.composition.utf16Offset(ofUTF8: compositionContext.composition.selectionStart)),
            selectedEnd: draftLength + (showsPreview ? body.utf16.count
                : compositionContext.composition.utf16Offset(ofUTF8: compositionContext.composition.selectionEnd))
        )
        client.setMarkedText(
            attributed,
            selectionRange: NSRange(location: caret, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        hasMarkedText = true
    }
}
