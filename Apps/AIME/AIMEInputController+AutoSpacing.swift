import AIMECore
import AppKit
import Carbon
import InputMethodKit

/// Boundary-based automatic spacing between Han ideographs and ASCII letters or digits.
extension AIMEInputController {
    var spacingEnabled: Bool {
        InputEngine.shared.autoSpacing && !IsSecureEventInputEnabled()
    }

    /// Backspace right after a generated trailing space removes the character before
    /// that space and keeps one space only if the newly adjacent characters still need it.
    func deleteBeforeAutomaticSpace(client: any IMKTextInput) -> Bool {
        let selection = client.selectedRange()
        guard spacingEnabled, let position = automaticRightSpace, position > 0,
              selection.location == position + 1, selection.length == 0,
              client.attributedSubstring(from: NSRange(location: position, length: 1))?.string == " " else {
            return false
        }
        guard let last = characterBefore(position, in: client, maxUnits: 4) else { return false }
        let start = max(0, position - String(last).utf16.count)
        let left = characterBefore(start, in: client)
        let right = characterAfter(position + 1, in: client)
        let output = AutoSpacing.deletionReplacement(left: left, right: right)
        client.insertText(output, replacementRange: NSRange(location: start, length: position + 1 - start))
        automaticRightSpace = output.isEmpty ? nil : start
        return true
    }

    /// Inserts a direct printable key with boundary spacing when needed.
    /// Returns nil when no change is required and `forceInsert` is false, so the host app
    /// handles the key natively (preserving auto-pairing, shortcuts, and terminal latency).
    func insertSpacedDirectTextIfNeeded(
        _ text: String,
        client: any IMKTextInput,
        forceInsert: Bool
    ) -> String? {
        guard spacingEnabled else { return nil }
        if !forceInsert, automaticRightSpace == nil, !AutoSpacing.mayInsertSpace(for: text) {
            return nil
        }
        let selection = client.selectedRange()
        var replacement: NSRange?
        if let position = automaticRightSpace, selection.location == position + 1,
           selection.length == 0,
           client.attributedSubstring(from: NSRange(location: position, length: 1))?.string == " " {
            replacement = NSRange(location: position, length: 1)
        }
        automaticRightSpace = nil
        let output = spacedText(text, client: client, replacing: replacement)
        if !forceInsert, replacement == nil, output == text {
            return nil
        }
        let start = replacement?.location ?? selection.location
        client.insertText(output, replacementRange: replacement ?? NSRange(location: NSNotFound, length: 0))
        if start != NSNotFound, AutoSpacing.hasGeneratedTrailingSpace(input: text, output: output) {
            automaticRightSpace = start + output.utf16.count - 1
        }
        return output
    }

    func spacedDraftText(_ text: String, client: (any IMKTextInput)?) -> String {
        guard spacingEnabled else { return text }
        if !draft.isEmpty { return AutoSpacing.format(text, left: draft.text.last) }
        return spacedText(text, client: client, includeRight: false)
    }

    func spacedText(
        _ text: String,
        client: (any IMKTextInput)?,
        includeRight: Bool = true,
        replacing: NSRange? = nil
    ) -> String {
        guard spacingEnabled, let client else { return text }
        let marked = client.markedRange()
        let selected = client.selectedRange()
        let range = replacing ?? (marked.location != NSNotFound && marked.length != NSNotFound && marked.length > 0
            ? marked : selected)
        guard range.location != NSNotFound, range.length != NSNotFound,
              range.location <= Int.max - range.length else { return AutoSpacing.format(text) }
        let left = characterBefore(range.location, in: client)
        let right = includeRight ? characterAfter(range.location + range.length, in: client) : nil
        return AutoSpacing.format(text, left: left, right: right)
    }

    private func characterBefore(_ location: Int, in client: any IMKTextInput, maxUnits: Int = 2) -> Character? {
        guard location > 0 else { return nil }
        let count = min(maxUnits, location)
        return client.attributedSubstring(from: NSRange(location: location - count, length: count))?.string.last
    }

    private func characterAfter(_ location: Int, in client: any IMKTextInput, maxUnits: Int = 2) -> Character? {
        let length = client.length()
        guard length != NSNotFound, location < length else { return nil }
        let count = min(maxUnits, length - location)
        return client.attributedSubstring(from: NSRange(location: location, length: count))?.string.first
    }
}
