public import Foundation

/// Detects "hold one modifier key on its own" — the keyboard way to open the quick menu
/// (like holding a key for an action panel). Pure state: the input method feeds it
/// modifier changes and key presses, starts a timer when it arms, and asks it to fire.
///
/// The hold only fires when the chosen modifier is the *only* one down and no other key
/// is pressed meanwhile, so shortcuts like ⌥← or ⌘C are never mistaken for a hold.
///
/// Left and right keys are told apart with device-dependent bits in `modifierFlags`
/// or, when absent, the key code on the modifier's down edge. The plain
/// `.option`/`.control`/`.command` cases accept either side, `…Left`/`…Right` only one.
public struct ModifierHold: Sendable, Equatable {
    public enum Key: String, Sendable, Codable, CaseIterable {
        case option, optionLeft, optionRight
        case control, controlLeft, controlRight
        case command, commandLeft, commandRight
        case off

        /// `NSEvent.ModifierFlags` raw value of the key (device-independent).
        public var cocoaFlag: UInt? {
            switch self {
            case .option, .optionLeft, .optionRight: 1 << 19
            case .control, .controlLeft, .controlRight: 1 << 18
            case .command, .commandLeft, .commandRight: 1 << 20
            case .off: nil
            }
        }

        /// Device-dependent bit for the required side (`NX_DEVICELALTKEYMASK` etc.).
        /// `nil` means either side counts. Bit layout per IOLLEvent.h:
        /// LControl 1<<0, RControl 1<<13, LShift 1<<1, RShift 1<<2,
        /// LCommand 1<<3, RCommand 1<<4, LAlt 1<<5, RAlt 1<<6.
        /// (1<<7 is `NX_DEVICE_ALPHASHIFT_STATELESS_MASK`, *not* right control.)
        public var sideMask: UInt? {
            switch self {
            case .optionLeft: 1 << 5
            case .optionRight: 1 << 6
            case .controlLeft: 1 << 0
            case .controlRight: 1 << 13
            case .commandLeft: 1 << 3
            case .commandRight: 1 << 4
            default: nil
            }
        }

        /// Device-dependent bits of *both* sides of this key; zero for `off`.
        /// Watched so the opposite side pressing or joining still invalidates a hold.
        public var deviceMask: UInt {
            switch self {
            case .option, .optionLeft, .optionRight: (1 << 5) | (1 << 6)
            case .control, .controlLeft, .controlRight: (1 << 0) | (1 << 13)
            case .command, .commandLeft, .commandRight: (1 << 3) | (1 << 4)
            case .off: 0
            }
        }

    }

    /// Long enough not to trigger on ordinary shortcuts, short enough to feel instant.
    public static let duration: TimeInterval = 0.35
    /// The four modifier bits that matter (shift, control, option, command).
    static let modifierMask: UInt = (1 << 17) | (1 << 18) | (1 << 19) | (1 << 20)

    public var key: Key
    /// Bumped whenever a pending hold becomes invalid; a timer carries the value it saw.
    public private(set) var token = 0
    public private(set) var isArmed = false
    /// The hold fired and its key is still down.
    public private(set) var isFired = false

    public init(key: Key = .option) { self.key = key }

    private(set) var down: UInt = 0
    private static let modifiers: [(flag: UInt, left: UInt, right: UInt, leftCode: UInt16, rightCode: UInt16)] = [
        (1 << 19, 1 << 5, 1 << 6, 58, 61),  // Option
        (1 << 18, 1 << 0, 1 << 13, 59, 62), // Control
        (1 << 20, 1 << 3, 1 << 4, 55, 54),  // Command
        (1 << 17, 1 << 1, 1 << 2, 56, 60),  // Shift
    ]

    /// Only a rising generic flag identifies a new press. While it stays set, another
    /// side's event could be either a press or a release. Keep both bits as a veto
    /// until the flag clears or an explicit device snapshot resolves the ambiguity.
    private func normalized(_ flags: UInt, keyCode: UInt16?) -> UInt {
        guard let keyCode else { return flags }
        var result = flags
        for modifier in Self.modifiers where flags & modifier.flag != 0 {
            let mask = modifier.left | modifier.right
            guard flags & mask == 0 else { continue }
            let side: UInt = switch keyCode {
            case modifier.leftCode: modifier.left
            case modifier.rightCode: modifier.right
            default: 0
            }
            if down & modifier.flag == 0 {
                result |= side
            } else {
                let previous = down & mask
                result |= side != 0 && side != previous ? mask : previous
            }
        }
        return result
    }

