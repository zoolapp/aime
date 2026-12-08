import Foundation
import Testing
@testable import AIMECore

struct AutoSpacingTests {
    @Test func classifiesHanAndASCIIWordCharacters() {
        #expect(AutoSpacing.isHan("中"))
        #expect(AutoSpacing.isHan("㐀"))        // CJK Extension A
        #expect(AutoSpacing.isHan("豈"))        // CJK Compatibility Ideograph
        #expect(AutoSpacing.isHan("𠀀"))        // CJK Extension B (supplementary plane)
        #expect(!AutoSpacing.isHan("a"))
        #expect(!AutoSpacing.isHan("3"))
        #expect(!AutoSpacing.isHan("，"))
        #expect(!AutoSpacing.isHan("。"))
        #expect(!AutoSpacing.isHan(" "))
        #expect(!AutoSpacing.isHan("😀"))

        #expect(AutoSpacing.isASCIIWord("0"))
        #expect(AutoSpacing.isASCIIWord("9"))
        #expect(AutoSpacing.isASCIIWord("A"))
        #expect(AutoSpacing.isASCIIWord("Z"))
        #expect(AutoSpacing.isASCIIWord("a"))
        #expect(AutoSpacing.isASCIIWord("z"))
        #expect(!AutoSpacing.isASCIIWord("中"))
        #expect(!AutoSpacing.isASCIIWord("-"))
        #expect(!AutoSpacing.isASCIIWord("."))
        #expect(!AutoSpacing.isASCIIWord(" "))
        #expect(!AutoSpacing.isASCIIWord("1️⃣")) // multi-scalar keycap emoji
        #expect(!AutoSpacing.isASCIIWord("Ａ"))   // full-width Latin
    }

    @Test func detectsBoundariesOnlyBetweenHanAndASCIIWord() {
        #expect(AutoSpacing.needsSpace(between: "中", and: "A"))
        #expect(AutoSpacing.needsSpace(between: "中", and: "3"))
        #expect(AutoSpacing.needsSpace(between: "A", and: "中"))
        #expect(AutoSpacing.needsSpace(between: "3", and: "中"))
        #expect(AutoSpacing.needsSpace(between: "𠀀", and: "x"))

        #expect(!AutoSpacing.needsSpace(between: nil, and: "中"))
        #expect(!AutoSpacing.needsSpace(between: "中", and: nil))
        #expect(!AutoSpacing.needsSpace(between: "中", and: "文"))
        #expect(!AutoSpacing.needsSpace(between: "a", and: "b"))
        #expect(!AutoSpacing.needsSpace(between: "a", and: "3"))
        #expect(!AutoSpacing.needsSpace(between: "中", and: " "))
        #expect(!AutoSpacing.needsSpace(between: " ", and: "a"))
        #expect(!AutoSpacing.needsSpace(between: "中", and: "，"))
        #expect(!AutoSpacing.needsSpace(between: "，", and: "a"))
        #expect(!AutoSpacing.needsSpace(between: "a", and: "。"))
        #expect(!AutoSpacing.needsSpace(between: "中", and: "("))
        #expect(!AutoSpacing.needsSpace(between: ")", and: "中"))
        #expect(!AutoSpacing.needsSpace(between: "中", and: "1️⃣"))
    }

    @Test func formatsMixedTextAndContextBoundaries() {
        #expect(AutoSpacing.format("").isEmpty)
        #expect(AutoSpacing.format("中文") == "中文")
        #expect(AutoSpacing.format("Apple123") == "Apple123")
        #expect(AutoSpacing.format("买了3个Apple产品") == "买了 3 个 Apple 产品")
        #expect(AutoSpacing.format("iOS18系统") == "iOS18 系统")
        #expect(AutoSpacing.format("第1版v2.0发布") == "第 1 版 v2.0 发布")
        #expect(AutoSpacing.format("已经 有 1 个 Apple 了") == "已经 有 1 个 Apple 了")
        #expect(AutoSpacing.format("https://aime.zool.app") == "https://aime.zool.app")
        #expect(AutoSpacing.format("邮箱test@example.com") == "邮箱 test@example.com")
        #expect(AutoSpacing.format("价格¥100元") == "价格¥100 元")
        #expect(AutoSpacing.format("（Apple）") == "（Apple）")
        #expect(AutoSpacing.format("你好，world！") == "你好，world！")
    }

    @Test func formatsSequentialMixedCommitFlow() {
        // Simulates typing: 买了 -> 3 -> 个 -> A -> p -> p -> l -> e -> 产品
        var document = ""
        for step in ["买了", "3", "个", "A", "p", "p", "l", "e", "产品"] {
            document += AutoSpacing.format(step, left: document.last)
        }
        #expect(document == "买了 3 个 Apple 产品")
    }

    @Test func formatsInsertionInMiddleOfChineseText() {
        // Typing inside "中|文":
        let first = AutoSpacing.format("a", left: "中", right: "文")
        #expect(first == " a ")
        #expect(AutoSpacing.hasGeneratedTrailingSpace(input: "a", output: first))

        // Continuing with "b" while replacing the generated trailing space:
        let second = AutoSpacing.format("b", left: "a", right: "文")
        #expect(second == "b ")
        #expect(AutoSpacing.hasGeneratedTrailingSpace(input: "b", output: second))

        // Typing punctuation replaces the generated trailing space without adding one:
        let punct = AutoSpacing.format(",", left: "b", right: "文")
        #expect(punct == ",")
        #expect(!AutoSpacing.hasGeneratedTrailingSpace(input: ",", output: punct))

        // Explicit space is not treated as an automatic trailing space:
        let space = AutoSpacing.format(" ", left: "b", right: "文")
        #expect(space == " ")
        #expect(!AutoSpacing.hasGeneratedTrailingSpace(input: " ", output: space))
    }

    @Test func deletionReplacementPreservesOnlyNeededBoundarySpace() {
        // Deleting "b" in "中 ab |文" leaves "a" next to "文": keep one space.
        #expect(AutoSpacing.deletionReplacement(left: "a", right: "文") == " ")
        // Deleting "a" in "中 a |文" leaves " " next to "文": drop trailing space.
        #expect(AutoSpacing.deletionReplacement(left: " ", right: "文").isEmpty)
        // Deleting "a" in "中|a |文" with no left char or Han on both sides: drop space.
        #expect(AutoSpacing.deletionReplacement(left: "中", right: "文").isEmpty)
        #expect(AutoSpacing.deletionReplacement(left: nil, right: "文").isEmpty)
    }

    @Test func skipsContextLookupForNonSpacingDirectText() {
        #expect(AutoSpacing.mayInsertSpace(for: "a"))
        #expect(AutoSpacing.mayInsertSpace(for: "3"))
        #expect(AutoSpacing.mayInsertSpace(for: "中"))
        #expect(AutoSpacing.mayInsertSpace(for: "𠀀"))
        #expect(!AutoSpacing.mayInsertSpace(for: " "))
        #expect(!AutoSpacing.mayInsertSpace(for: ","))
        #expect(!AutoSpacing.mayInsertSpace(for: "("))
        #expect(!AutoSpacing.mayInsertSpace(for: "，"))
        #expect(!AutoSpacing.mayInsertSpace(for: "1️⃣"))
    }

    @Test func catalogRegistersAutoSpacingDisabledByDefault() throws {
        let setting = try #require(SettingCatalog.bundled.setting("general.auto_spacing"))
        #expect(setting.group == "general")
        #expect(setting.file == "frontend")
        #expect(setting.keypath == "auto_spacing")
        #expect(setting.type == .bool)
        #expect(setting.default == .bool(false))
    }
}
