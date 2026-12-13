import Testing
@testable import AIMECore

struct ModifierHoldTests {
    let option: UInt = 1 << 19, shift: UInt = 1 << 17, command: UInt = 1 << 20
    // Device-dependent bits per IOLLEvent.h: L⌃ 1<<0, R⌃ 1<<13, L⌥ 1<<5, R⌥ 1<<6.
    // (1<<7 is NX_DEVICE_ALPHASHIFT_STATELESS_MASK — a real right ⌃ is bit 13.)
    let lOption: UInt = (1 << 19) | (1 << 5), rOption: UInt = (1 << 19) | (1 << 6)
    let lControl: UInt = (1 << 18) | (1 << 0), rControl: UInt = (1 << 18) | (1 << 13)

    @Test func holdingTheKeyAloneFiresOnce() {
        var hold = ModifierHold(key: .option)
        let token = hold.modifiersChanged(option)
        #expect(token != nil)
        #expect(hold.isArmed)
        let repeated = hold.modifiersChanged(option)            // repeated event (Catalyst) does not re-arm
        #expect(repeated == nil)
        let fired = hold.fire(token: token ?? -1)
        let firedAgain = hold.fire(token: token ?? -1)
        #expect(fired && !firedAgain)                           // only once
        #expect(hold.isFired)
        // Digits typed while the key is still down are plain digits for the menu.
        #expect(hold.withoutHoldKey(option) == 0)
        let swallowed = hold.consumeRelease(0)                  // the release never reaches librime
        let swallowedAgain = hold.consumeRelease(0)
        #expect(swallowed && !swallowedAgain)
        #expect(!hold.isFired)
    }

    /// The quick menu belongs to typing: no insertion point (Finder's file list, a
    /// menu bar ⌥-click) means no menu, unless something is being typed already.
    @Test func floatingInputViewsAreNotTextFields() {
        let textView = ["NSFont", "NSMarkedClauseSegment", "NSUnderline"]
        #expect(ModifierHold.isTextField(hasCaret: true, markedTextAttributes: textView))
        #expect(!ModifierHold.isTextField(hasCaret: false, markedTextAttributes: textView))
        // Finder's desktop: caret rect and selection reported, but only the floating window.
        #expect(!ModifierHold.isTextField(hasCaret: true, markedTextAttributes: textView + [ModifierHold.floatingInputMarker]))
    }

    @Test func menuOnlyWhereTypingHappens() {
        #expect(!ModifierHold.allowsMenu(composing: false, hasDraft: false, menuOpen: false, hasInsertionPoint: false))
        #expect(ModifierHold.allowsMenu(composing: false, hasDraft: false, menuOpen: false, hasInsertionPoint: true))
        #expect(ModifierHold.allowsMenu(composing: true, hasDraft: false, menuOpen: false, hasInsertionPoint: false))
        #expect(ModifierHold.allowsMenu(composing: false, hasDraft: true, menuOpen: false, hasInsertionPoint: false))
        #expect(ModifierHold.allowsMenu(composing: false, hasDraft: false, menuOpen: true, hasInsertionPoint: false))
    }

    /// A hold refused for lack of an insertion point leaves no stale timer and no
    /// swallowed release behind.
    @Test func cancelledHoldNeitherFiresNorSwallowsTheRelease() {
        var hold = ModifierHold(key: .option)
        let token = hold.modifiersChanged(option) ?? -1
        hold.cancel()
        let fired = hold.fire(token: token)
        #expect(!fired)
        let swallowed = hold.consumeRelease(0)
        #expect(!swallowed)
    }

    @Test func shortcutsAndQuickTapsDoNotFire() {
        var hold = ModifierHold(key: .option)
        var token = hold.modifiersChanged(option) ?? -1
        hold.keyPressed()                                       // ⌥← : a shortcut, not a hold
        let afterShortcut = hold.fire(token: token)
        #expect(!afterShortcut)

        _ = hold.modifiersChanged(0)
        token = hold.modifiersChanged(option) ?? -1
        _ = hold.modifiersChanged(0)                            // released before the timer
        let afterTap = hold.fire(token: token)
        #expect(!afterTap)

        token = hold.modifiersChanged(option) ?? -1
        _ = hold.modifiersChanged(option | shift)               // another modifier joined
        let afterCombo = hold.fire(token: token)
        #expect(!afterCombo)
        _ = hold.modifiersChanged(0)
        let otherKey = hold.modifiersChanged(command)           // a different key never arms
        #expect(otherKey == nil)
    }

