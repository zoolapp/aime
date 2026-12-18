@testable import AIMECore
@testable import AIMEPanel
import AppKit
import Testing

struct CandidateDrawerPanelTests {
    @MainActor
    @Test func expandButtonShowsInLinearAndHidesInStacked() throws {
        let view = CandidateView()
        view.theme = PanelTheme(frontend: PanelTests.frontend, dark: false)

        var linear = PanelState.sample
        linear.showsExpandButton = true
        linear.showsMenuButton = true
        view.state = linear
        view.frame = NSRect(origin: .zero, size: view.fittingContentSize)
        #expect(view.expandButtonFrame != .zero)
        #expect(view.menuButtonFrame != .zero)
        #expect(view.expandButtonFrame.maxX <= view.menuButtonFrame.minX)

        var toggled = 0
        view.onToggleExpand = { toggled += 1 }
        let point = view.convert(NSPoint(x: view.expandButtonFrame.midX, y: view.expandButtonFrame.midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: point, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        view.mouseUp(with: click)
        #expect(toggled == 1)

        var frontend = PanelTests.frontend
        frontend.set("stacked", at: "style/aime/candidate_list_layout")
        view.theme = PanelTheme(frontend: frontend, dark: false)
        view.frame = NSRect(origin: .zero, size: view.fittingContentSize)
        #expect(view.expandButtonFrame == .zero)
    }

    @MainActor
    @Test func drawerHandlesClicksCollapseAndWheelScrolling() throws {
        let view = CandidateView()
        view.theme = PanelTheme(frontend: PanelTests.frontend, dark: false)
        let bodyWidth = view.drawerBodyWidth(maxContentWidth: 460)
        let candidates = (1...12).map { PanelState.Candidate(label: "", text: "候选词\($0)") }
        let measured = view.measureDrawerCandidates(candidates, bodyWidth: bodyWidth)
        let rowItems = (0..<2).map { row in
            (0..<4).map { col in
                let idx = row * 4 + col
                return PanelState.Candidate(label: row == 0 ? "\(col + 1)" : "", text: candidates[idx].text)
            }
        }
        var drawerState = PanelState(preedit: "hou xuan", highlightedIndex: 1)
        drawerState.drawer = PanelState.Drawer(
            rows: rowItems, highlightedRow: 0, highlightedColumn: 1, visibleRows: 2,
            firstRow: 0, totalRows: 4, hasMore: true,
            bodyWidth: Double(bodyWidth), labelReserveWidth: measured.labelReserve, showsMenuButton: true
        )
        view.state = drawerState
        let drawerSize = view.fittingContentSize
        view.frame = NSRect(origin: .zero, size: drawerSize)
        #expect(drawerSize.width <= Double(bodyWidth) + 40)
        #expect(view.scrollThumbFrame != nil)
        #expect(view.expandButtonFrame != .zero)
        #expect(view.itemFrames.count == 8)

        var selectedIndex: Int?
        view.onSelect = { selectedIndex = $0 }
        let fifthFrame = view.itemFrames[5]
        let fifthPoint = view.convert(NSPoint(x: fifthFrame.midX, y: fifthFrame.midY), to: nil)
        let clickItem = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: fifthPoint, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        view.mouseUp(with: clickItem)
        #expect(selectedIndex == 5)

        var collapsed = 0
        view.onToggleExpand = { collapsed += 1 }
        let collapsePoint = view.convert(NSPoint(x: view.expandButtonFrame.midX, y: view.expandButtonFrame.midY), to: nil)
        let clickCollapse = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: collapsePoint, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        view.mouseUp(with: clickCollapse)
        #expect(collapsed == 1)

        var scrolledRows: [Int] = []
        view.onScrollRows = { scrolledRows.append($0) }
        let scrollCG = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0))
        let scrollEvent = try #require(NSEvent(cgEvent: scrollCG))
        view.scrollWheel(with: scrollEvent)
        #expect(!scrolledRows.isEmpty && scrolledRows[0] > 0)
    }

