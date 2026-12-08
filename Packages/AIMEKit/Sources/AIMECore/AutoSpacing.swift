/// Stateless spacing between Han ideographs and ASCII letters or digits, driven by
/// the actual insertion boundary rather than commit history.
public enum AutoSpacing: Sendable {
    /// True for CJK unified and compatibility ideographs (including Extensions A–I).
    public static func isHan(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        switch value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    /// True for single-scalar ASCII digits and Latin letters (`0-9`, `A-Z`, `a-z`).
    /// Rejects multi-scalar sequences such as keycap emoji (`1️⃣`).
    public static func isASCIIWord(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let value = character.unicodeScalars.first?.value else {
            return false
        }
        switch value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        default:
            return false
        }
    }

    /// True when a space belongs between `left` and `right` (Han ↔ ASCII word).
    public static func needsSpace(between left: Character?, and right: Character?) -> Bool {
        guard let left, let right else { return false }
        return (isHan(left) && isASCIIWord(right)) || (isASCIIWord(left) && isHan(right))
    }

    /// True when `text` contains a character that can trigger spacing. Plain spaces
    /// and punctuation return false so direct keys skip client context reads when no
    /// trailing automatic space is pending.
    public static func mayInsertSpace(for text: String) -> Bool {
        text.contains { isHan($0) || isASCIIWord($0) }
    }

    /// Formats `text` with spaces at Han ↔ ASCII-word boundaries, including against
    /// `left` and `right` characters around the insertion range.
    public static func format(_ text: String, left: Character? = nil, right: Character? = nil) -> String {
        guard !text.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count + 2)
        var previous = left
        for character in text {
            if needsSpace(between: previous, and: character) { result.append(" ") }
            result.append(character)
            previous = character
        }
        if needsSpace(between: previous, and: right) { result.append(" ") }
        return result
    }

    /// True when formatting appended a trailing space that was not in `input`.
    public static func hasGeneratedTrailingSpace(input: String, output: String) -> Bool {
        output.hasSuffix(" ") && !input.hasSuffix(" ")
    }

    /// Replacement when deleting the character immediately before an automatic
    /// trailing space: keep one space only if the newly adjacent characters still
    /// form a Han ↔ ASCII-word boundary.
    public static func deletionReplacement(left: Character?, right: Character?) -> String {
        needsSpace(between: left, and: right) ? " " : ""
    }
}