    @Test func offNeverArms() {
        var hold = ModifierHold(key: .off)
        let token = hold.modifiersChanged(option)
        #expect(token == nil)
        #expect(!hold.isArmed)
    }

    @Test func leavingAFieldInvalidatesItsTimerWithoutReusingTokens() {
        var hold = ModifierHold()
        let old = hold.modifiersChanged(option) ?? -1
        hold.cancel()
        let next = hold.modifiersChanged(option) ?? -1
        #expect(next > old)
        let staleFired = hold.fire(token: old)
        #expect(!staleFired)
        let fired = hold.fire(token: next)
        #expect(fired)
        hold.cancel()
        #expect(!hold.isFired)
        #expect(hold.withoutHoldKey(option) == option)
    }

    @Test func resetInvalidatesPendingTimerEvenAfterRearming() throws {
        var hold = ModifierHold(key: .option)
        let armedToken = hold.modifiersChanged(option)
        let oldToken = try #require(armedToken)
        hold.reset()
        #expect(!hold.isArmed && !hold.isFired)
        #expect(hold.token == oldToken + 1)
        let staleFire = hold.fire(token: oldToken)
        #expect(!staleFire)

        let rearmedToken = hold.modifiersChanged(option)
        let newToken = try #require(rearmedToken)
        let staleFireAfterRearming = hold.fire(token: oldToken)
        #expect(!staleFireAfterRearming && hold.isArmed)
        let freshFire = hold.fire(token: newToken)
        #expect(freshFire)
    }

    @Test func sidedKeyOnlyArmsOnItsOwnSide() {
        var hold = ModifierHold(key: .optionLeft)
        var token = hold.modifiersChanged(lOption)
        #expect(token != nil)                                   // left ⌥ arms
        hold.cancel()
        token = hold.modifiersChanged(rOption)
        #expect(token == nil)                                   // right ⌥ does not
        #expect(!hold.isArmed)
        token = hold.modifiersChanged(option)
        #expect(token == nil)                                   // side-less press (virtual kbd)

        hold.key = .optionRight
        token = hold.modifiersChanged(rOption)
        #expect(token != nil)
        hold.cancel()
        token = hold.modifiersChanged(lOption)
        #expect(token == nil)

        hold.key = .controlLeft
        token = hold.modifiersChanged(lControl)
        #expect(token != nil)
        hold.cancel()
        token = hold.modifiersChanged(rControl)
        #expect(token == nil)

        hold.key = .controlRight                                  // right ⌃: bit 13, not 7
        token = hold.modifiersChanged(rControl)
        #expect(token != nil)
        hold.cancel()
        token = hold.modifiersChanged(lControl)
        #expect(token == nil)
        token = hold.modifiersChanged((1 << 18) | (1 << 7))       // alphashift-stateless is not ⌃
        #expect(token == nil)
    }

    @Test func unsidedKeyAcceptsEitherSideButNotBoth() {
        var hold = ModifierHold(key: .option)
        var token = hold.modifiersChanged(lOption)
        #expect(token != nil)
        hold.cancel()
        token = hold.modifiersChanged(rOption)
        #expect(token != nil)
        hold.cancel()
        token = hold.modifiersChanged(option)
        #expect(token != nil)                                   // no side info still works
        hold.cancel()
        // Both ⌥ keys down = two keys, never a plain hold, whatever the configured side.
        token = hold.modifiersChanged(lOption | rOption)
        #expect(token == nil)
        hold.key = .optionLeft
        token = hold.modifiersChanged(lOption | rOption)
        #expect(token == nil)
    }

    @Test func oppositeSideJoiningCancelsASidedHold() {
        var hold = ModifierHold(key: .optionLeft)
        let token = hold.modifiersChanged(lOption) ?? -1
        _ = hold.modifiersChanged(lOption | rOption)            // right ⌥ joins the hold
        let fired = hold.fire(token: token)
        #expect(!fired)
        // Releasing the joined side still leaves the hold key down, but the hold is over.
        // The event stream re-arms on the still-held key — same as ⇧+⌥ → release ⇧ today —
        // so the timer just restarts; asserting no *stale* token fires is what matters.
        let rearmed = hold.modifiersChanged(lOption)
        #expect(rearmed != nil)
        #expect(hold.isArmed)
    }