    /// Fixed diagnostic labels for the last modifier change.
    public var rejectionReason: String? {
        guard let flag = key.cocoaFlag else { return "disabled" }
        guard down & flag != 0 else { return "notHeld" }
        guard down & Self.modifierMask == flag else { return "otherModifier" }
        let sides = down & key.deviceMask
        if sides == key.deviceMask { return "ambiguousSides" }
        if let side = key.sideMask, sides != side { return sides == 0 ? "missingSide" : "wrongSide" }
        return nil
    }
    /// The key's own target bit pattern (generic flag + required side, if any); used
    /// where "remove the held key from flags" wants one mask, not a predicate.
    private var target: UInt? {
        guard let flag = key.cocoaFlag else { return nil }
        return flag | (key.sideMask ?? 0)
    }

    /// A key already held on activation or wake has no new press edge.
    public mutating func reset(flags: UInt = 0) {
        cancel()
        down = flags
    }

    /// Feed every modifier change with the *unmasked* `modifierFlags` raw value —
    /// sided keys need the device bits the caller strips for librime. Returns a token
    /// when the caller should start the timer (`duration`) and then call `fire(token:)`.
    public mutating func modifiersChanged(_ flags: UInt, keyCode: UInt16? = nil) -> Int? {
        down = normalized(flags, keyCode: keyCode)
        if rejectionReason != nil {
            if isArmed { isArmed = false; token += 1 }
            if down & key.deviceMask == key.deviceMask, flags & key.deviceMask == 0 {
                isFired = false
            }
            return nil
        }
        guard !isArmed, !isFired else { return nil }
        isArmed = true
        token += 1
        return token
    }

    /// Any key press while armed turns the hold into an ordinary shortcut.
    public mutating func keyPressed() {
        if isArmed { isArmed = false; token += 1 }
    }

    /// Leaving a field invalidates its pending timer without reusing a token.
    public mutating func cancel() {
        down = 0
        token += 1
        isArmed = false
        isFired = false
    }

    /// Called by the timer. True when the hold is still valid: open the menu.
    public mutating func fire(token fired: Int) -> Bool {
        guard isArmed, fired == token else { return false }
        isArmed = false
        isFired = true
        return true
    }

    /// Feed the modifier change that follows a fired hold (same unmasked flags as
    /// `modifiersChanged`). True when it is the hold key's release, which must not
    /// reach librime (a lone modifier tap can switch Chinese/English there).
    public mutating func consumeRelease(_ flags: UInt) -> Bool {
        guard isFired, let flag = key.cocoaFlag else { return false }
        // The hold key counts as released when its bits are gone: for a sided key the
        // side bit (the generic flag may still be set by the opposite side); for an
        // unsided key the generic flag clears only once the last side is released.
        let releasedBits = flags & key.deviceMask == 0 ? flag : (key.sideMask ?? flag)
        guard flags & releasedBits == 0 else { return false }
        down = flags
        isFired = false
        return true
    }

    /// Whether the quick menu may open here. It belongs to typing: while composing, with a
    /// pending draft, or when the field has an insertion point. Apps also hand modifier
    /// events to the input method where nothing can be typed (Finder's file list, a menu
    /// bar ⌥-click); a menu there has nowhere to appear or insert.
    public static func allowsMenu(composing: Bool, hasDraft: Bool, menuOpen: Bool, hasInsertionPoint: Bool) -> Bool {
        composing || hasDraft || menuOpen || hasInsertionPoint
    }

    /// AppKit's marker on views that take keys without being text: they ask for the floating
    /// input window instead of inline marked text (Finder's desktop and file lists, for
    /// type-to-select). Such a view still reports a selection and a caret rect.
    public static let floatingInputMarker = "__NSUsesFloatingInputWindow"

    /// Whether a client with a placed caret is somewhere text actually goes.
    public static func isTextField(hasCaret: Bool, markedTextAttributes: [String]) -> Bool {
        hasCaret && !markedTextAttributes.contains(floatingInputMarker)
    }

    /// Modifier flags with the held key removed: digits pressed while it is still down
    /// count as plain digits in the menu. Input is the same unmasked raw value.
    public func withoutHoldKey(_ flags: UInt) -> UInt {
        guard isFired, let target else { return flags }
        var cleared = flags & ~target
        // A sided key's generic bit may still be earned by the opposite side staying
        // down: keep it, or ⌥+digit on that side would read as a plain menu key.
        if key.sideMask != nil, let flag = key.cocoaFlag, cleared & key.deviceMask != 0 {
            cleared |= flag
        }
        return cleared
    }
}
