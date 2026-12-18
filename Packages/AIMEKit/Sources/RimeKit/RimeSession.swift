import Foundation
internal import CRime

public struct RimeCandidate: Sendable, Hashable {
    public let text: String
    public let comment: String

    public init(text: String, comment: String = "") {
        self.text = text
        self.comment = comment
    }
}

public struct RimeCandidateBatch: Sendable, Equatable {
    public var candidates: [RimeCandidate]
    public var hasMore: Bool

    public init(candidates: [RimeCandidate] = [], hasMore: Bool = false) {
        self.candidates = candidates
        self.hasMore = hasMore
    }
}

/// Immutable copy of librime's composition + menu, safe to hand to UI code.
public struct RimeContextSnapshot: Sendable, Equatable {
    public struct Composition: Sendable, Equatable {
        public var preedit: String
        /// UTF-8 byte offsets as reported by librime.
        public var cursorPosition: Int
        public var selectionStart: Int
        public var selectionEnd: Int

        public init(preedit: String = "", cursorPosition: Int = 0, selectionStart: Int = 0, selectionEnd: Int = 0) {
            self.preedit = preedit
            self.cursorPosition = cursorPosition
            self.selectionStart = selectionStart
            self.selectionEnd = selectionEnd
        }

        /// What an abandoned composition leaves in the document (librime's `commit_code`):
        /// the keys as typed, or the confirmed text followed by the rest of the preedit
        /// without syllable separators ("你好shi jie" → "你好shijie").
        public func textOnLeave(input: String) -> String {
            let bytes = Array(preedit.utf8)
            let start = max(0, min(selectionStart, bytes.count))
            guard start > 0 else { return input }
            let confirmed = String(decoding: bytes[0..<start], as: UTF8.self)
            let rest = String(decoding: bytes[start...], as: UTF8.self).filter { !$0.isWhitespace }
            return confirmed + rest
        }

        /// Converts a UTF-8 byte offset into a UTF-16 offset for AppKit ranges.
        public func utf16Offset(ofUTF8 offset: Int) -> Int {
            let bytes = Array(preedit.utf8)
            let clamped = max(0, min(offset, bytes.count))
            return String(decoding: bytes[0..<clamped], as: UTF8.self).utf16.count
        }
    }

    public var composition: Composition
    public var candidates: [RimeCandidate]
    public var labels: [String]
    public var highlightedIndex: Int
    public var pageNumber: Int
    public var pageSize: Int
    public var isLastPage: Bool
    public var commitTextPreview: String?
    public var input: String

    public init(
        composition: Composition = .init(),
        candidates: [RimeCandidate] = [],
        labels: [String] = [],
        highlightedIndex: Int = 0,
        pageNumber: Int = 0,
        pageSize: Int = 0,
        isLastPage: Bool = true,
        commitTextPreview: String? = nil,
        input: String = ""
    ) {
        self.composition = composition
        self.candidates = candidates
        self.labels = labels
        self.highlightedIndex = highlightedIndex
        self.pageNumber = pageNumber
        self.pageSize = pageSize
        self.isLastPage = isLastPage
        self.commitTextPreview = commitTextPreview
        self.input = input
    }

    public var isComposing: Bool { !composition.preedit.isEmpty || !candidates.isEmpty }

    /// Compare against the snapshot from before the key. A matching menu entry
    /// (including an English word identical to the input) is a candidate.
    public func isRawCodeCommit(_ text: String) -> Bool {
        (text == input || text == composition.textOnLeave(input: input))
            && !candidates.contains { $0.text == text }
    }

    /// Only a confirmed prefix and a highlighted choice covering the rest of the
    /// preedit may make up the preview and the actual commit.
    public func confirmedActionCandidate(for text: String) -> String? {
        guard candidates.indices.contains(highlightedIndex), !candidates[highlightedIndex].text.isEmpty,
              composition.selectionEnd == composition.preedit.utf8.count,
              composition.selectionStart >= 0, composition.selectionStart < composition.selectionEnd,
              commitTextPreview == text, text != input || composition.selectionStart == 0,
              let prefix = String(validating: composition.preedit.utf8.prefix(composition.selectionStart), as: UTF8.self),
              prefix + candidates[highlightedIndex].text == text else { return nil }
        return text
    }
}

