public import Foundation

/// 输入图层: text committed by the engine waits here — shown at the cursor as underlined
/// (marked) text — until the user confirms it, the auto-commit delay passes, or an action
/// (polish, translate…) replaces it. Pure state; the input method renders and applies it.
public struct DraftBuffer: Sendable, Equatable {
    /// Long marked text is expensive for clients; past this the oldest part is committed.
    public static let maxLength = 300

    public private(set) var text = ""
    /// Only the contiguous suffix after the last raw commit may enter recent text.
    fileprivate var excludedPrefixLength = 0

    public init() {}

    public var isEmpty: Bool { text.isEmpty }

    /// Appends committed text. Returns text that must be inserted into the app first when
    /// the draft would grow past `maxLength`.
    public mutating func append(_ addition: String, includeInRecent: Bool = true) -> String? {
        guard text.utf16.count + addition.utf16.count > Self.maxLength, !text.isEmpty else {
            text += addition
            if !includeInRecent { excludedPrefixLength = text.count }
            return nil
        }
        let overflow = text
        text = addition
        excludedPrefixLength = includeInRecent ? 0 : text.count
        return overflow
    }

    /// Removes the last character; false when there was nothing to remove.
    public mutating func deleteBackward() -> Bool {
        guard !text.isEmpty else { return false }
        text.removeLast()
        excludedPrefixLength = min(excludedPrefixLength, text.count)
        return true
    }

    /// Empties the draft and returns what it held.
    public mutating func take() -> String {
        defer { self = DraftBuffer() }
        return text
    }

    public mutating func replace(with newText: String) {
        text = newText
        excludedPrefixLength = 0
    }

    /// What a key does while a draft is pending and nothing is being composed.
    public enum KeyDecision: Sendable, Equatable {
        /// Put the draft into the app; the key is consumed (Return, Esc).
        case commit
        /// Put the draft into the app, then let the app have the key (arrows, Tab, ⌘ / ⌃ shortcuts).
        case commitAndPass
        case deleteBackward
        /// An ordinary key: the engine sees it first.
        case toEngine
    }

    public static func decision(keyCode: UInt16, command: Bool, control: Bool) -> KeyDecision {
        if command || control { return .commitAndPass }
        switch keyCode {
        case 36, 76, 53: return .commit                                   // Return, Enter, Esc
        case 51: return .deleteBackward                                   // ⌫
        case 48, 123, 124, 125, 126, 115, 116, 117, 119, 121:             // Tab, arrows, Home, PgUp, ⌦, End, PgDn
            return .commitAndPass
        default: return .toEngine
        }
    }

    /// Whether `text` may open a draft: words (汉字 or Latin letters). A space, digits or
    /// punctuation on their own go straight to the app; once a draft is open they join it.
    public static func opensDraft(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let value = scalar.value
            return (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value) || (0x20000...0x2EBEF).contains(value)
                || (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value)
        }
    }

    /// Apps where the layer stays off even when enabled: English-first apps (terminals,
    /// editors, launchers — their keys must reach the app at once) and password managers.
    public static func isExempt(appStartsInEnglish: Bool, bundleID: String?, secureInput: Bool) -> Bool {
        if secureInput || appStartsInEnglish { return true }
        if let bundleID, UsageStatsStore.excludedApps.contains(bundleID) { return true }
        return false
    }
}

/// What the input method just put into the current text field, kept in memory so an AI
/// action can work on "what I just typed" without a selection. It is only a hint: before
/// anything is replaced, the text is read back from the app and must match.
public struct RecentText: Sendable, Equatable {
    public static let maxLength = 500

    public private(set) var text = ""

    public init() {}

    public mutating func append(_ draft: DraftBuffer) {
        guard draft.excludedPrefixLength > 0 else { return append(draft.text) }
        reset()
        append(String(draft.text.dropFirst(draft.excludedPrefixLength)))
    }

    public mutating func append(_ addition: String) {
        text += addition
        if text.utf16.count > Self.maxLength {
            // Keep the tail; cut on a character boundary.
            var tail = Substring(text)
            while tail.utf16.count > Self.maxLength { tail = tail.dropFirst() }
            text = String(tail)
        }
    }

    public mutating func deleteBackward() { if !text.isEmpty { text.removeLast() } }
    public mutating func reset() { text = "" }

    /// The range the text should occupy when the caret sits right after it.
    public func range(caretAt location: Int) -> NSRange? {
        let length = text.utf16.count
        guard length > 0, location != NSNotFound, location >= length else { return nil }
        return NSRange(location: location - length, length: length)
    }
}

/// The only text an explicit action may read and replace.
public enum TextActionTarget: Sendable, Equatable {
    case draft(String)
    case range(NSRange, String)

    public var text: String {
        switch self {
        case let .draft(text), let .range(_, text): text
        }
    }

    public enum Commit: Sendable, Equatable {
        case none
        case rejected
        case unverified
        case candidate(String)
    }

    public static func resolve(commit: Commit, draft: String, recent: RecentText,
                               selected: @autoclosure () -> NSRange, read: (NSRange) -> String?) -> Self? {
        switch commit {
        case .rejected, .unverified:
            return nil
        case let .candidate(text):
            // A composing action owns only the new suffix. Never fall back on a failed read.
            let caret = selected()
            let length = text.utf16.count
            guard length > 0, caret.location != NSNotFound, caret.length == 0, caret.location >= length else { return nil }
            let range = NSRange(location: caret.location - length, length: length)
            guard read(range) == text else { return nil }
            return .range(range, text)
        case .none:
            if !draft.isEmpty { return .draft(draft) }
            let selection = selected()
            if selection.location != NSNotFound, selection.length > 0,
               let text = read(selection), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .range(selection, text)
            }
            if let range = recent.range(caretAt: selection.location), read(range) == recent.text,
               !recent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .range(range, recent.text)
            }
            return nil
        }
    }
}
