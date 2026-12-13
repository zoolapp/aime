import Foundation
import RimeKit
import Testing
@testable import AIMECore

struct DraftBufferTests {
    @Test func collectsCommitsAndOverflowsOldText() {
        var draft = DraftBuffer()
        let first = draft.append("今天")
        let second = draft.append("开会")
        #expect(first == nil && second == nil && draft.text == "今天开会")
        let removed = draft.deleteBackward()
        #expect(removed && draft.text == "今天开")
        let long = String(repeating: "字", count: DraftBuffer.maxLength)
        let overflow = draft.append(long)
        #expect(overflow == "今天开" && draft.text == long)
        let taken = draft.take()
        #expect(taken == long && draft.isEmpty)
        let nothing = draft.deleteBackward()
        #expect(!nothing)
    }

    @Test func keysCommitPassOrGoToTheEngine() {
        #expect(DraftBuffer.decision(keyCode: 36, command: false, control: false) == .commit)          // Return
        #expect(DraftBuffer.decision(keyCode: 53, command: false, control: false) == .commit)          // Esc never discards
        #expect(DraftBuffer.decision(keyCode: 51, command: false, control: false) == .deleteBackward)
        #expect(DraftBuffer.decision(keyCode: 123, command: false, control: false) == .commitAndPass)  // ←
        #expect(DraftBuffer.decision(keyCode: 9, command: true, control: false) == .commitAndPass)     // ⌘V
        #expect(DraftBuffer.decision(keyCode: 0, command: false, control: false) == .toEngine)         // a
    }

    @Test func exemptsEnglishFirstAppsPasswordManagersAndSecureFields() {
        #expect(DraftBuffer.isExempt(appStartsInEnglish: true, bundleID: "com.mitchellh.ghostty", secureInput: false))
        #expect(DraftBuffer.isExempt(appStartsInEnglish: false, bundleID: "com.1password.1password", secureInput: false))
        #expect(DraftBuffer.isExempt(appStartsInEnglish: false, bundleID: "com.apple.Notes", secureInput: true))
        #expect(!DraftBuffer.isExempt(appStartsInEnglish: false, bundleID: "com.apple.Notes", secureInput: false))
    }

    @Test func recentTextTracksWhatWasTypedAndWhereItShouldBe() {
        var recent = RecentText()
        recent.append("明天下午")
        recent.append("开会")
        recent.deleteBackward()
        #expect(recent.text == "明天下午开")
        #expect(recent.range(caretAt: 20) == NSRange(location: 15, length: 5))
        #expect(recent.range(caretAt: 3) == nil)             // caret before the text could start
        recent.append(String(repeating: "长", count: 600))
        #expect(recent.text.utf16.count == RecentText.maxLength)
        recent.reset()
        #expect(recent.range(caretAt: 10) == nil)
    }
}

extension DraftBufferTests {
    /// ⌘V is the app's own paste: a pending draft goes in first, then the app gets
    /// the key (a draft as marked text breaks multi-line and long pastes in web editors).
    @Test func pasteConfirmsTheDraftAndReachesTheApp() {
        #expect(DraftBuffer.decision(keyCode: 9, command: true, control: false) == .commitAndPass)
    }

    @Test func onlyWordsOpenADraft() {
        #expect(DraftBuffer.opensDraft("你好"))
        #expect(DraftBuffer.opensDraft("a"))
        #expect(DraftBuffer.opensDraft("GPT-5"))
        #expect(!DraftBuffer.opensDraft(" "))
        #expect(!DraftBuffer.opensDraft("，"))
        #expect(!DraftBuffer.opensDraft("123"))
        #expect(!DraftBuffer.opensDraft("😀"))
    }
}

extension DraftBufferTests {
    @Test func returnCodeStaysInDraftButOutOfRecentText() {
        let before = RimeContextSnapshot(
            composition: .init(preedit: "ni hao", selectionEnd: 6),
            candidates: [.init(text: "你好")], input: "nihao")
        let code = before.input
        #expect(DraftBuffer.opensDraft(code))
        var recent = RecentText()
        recent.append("前文")
        var draft = DraftBuffer()
        _ = draft.append(code, includeInRecent: !before.isRawCodeCommit(code))
        #expect(draft.text == code)
        recent.append(draft)
        #expect(recent.range(caretAt: 7) == nil)
        _ = draft.deleteBackward()
        _ = draft.append("你好")
        recent.append(draft)
        #expect(recent.text == "你好")
        #expect(draft.take() == "niha你好")
        _ = draft.append("hello")
        recent.append(draft)
        #expect(recent.text == "你好hello")
    }

    @Test func draftOverflowKeepsRawCodeOutOfHistory() {
        var draft = DraftBuffer()
        _ = draft.append("nihao", includeInRecent: false)
        let pending = draft
        let next = String(repeating: "字", count: DraftBuffer.maxLength)
        #expect(draft.append(next) == "nihao")
        var recent = RecentText()
        recent.append(pending)
        #expect(recent.text.isEmpty)
        recent.append(draft)
        #expect(recent.text == next)
    }

    @Test func actionTargetIsOnlyNewCandidateAfterDraft() {
        let draft = "旧稿"
        let candidate = "新字𠀀"
        let field = (draft + candidate) as NSString
        let caret = NSRange(location: field.length, length: 0)
        let target = TextActionTarget.resolve(commit: .candidate(candidate), draft: draft, recent: RecentText(),
                                              selected: caret, read: field.substring(with:))
        #expect(target == .range(NSRange(location: 2, length: 4), candidate))
        #expect(TextActionTarget.resolve(commit: .none, draft: draft, recent: RecentText(),
                                         selected: caret, read: { _ in nil }) == .draft(draft))
    }

    @Test func actionTargetNeverFallsBackAfterFailedComposition() {
        var recent = RecentText()
        recent.append("旧稿")
        let selection = NSRange(location: 2, length: 2)
        let caret = NSRange(location: 2, length: 0)
        for commit in [TextActionTarget.Commit.rejected, .unverified, .candidate("新字")] {
            #expect(TextActionTarget.resolve(commit: commit, draft: "旧稿", recent: recent,
                                             selected: caret, read: { _ in nil }) == nil)
            for selected in [selection, caret] {
                #expect(TextActionTarget.resolve(commit: commit, draft: "", recent: recent,
                                                 selected: selected, read: { _ in "旧稿" }) == nil)
            }
        }
    }
}