public struct RimeStatusSnapshot: Sendable, Equatable {
    public var schemaID: String
    public var schemaName: String
    public var isDisabled: Bool
    public var isComposing: Bool
    public var isASCIIMode: Bool
    public var isFullShape: Bool
    public var isSimplified: Bool
    public var isTraditional: Bool
    public var isASCIIPunct: Bool
}

/// One librime input session (one per client text field context).
@MainActor
public final class RimeSession {
    public let id: UInt
    private unowned let engine: RimeEngine
    private var api: UnsafeMutablePointer<RimeApi_stdbool> { engine.api }

    /// Set when the engine drops all sessions (cleanup / finalize). librime may reuse
    /// session ids afterwards, so a stale wrapper must never touch its old id again.
    public private(set) var isInvalidated = false

    init(id: RimeSessionId, engine: RimeEngine) {
        self.id = UInt(id)
        self.engine = engine
    }

    isolated deinit {
        if !isInvalidated { _ = api.pointee.destroy_session(RimeSessionId(id)) }
    }

    func invalidate() { isInvalidated = true }

    /// 0 is never a valid librime session, so calls on an invalidated wrapper are no-ops.
    private var sid: RimeSessionId { isInvalidated ? 0 : RimeSessionId(id) }

    public var isAlive: Bool { !isInvalidated && api.pointee.find_session(sid) }

    /// Feeds one key event. Returns true when librime consumed it.
    @discardableResult
    public func processKey(_ keycode: Int32, modifiers: Int32 = 0) -> Bool {
        api.pointee.process_key(sid, keycode, modifiers)
    }

    /// The frontend consumed a key between modifier press/release (menu or draft).
    /// A non-printable Super event clears ascii_composer's tap latch; standard RIME
    /// processors leave Super events alone, so it neither edits nor commits text.
    public func cancelModifierTap() {
        processKey(RimeKey.voidSymbol, modifiers: RimeKey.superMask)
    }

    /// Feeds a key sequence in librime notation, e.g. `"nihao{space}"`.
    @discardableResult
    public func simulate(keySequence: String) -> Bool {
        api.pointee.simulate_key_sequence(sid, keySequence)
    }