    @Test func sidedReleaseIsOnlyConsumedWhenThatSideLeaves() {
        var hold = ModifierHold(key: .optionLeft)
        var token = hold.modifiersChanged(lOption) ?? -1
        var fired = hold.fire(token: token)
        #expect(fired)
        // Right ⌥ still held while left leaves: generic ⌥ flag remains, the side bit is proof.
        var consumed = hold.consumeRelease(rOption)
        #expect(consumed)
        #expect(!hold.isFired)

        hold.cancel()
        hold.key = .optionRight
        token = hold.modifiersChanged(rOption) ?? -1
        fired = hold.fire(token: token)
        #expect(fired)
        // Left ⌥ joins while the fired key stays down: its bit is still set → not a release.
        consumed = hold.consumeRelease(lOption | rOption)
        #expect(!consumed)
        #expect(hold.isFired)
        consumed = hold.consumeRelease(lOption)                 // right side leaves, left stays
        #expect(consumed)
        #expect(!hold.isFired)

        // Unsided key fires while both sides are down is impossible, but a plain
        // release check still holds: either side's flags keep the generic bit set.
        hold.cancel()
        hold.key = .option
        token = hold.modifiersChanged(lOption) ?? -1
        fired = hold.fire(token: token)
        #expect(fired)
        consumed = hold.consumeRelease(0)
        #expect(consumed)
    }

    struct Side: Sendable {
        let key: ModifierHold.Key
        let flag, own, other: UInt
        let code, oppositeCode: UInt16
    }

    static let sides: [Side] = [
        Side(key: .optionLeft, flag: 1 << 19, own: 1 << 5, other: 1 << 6, code: 58, oppositeCode: 61),
        Side(key: .optionRight, flag: 1 << 19, own: 1 << 6, other: 1 << 5, code: 61, oppositeCode: 58),
        Side(key: .controlLeft, flag: 1 << 18, own: 1, other: 1 << 13, code: 59, oppositeCode: 62),
        Side(key: .controlRight, flag: 1 << 18, own: 1 << 13, other: 1, code: 62, oppositeCode: 59),
        Side(key: .commandLeft, flag: 1 << 20, own: 1 << 3, other: 1 << 4, code: 55, oppositeCode: 54),
        Side(key: .commandRight, flag: 1 << 20, own: 1 << 4, other: 1 << 3, code: 54, oppositeCode: 55),
    ]

    @Test(arguments: sides)
    func sidedHoldStripsOnlyTheHeldKey(_ side: Side) throws {
        var hold = ModifierHold(key: side.key)
        let single = side.flag | side.own
        let both = single | side.other
        let armed = hold.modifiersChanged(single)
        let token = try #require(armed)
        let fired = hold.fire(token: token)
        #expect(fired)
        #expect(hold.withoutHoldKey(single) == 0)
        #expect(hold.withoutHoldKey(single | shift) == shift)
        #expect(hold.withoutHoldKey(both) == side.flag | side.other)
        let joined = hold.consumeRelease(both)
        #expect(!joined)
        let released = hold.consumeRelease(side.flag | side.other)
        #expect(released)
        #expect(hold.withoutHoldKey(single) == single)
    }

    @Test(arguments: sides)
    func genericFlagUsesKeyCodeUntilRelease(_ side: Side) throws {
        var hold = ModifierHold(key: side.key)
        let armed = hold.modifiersChanged(side.flag, keyCode: side.code)
        let token = try #require(armed)
        let duplicate = hold.modifiersChanged(side.flag, keyCode: side.code)
        #expect(duplicate == nil)
        let fired = hold.fire(token: token)
        #expect(fired)
        #expect(hold.withoutHoldKey(side.flag) == 0)
        let stillHeld = hold.consumeRelease(side.flag | shift)
        #expect(!stillHeld && hold.isFired)
        let released = hold.consumeRelease(0)
        #expect(released && !hold.isFired)
        let wrong = hold.modifiersChanged(side.flag, keyCode: side.oppositeCode)
        #expect(wrong == nil)
        _ = hold.modifiersChanged(0, keyCode: side.oppositeCode)
        let tap = hold.modifiersChanged(side.flag, keyCode: side.code)
        #expect(tap != nil)
        _ = hold.modifiersChanged(0, keyCode: side.code)
        #expect(!hold.isArmed)
    }