    @MainActor
    @Test func scrollThumbStaysWithinTrackOnLargeLists() throws {
        let view = CandidateView()
        view.theme = PanelTheme(frontend: PanelTests.frontend, dark: false)
        let bodyWidth = view.drawerBodyWidth(maxContentWidth: 460)
        let rowItems = (0..<5).map { row in
            (0..<4).map { col in PanelState.Candidate(label: row == 0 ? "\(col + 1)" : "", text: "词\(row)-\(col)") }
        }
        var state = PanelState(preedit: "ci", highlightedIndex: 0)
        state.drawer = PanelState.Drawer(
            rows: rowItems, highlightedRow: 0, highlightedColumn: 0,
            visibleRows: 5, firstRow: 195, totalRows: 200, hasMore: false,
            bodyWidth: Double(bodyWidth), labelReserveWidth: 14
        )
        view.state = state
        let track = try #require(view.scrollTrackFrame)
        let thumb = try #require(view.scrollThumbFrame)
        #expect(thumb.minY >= track.minY)
        #expect(thumb.maxY <= track.maxY)
        #expect(thumb.height >= 12)
    }

    @MainActor
    @Test func drawerHeightDoesNotPolluteTallestCandidates() {
        let panel = CandidatePanel()
        panel.theme = PanelTheme(frontend: PanelTests.frontend, dark: false)
        panel.show(PanelState.sample, at: NSRect(x: 400, y: 600, width: 1, height: 18), transition: .none)
        let baselineHeight = panel.tallestCandidates

        let rows = (0..<5).map { _ in [PanelState.Candidate(label: "", text: "候选词")] }
        var drawerState = PanelState(preedit: "hou", highlightedIndex: 0)
        drawerState.drawer = PanelState.Drawer(
            rows: rows, highlightedRow: 0, highlightedColumn: 0,
            visibleRows: 5, firstRow: 0, totalRows: 5, hasMore: false,
            bodyWidth: 420, labelReserveWidth: 14
        )
        panel.show(drawerState, at: NSRect(x: 400, y: 600, width: 1, height: 18), transition: .none)
        #expect(panel.tallestCandidates == baselineHeight)
    }

    @MainActor
    @Test func measureDrawerDropsLabelsAcrossFormats() {
        let view = CandidateView()
        let item = [PanelState.Candidate(label: "1", text: "候选", comment: "cm")]
        for format in ["[label]. [candidate] [comment]", "%c. %@", "([label]) [candidate]"] {
            var frontend = PanelTests.frontend
            frontend.set(.string(format), at: "style/candidate_format")
            view.theme = PanelTheme(frontend: frontend, dark: false)
            let measured = view.measureDrawerCandidates(item, bodyWidth: 420)
            #expect(measured.widths.count == 1 && measured.widths[0] > measured.labelReserve)
            let rendered = view.candidateLine(item[0], highlighted: false, dropLabel: true).string
            #expect(!rendered.contains("1"))
            #expect(!rendered.hasPrefix("(") && !rendered.hasPrefix(")"))
        }
    }

    @MainActor
    @Test func drawerClampsLongPreeditWithinBodyWidth() {
        let view = CandidateView()
        var frontend = PanelTests.frontend
        frontend.set(false, at: "style/aime/inline_preedit")
        view.theme = PanelTheme(frontend: frontend, dark: false)
        let bodyWidth = view.drawerBodyWidth(maxContentWidth: 420)
        var state = PanelState(preedit: String(repeating: "chang pin yin ", count: 12), highlightedIndex: 0)
        state.drawer = PanelState.Drawer(
            rows: [[PanelState.Candidate(label: "1", text: "词"), PanelState.Candidate(label: "2", text: "组")]],
            highlightedRow: 0, highlightedColumn: 0,
            visibleRows: 5, firstRow: 0, totalRows: 1, hasMore: false,
            bodyWidth: Double(bodyWidth), labelReserveWidth: 14
        )
        view.state = state
        #expect(view.fittingContentSize.width <= bodyWidth + 40)
    }
}