    /// Pops pending committed text, if any.
    public func consumeCommit() -> String? {
        var commit = RimeCommit()
        commit.data_size = Int32(MemoryLayout<RimeCommit>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_commit(sid, &commit) else { return nil }
        defer { _ = api.pointee.free_commit(&commit) }
        return commit.text.map { String(cString: $0) }
    }

    @discardableResult
    public func commitComposition() -> Bool { api.pointee.commit_composition(sid) }

    public func clearComposition() { api.pointee.clear_composition(sid) }

    public var input: String {
        api.pointee.get_input(sid).map { String(cString: $0) } ?? ""
    }

    public func context() -> RimeContextSnapshot {
        var ctx = RimeContext_stdbool()
        ctx.data_size = Int32(MemoryLayout<RimeContext_stdbool>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_context(sid, &ctx) else { return RimeContextSnapshot() }
        defer { _ = api.pointee.free_context(&ctx) }

        let composition = RimeContextSnapshot.Composition(
            preedit: ctx.composition.preedit.map { String(cString: $0) } ?? "",
            cursorPosition: Int(ctx.composition.cursor_pos),
            selectionStart: Int(ctx.composition.sel_start),
            selectionEnd: Int(ctx.composition.sel_end)
        )
        let menu = ctx.menu
        var candidates: [RimeCandidate] = []
        candidates.reserveCapacity(Int(menu.num_candidates))
        for index in 0..<Int(menu.num_candidates) {
            let candidate = menu.candidates[index]
            candidates.append(RimeCandidate(
                text: candidate.text.map { String(cString: $0) } ?? "",
                comment: candidate.comment.map { String(cString: $0) } ?? ""
            ))
        }

        var labels: [String] = []
        if let selectLabels = ctx.select_labels {
            for index in 0..<Int(menu.page_size) {
                guard let label = selectLabels[index] else { break }
                labels.append(String(cString: label))
            }
        } else if let keys = menu.select_keys {
            labels = String(cString: keys).map { String($0) }
        }
        if labels.count < candidates.count {
            labels += (labels.count..<candidates.count).map { String(($0 + 1) % 10) }
        }

        return RimeContextSnapshot(
            composition: composition,
            candidates: candidates,
            labels: labels,
            highlightedIndex: Int(menu.highlighted_candidate_index),
            pageNumber: Int(menu.page_no),
            pageSize: Int(menu.page_size),
            isLastPage: menu.is_last_page,
            commitTextPreview: ctx.commit_text_preview.map { String(cString: $0) },
            input: input
        )
    }

    public func status() -> RimeStatusSnapshot? {
        var status = RimeStatus_stdbool()
        status.data_size = Int32(MemoryLayout<RimeStatus_stdbool>.size - MemoryLayout<Int32>.size)
        guard api.pointee.get_status(sid, &status) else { return nil }
        defer { _ = api.pointee.free_status(&status) }
        return RimeStatusSnapshot(
            schemaID: status.schema_id.map { String(cString: $0) } ?? "",
            schemaName: status.schema_name.map { String(cString: $0) } ?? "",
            isDisabled: status.is_disabled,
            isComposing: status.is_composing,
            isASCIIMode: status.is_ascii_mode,
            isFullShape: status.is_full_shape,
            isSimplified: status.is_simplified,
            isTraditional: status.is_traditional,
            isASCIIPunct: status.is_ascii_punct
        )
    }

    public func setOption(_ name: String, _ value: Bool) { api.pointee.set_option(sid, name, value) }
    public func option(_ name: String) -> Bool { api.pointee.get_option(sid, name) }

    public func setProperty(_ name: String, _ value: String) { api.pointee.set_property(sid, name, value) }

    /// Streams up to `limit` candidates starting at global `startIndex`.
    public func fetchCandidates(from startIndex: Int, limit: Int) -> RimeCandidateBatch {
        guard !isInvalidated, let start = Int32(exactly: startIndex), start >= 0, limit > 0 else {
            return RimeCandidateBatch()
        }
        var iterator = RimeCandidateListIterator()
        guard api.pointee.candidate_list_from_index(sid, &iterator, start) else {
            return RimeCandidateBatch()
        }
        defer { api.pointee.candidate_list_end(&iterator) }

        var candidates: [RimeCandidate] = []
        candidates.reserveCapacity(min(limit, 256))
        var hasMore = false
        while api.pointee.candidate_list_next(&iterator) {
            if candidates.count >= limit {
                hasMore = true
                break
            }
            candidates.append(RimeCandidate(
                text: iterator.candidate.text.map { String(cString: $0) } ?? "",
                comment: iterator.candidate.comment.map { String(cString: $0) } ?? ""
            ))
        }
        return RimeCandidateBatch(candidates: candidates, hasMore: hasMore)
    }

    @discardableResult
    public func selectCandidate(at index: Int) -> Bool {
        guard index >= 0 else { return false }
        return api.pointee.select_candidate(sid, index)
    }

    @discardableResult
    public func highlightCandidate(at index: Int) -> Bool {
        guard index >= 0 else { return false }
        return api.pointee.highlight_candidate(sid, index)
    }

    @discardableResult
    public func deleteCandidate(at index: Int) -> Bool {
        guard index >= 0 else { return false }
        return api.pointee.delete_candidate(sid, index)
    }

    @discardableResult
    public func selectCandidate(onCurrentPage index: Int) -> Bool {
        api.pointee.select_candidate_on_current_page(sid, index)
    }

    @discardableResult
    public func highlightCandidate(onCurrentPage index: Int) -> Bool {
        api.pointee.highlight_candidate_on_current_page(sid, index)
    }

    @discardableResult
    public func deleteCandidate(onCurrentPage index: Int) -> Bool {
        api.pointee.delete_candidate_on_current_page(sid, index)
    }

    @discardableResult
    public func changePage(backward: Bool) -> Bool { api.pointee.change_page(sid, backward) }

    public var currentSchema: String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard api.pointee.get_current_schema(sid, &buffer, buffer.count) else { return nil }
        return String(nullTerminated: buffer)
    }

    @discardableResult
    public func selectSchema(_ schemaID: String) -> Bool { api.pointee.select_schema(sid, schemaID) }

    /// Label for an option state (e.g. "中" / "A" for ascii_mode) as defined in the schema's switches.
    public func stateLabel(option: String, state: Bool, abbreviated: Bool) -> String {
        let slice = api.pointee.get_state_label_abbreviated(sid, option, state, abbreviated)
        guard let str = slice.str, slice.length > 0 else { return "" }
        return str.withMemoryRebound(to: UInt8.self, capacity: slice.length) {
            String(decoding: UnsafeBufferPointer(start: $0, count: slice.length), as: UTF8.self)
        }
    }
}