    @Test(arguments: sides)
    func genericOverlapCancelsUntilUnambiguous(_ side: Side) throws {
        var hold = ModifierHold(key: side.key)
        let armed = hold.modifiersChanged(side.flag, keyCode: side.code)
        let token = try #require(armed)
        _ = hold.modifiersChanged(side.flag, keyCode: side.oppositeCode)
        let stale = hold.fire(token: token)
        #expect(!stale && !hold.isArmed)
        let ambiguous = hold.modifiersChanged(side.flag, keyCode: side.code)
        #expect(ambiguous == nil)
        _ = hold.modifiersChanged(0, keyCode: side.oppositeCode)
        _ = hold.modifiersChanged(side.flag, keyCode: side.oppositeCode)
        let joined = hold.modifiersChanged(side.flag, keyCode: side.code)
        #expect(joined == nil)
        hold.reset(flags: side.flag)
        let alreadyDown = hold.modifiersChanged(side.flag, keyCode: side.code)
        #expect(alreadyDown == nil)
        hold.reset()
        let fresh = hold.modifiersChanged(side.flag, keyCode: side.code)
        let fired = hold.fire(token: fresh ?? -1)
        #expect(fired)
        let consumed = hold.consumeRelease(side.flag)
        #expect(!consumed)
        _ = hold.modifiersChanged(side.flag, keyCode: side.oppositeCode)
        #expect(!hold.isFired)
        #expect(hold.withoutHoldKey(side.flag) == side.flag)
    }

    @Test(arguments: sides)
    func deviceBitsOverrideKeyCodeAndMissingEvidenceIsRejected(_ side: Side) {
        var hold = ModifierHold(key: side.key)
        let unknown = hold.modifiersChanged(side.flag)
        #expect(unknown == nil)
        _ = hold.modifiersChanged(0)
        let wrong = hold.modifiersChanged(side.flag | side.other, keyCode: side.code)
        #expect(wrong == nil)
        let correct = hold.modifiersChanged(side.flag | side.own, keyCode: side.oppositeCode)
        #expect(correct != nil)
        _ = hold.modifiersChanged(side.flag | side.own | side.other, keyCode: side.code)
        #expect(!hold.isArmed)
    }

    @Test(arguments: [UInt16(56), 60])
    func shiftEdgesTrackSideWithoutStartingAnOptionHold(_ code: UInt16) {
        var hold = ModifierHold(key: .optionLeft)
        _ = hold.modifiersChanged(option | shift, keyCode: code)
        let shiftSide: UInt = code == 56 ? 1 << 1 : 1 << 2
        #expect(hold.down == option | shift | shiftSide)
        let releasedShift = hold.modifiersChanged(option, keyCode: code)
        #expect(releasedShift == nil)
        #expect(hold.down == option)
    }

    @Test func withoutHoldKeyKeepsGenericFlagWhileOppositeSideIsDown() {
        var hold = ModifierHold(key: .optionLeft)
        let token = hold.modifiersChanged(lOption) ?? -1
        let fired = hold.fire(token: token)
        #expect(fired)
        // Right ⌥ joins while the menu is up: ⌥+2 on that side must not read as plain "2".
        let both = lOption | rOption
        #expect(hold.withoutHoldKey(both) & option == option)
        // The held side's device bit is still stripped; released left, right still down.
        #expect(hold.withoutHoldKey(rOption) & option == option)
        // Nothing held: everything stripped.
        #expect(hold.withoutHoldKey(0) == 0)
    }

    @Test func sidedKeysKeepDistinctRawValues() {
        // features.json stores rawValues; legacy "option" must stay "any side".
        #expect(ModifierHold.Key(rawValue: "option") == .option)
        #expect(ModifierHold.Key.optionLeft.rawValue == "optionLeft")
        #expect(ModifierHold.Key.optionRight.rawValue == "optionRight")
        #expect(ModifierHold.Key.allCases.count == 10)
    }

    @Test func resetClearsFiredStateWithoutConsumingNextRelease() throws {
        var hold = ModifierHold(key: .option)
        let armedToken = hold.modifiersChanged(option)
        let token = try #require(armedToken)
        let fired = hold.fire(token: token)
        #expect(fired)
        hold.reset()
        #expect(!hold.isFired && !hold.isArmed)
        #expect(hold.key == .option)
        #expect(hold.withoutHoldKey(option) == option)
        let consumed = hold.consumeRelease(0)
        #expect(!consumed)
        let newToken = hold.modifiersChanged(option)
        #expect(newToken != nil)
    }
}
