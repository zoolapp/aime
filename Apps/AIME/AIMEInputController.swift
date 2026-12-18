import AIMECore
import AIMEPanel
import AppKit
import Carbon
import InputMethodKit
import RimeKit

/// One controller per client input context. Translates key events into librime calls
/// and mirrors librime's state back into the client (marked text, commits) and the panel.
@objc(AIMEInputController)
@MainActor
final class AIMEInputController: IMKInputController {
    private(set) var session: RimeSession?
    private var sessionGeneration = -1
    private var lastModifiers: NSEvent.ModifierFlags = []
    /// Unmasked flags of the last modifier event: device bits tell ⌥ left from right.
    private var lastDeviceFlags: UInt = 0
    private var lastModifierKeyCode: UInt16?
    var appOptions = InputEngine.AppOptions()
    private var bundleID: String?
    var hasMarkedText = false
    /// The session's punctuation when the current key event arrived (nil between events).
    private var punctAtEventStart: Bool?
    /// The current candidates, restored when a temporary status disappears.
    var compositionContext = RimeContextSnapshot()
    var isComposing: Bool { compositionContext.isComposing }
    /// Expanded multi-row candidate drawer (see AIMEInputController+Drawer.swift).
    var candidateDrawer: CandidateDrawerSession?
    /// Active ⌃⌥P rewrite of the selected text (see AIMEInputController+Polish.swift).
    var polish: PolishSession?
    /// Open quick menu (see AIMEInputController+Menu.swift).
    var quickMenu: QuickMenu?
    /// Holding one modifier on its own opens the quick menu (keyboard-only entry).
    var menuHold = ModifierHold()
    private var lastMenuHoldRejection: String?
    /// Caps Lock presses that macOS spends on switching to and from ABC.
    private var capsSwitch = CapsLockSourceSwitch()
    /// 输入图层: committed text waiting at the cursor (underlined) until it is confirmed.
    var draft = DraftBuffer()
    /// Where the end of the pending draft last was. Chromium-based apps cannot place
    /// text put in a moment ago; the panel stays here then instead of jumping back to
    /// the draft's start.
    private var draftEndRect: NSRect = .zero
    /// What was just inserted into this field, so AI actions can work on "what I just
    /// typed" without a selection. Memory only; verified against the app before use.
    var recentText = RecentText()
    private var draftTimer: Task<Void, Never>?
    /// Page depth and symbol category last drawn, to pick the menu's transition direction.
    var menuShown: (depth: Int, category: Int) = (0, 0)

    var engine: InputEngine { InputEngine.shared }
    var textClient: (any IMKTextInput)? { client() as? any IMKTextInput }
    var ownsPanel: Bool { engine.activeController === self }

    // MARK: - Session

    @discardableResult
    private func ensureSession() -> RimeSession? {
        let rime = RimeEngine.shared
        guard rime.isInitialized, !rime.isMaintaining else { return nil }
        if let session, sessionGeneration == engine.generation, session.isAlive {
            applyArrowKeyLayout()
            return session
        }
        session = try? rime.createSession()
        sessionGeneration = engine.generation
        applyAppOptions(newSession: true)
        applyArrowKeyLayout()
        applyScriptOption()
        applyPunctOption()
        return session
    }

    /// The session if it belongs to the current engine generation.
    var liveSession: RimeSession? {
        guard let session, sessionGeneration == engine.generation, session.isAlive else { return nil }
        return session
    }

    /// Commits whatever is being composed before the engine drops all sessions.
    func flushBeforeEngineRestart() {
        candidateDrawer = nil
        if let session = liveSession, isComposing {
            session.commitComposition()
            sync(client: textClient, source: .leave)
            compositionContext = RimeContextSnapshot()
        }
        flushDraft(client: textClient)
    }

    /// Chinese/English state for this client, per `AsciiStatePolicy`: by default the
    /// state shared by all apps, or the app's own state for apps that start in English.
    private func applyAppOptions(newSession: Bool) {
        guard let session,
              let desired = engine.asciiState.state(for: bundleID, appDefault: appOptions.asciiMode, newSession: newSession)
        else { return }
        DebugLog.write("ascii apply app=\(bundleID ?? "?") appDefault=\(appOptions.asciiMode.map(String.init) ?? "nil") new=\(newSession) scope=\(engine.asciiState.scope.rawValue) was=\(session.option("ascii_mode")) now=\(desired)")
        // Only write when it changes: every set_option makes librime post a notification.
        if session.option("ascii_mode") != desired { session.setOption("ascii_mode", desired) }
    }

    /// 简体 / 繁体 output as chosen in Settings (⌃⇧4 toggles it until the next session).
    func applyScriptOption() {
        guard let session = liveSession else { return }
        let traditional = engine.features.traditional
        if session.option("traditionalization") != traditional { session.setOption("traditionalization", traditional) }
    }

    /// Private Rime options are not persisted; synchronize new and reused sessions.
    func applyArrowKeyLayout() {
        guard let session = liveSession else { return }
        let horizontal = engine.arrowKeysFollowLayout && engine.panel.theme.layout == .linear
        if session.option("_horizontal") != horizontal { session.setOption("_horizontal", horizontal) }
    }

    /// Chinese/English punctuation: the app's own setting, else the state shared by all apps.
    func applyPunctOption() {
        guard let session = liveSession else { return }
        if engine.asciiPunct == nil {
            // Settings › 输入习惯 › 标点 decides at launch; the last state only when 记忆的开关
            // includes it (#33). See PunctMemory for why AIME keeps that state itself.
            engine.asciiPunct = PunctMemory().launchValue(setting: engine.features.asciiPunct, remembers: Self.remembersPunct)
        }
        let desired = appOptions.asciiPunct ?? engine.asciiPunct ?? false
        if session.option("ascii_punct") != desired { session.setOption("ascii_punct", desired) }
    }

    /// 记忆的开关 (`switcher/save_options`) includes English punctuation.
    static var remembersPunct: Bool {
        (try? RimeEngine.shared.openConfig("default").stringList("switcher/save_options"))?.contains("ascii_punct") == true
    }

    /// Records the current Chinese/English state (shared, or this app's own), and the
    /// punctuation state unless this app pins its own.
    private func rememberAsciiMode() {
        guard let session = liveSession else { return }
        // While composing — including librime's schema menu (F4), whose own context reads
        // every unset option as off — the session's punctuation is not the user's choice.
        if appOptions.asciiPunct == nil, engine.activeController === self, !isComposing {
            let punct = session.option("ascii_punct")
            // Only a change made by this very key (⌃⇧3) is the user's: a controller that
            // never went through activate may hold an older state.
            if engine.asciiPunct != nil, engine.asciiPunct != punct, let before = punctAtEventStart, before != punct {
                PunctMemory().record(punct, setting: engine.features.asciiPunct)
            }
            engine.asciiPunct = punct
        }
        DebugLog.write("ascii record app=\(bundleID ?? "?") appDefault=\(appOptions.asciiMode.map(String.init) ?? "nil") ascii=\(session.option("ascii_mode"))")
        engine.asciiState.record(session.option("ascii_mode"), app: bundleID, appDefault: appOptions.asciiMode,
                                 isActive: engine.activeController === self)
    }

    /// A Caps Lock press right before deactivation was macOS switching to ABC; undo the
    /// 中/英 toggle librime made for it so switching back keeps the earlier state.
    private func undoCapsLockSourceSwitch() {
        guard let restore = capsSwitch.deactivated(at: Date()), engine.activeController === self,
              let session = liveSession, session.option("ascii_mode") != restore else { return }
        DebugLog.write("ascii caps-lock source switch: restore ascii=\(restore)")
        session.setOption("ascii_mode", restore)
    }

    // MARK: - IMKStateSetting

    nonisolated override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        // IMK always calls on the main thread; the unsafe captures only cross the
        // compiler's isolation boundary, not a thread boundary.
        nonisolated(unsafe) let this = self, client = sender as? any IMKTextInput
        MainActor.assumeIsolated { this.activate(client: client) }
    }

    private func activate(client: (any IMKTextInput)?) {
        DebugLog.write("activate client=\(client?.bundleIdentifier() ?? "?")")
        draftEndRect = .zero
        // IMK may activate the next field before deactivating the last one (switching
        // apps). By then the old field no longer owns the panel and its deactivate cannot
        // hide it, so a quick menu opened there stayed on screen over the new app.
        if let previous = engine.activeController, previous !== self { previous.yieldPanel() }
        engine.activeController = self
        engine.refreshTheme()
        bundleID = client?.bundleIdentifier()
        appOptions = engine.appOptions(for: bundleID)
        resetModifierState()
        let center = NSWorkspace.shared.notificationCenter
        center.removeObserver(self, name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        // Nothing here may call back into the client: it is blocked until activateServer
        // returns. A reused session may be stale if another window of the same app
        // switched Chinese/English meanwhile, so re-apply the remembered state.
        // Back from another input method with "reset to Chinese" on (#25): Chinese, and
        // remembered where this field's state lives so the next app does not undo it.
        let reset = engine.consumeReturnReset()
        if reset { engine.asciiState.record(false, app: bundleID, appDefault: appOptions.asciiMode) }
        if ensureSession() != nil {
            applyAppOptions(newSession: false)
            applyPunctOption()
            if reset, let session = liveSession, session.option("ascii_mode") {
                DebugLog.write("ascii reset on return from another input source")
                session.setOption("ascii_mode", false)
            }
        }
    }

    @objc private func didWake(_ notification: Notification) {
        guard engine.activeController === self else { return }
        resetModifierState()
    }

    private func resetModifierState() {
        if menuHold.isArmed { engine.panel.hideHoldCue(animated: false) }
        // One snapshot for both views so a flag flip between reads can't desync them.
        let currentFlags = NSEvent.modifierFlags
        lastModifiers = currentFlags.intersection(.deviceIndependentFlagsMask)
        lastDeviceFlags = currentFlags.rawValue
        lastModifierKeyCode = nil
        menuHold.reset(flags: lastDeviceFlags)
    }

    /// Another field is taking over before this one was deactivated: drop the menu and any
    /// action result while this one still owns the panel, then clear the panel.
    /// State only: no sync, nothing sent to the old client while IMK is activating the new one.
    func yieldPanel() {
        menuHold.cancel()
        quickMenu = nil
        candidateDrawer = nil
        polish?.task?.cancel()
        polish = nil
        engine.panel.hide()
    }

    nonisolated override func deactivateServer(_ sender: Any!) {
        nonisolated(unsafe) let this = self, client = sender as? any IMKTextInput
        MainActor.assumeIsolated {
            DebugLog.write("deactivate app=\(this.bundleID ?? "?")")
            this.undoCapsLockSourceSwitch()
            this.rememberAsciiMode()
            NSWorkspace.shared.notificationCenter.removeObserver(this, name: NSWorkspace.didWakeNotification, object: nil)
            this.menuHold.cancel()
            this.liveSession?.cancelModifierTap()
            this.draftEndRect = .zero
            this.lastModifiers = []
            this.lastDeviceFlags = 0
            this.lastModifierKeyCode = nil
            this.closeMenu()
            this.cancelPolish()
            this.candidateDrawer = nil
            this.commitPending(client)
            this.recentText.reset()
            if this.ownsPanel { this.engine.panel.hide() }
            this.engine.usage.flush()
            if this.engine.activeController === this { this.engine.activeController = nil }
        }
        super.deactivateServer(sender)
    }

    nonisolated override func commitComposition(_ sender: Any!) {
        nonisolated(unsafe) let this = self, client = sender as? any IMKTextInput
        MainActor.assumeIsolated { this.commitPending(client) }
    }

    /// An AI action chosen while composing: the highlighted candidate goes into the field
    /// first (as Space would put it), and the action then works on that text. The raw
    /// composition and the candidate list are never handed to the action.
    func commitForAction(client: (any IMKTextInput)?) -> TextActionTarget.Commit {
        guard isComposing else { return .none }
        candidateDrawer = nil
        guard let session = liveSession, let client = client ?? textClient else { return .rejected }
        let before = session.context()
        guard let preview = before.commitTextPreview,
              before.confirmedActionCandidate(for: preview) != nil else { return .rejected }
        let succeeded = session.commitComposition()
        guard let committed = sync(client: client, source: .action) else { return .rejected }
        guard succeeded, !isComposing,
              let candidate = before.confirmedActionCandidate(for: committed) else { return .unverified }
        recentText.append(candidate)
        return .candidate(candidate)
    }

    private func commitPending(_ client: (any IMKTextInput)?) {
        candidateDrawer = nil
        if let session = liveSession, isComposing {
            if engine.commitCodeOnLeave {
                // Switching input source or clicking away: the keys typed stay as typed (#20).
                let code = session.context().composition.textOnLeave(input: session.input)
                session.clearComposition()
                compositionContext = RimeContextSnapshot()
                let target = client ?? textClient
                flushDraft(client: target)
                recentText.reset()
                if !code.isEmpty {
                    DebugLog.write("commit-code length=\(code.count)")
                    target?.insertText(code, replacementRange: NSRange(location: NSNotFound, length: 0))
                    hasMarkedText = false
                }
                if hasMarkedText { clearMarkedText(target) }
                if ownsPanel { engine.panel.hide() }
                return
            }
            session.commitComposition()
            sync(client: client ?? textClient, source: .leave)
        }
        // Leaving the field (click elsewhere, app switch): the draft goes into the app.
        if !draft.isEmpty {
            flushDraft(client: client ?? textClient)
        } else if hasMarkedText, !isComposing {
            clearMarkedText(client ?? textClient)
        }
    }

    nonisolated override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask([.keyDown, .flagsChanged]).rawValue)
    }

    // MARK: - Key handling

    nonisolated override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let received = event else { return false }
        nonisolated(unsafe) let this = self, client = sender as? any IMKTextInput, keyEvent = received
        return MainActor.assumeIsolated { this.handle(keyEvent, client: client) }
    }

    private func handle(_ event: NSEvent, client: (any IMKTextInput)?) -> Bool {
        // Event type and session state only — never the characters typed.
        engine.activeController = self
        guard let session = ensureSession() else {
            DebugLog.write("event type=\(event.type.rawValue) no-session maintaining=\(RimeEngine.shared.isMaintaining) initialized=\(RimeEngine.shared.isInitialized)")
            // Deploying (first run ≈ 10 s): keys pass through; say why once per deploy.
            if RimeEngine.shared.isMaintaining, event.type == .keyDown { engine.noteKeyDuringDeploy() }
            return false
        }
        engine.activeController = self
        punctAtEventStart = session.option("ascii_punct")
        defer { punctAtEventStart = nil }
        var handled = false

        switch event.type {
        case .keyDown:
            // Menu/draft keys may return before reaching RIME. Its ascii_composer
            // still saw the modifier press; clear that tap latch so the release
            // cannot turn a consumed Shift+key into an accidental mode switch.
            var forwardedToRime = false
            defer { if !forwardedToRime { session.cancelModifierTap() } }
            engine.lastUserKeyAt = Date()
            if menuHold.isArmed { engine.panel.hideHoldCue(animated: true) }
            menuHold.keyPressed() // a key while the modifier is down is a shortcut, not a hold
            if quickMenu != nil, handleMenuKey(event, client: client) { return true }
            if isMenuHotkey(event) {
                if menuAllowedHere(client: client) { openMenu(client: client) }
                else { engine.showStatus("这里没有输入位置：先点一下输入框") }
                return true
            }
            // Keys the polish flow does not consume go on to librime as usual.
            if polish != nil, handlePolishKey(event, client: client) { return true }
            if isPolishHotkey(event) { // AI actions, and 简繁转换 which needs no AI
                // Choose: translate, polish or one of the user's own. With nothing to work on, say so.
                if hasActionTarget(client: client) { openMenu(client: client, page: .ai) }
                else { engine.showStatus("没有可处理的文字：先打一段字，或选中一段文字") }
                return true
            }
            // A shortcut bound to one action runs it without the menu.
            if let bound = boundAction(for: event) {
                runBoundAction(bound, client: client)
                return true
            }
            // A pending draft (nothing being composed): Return / Esc confirm it, ⌫ edits
            // it, navigation and shortcuts confirm it and then reach the app.
            if !draft.isEmpty, !isComposing {
                let flags = event.modifierFlags
                switch DraftBuffer.decision(keyCode: event.keyCode, command: flags.contains(.command), control: flags.contains(.control)) {
                case .commit:
                    flushDraft(client: client)
                    return true
                case .commitAndPass:
                    flushDraft(client: client)
                    recentText.reset()
                    return false
                case .deleteBackward:
                    _ = draft.deleteBackward()
                    sync(client: client)
                    return true
                case .toEngine:
                    break
                }
            }
            var droppedDrawer = false
            if candidateDrawer != nil {
                if !isComposing {
                    candidateDrawer = nil
                } else if handleDrawerKey(event, client: client) {
                    return true
                } else {
                    droppedDrawer = candidateDrawer == nil
                }
            }
            if event.keyCode == 125, candidateDrawer == nil, isComposing,
               drawerEnabled, engine.arrowKeysFollowLayout,
               event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
               openCandidateDrawer(client: client, stepDown: true) {
                return true
            }
            guard let (keysym, mask) = RimeKey.translate(
                keyCode: event.keyCode,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                characters: event.characters,
                flags: event.modifierFlags.rawValue
            ) else {
                if droppedDrawer, ownsPanel, isComposing, quickMenu == nil, polish == nil {
                    showCandidates(compositionContext, client: client)
                }
                return false
            }
            if keysym == RimeKey.escape, appOptions.vimMode, !isComposing {
                session.setOption("ascii_mode", true)
                rememberAsciiMode()
                return false
            }
            engine.cancelStatus()
            forwardedToRime = true
            let wasComposing = isComposing
            handled = session.processKey(keysym, modifiers: mask)
            // IMK never delivers key-ups. Report the release of each real press (not
            // auto-repeats), as Weasel and fcitx do, so schemas can tell taps from a held
            // key: 万象's backspace limit otherwise swallows every ⌫ once the
            // composition is empty (zoolapp/aime#2).
            if !event.isARepeat { session.processKey(keysym, modifiers: mask | RimeKey.releaseMask) }
            DebugLog.write("keyDown kind=\(keysym < 0x80 ? "ascii" : "special") mask=\(mask) handled=\(handled) ascii=\(session.option("ascii_mode"))")
            if !handled {
                // Keys librime leaves alone (English mode, spaces, punctuation): with the
                // layer on they join the draft; otherwise they go to the app and are
                // remembered as recently typed text.
                let typed = Self.printableText(event)
                // English punctuation while composing: librime commits the candidate and
                // leaves the key alone. The commit goes first, and the key is inserted
                // here rather than handed back: the app's own insertion races ours and
                // replaces the preedit, losing the committed text.
                var committedFirst = false
                if typed != nil, wasComposing {
                    let committed = sync(client: client)
                    committedFirst = committed != nil || !isComposing
                }
                // A draft opens on words only (letters typed in English mode); a space,
                // digits or punctuation join an open draft and otherwise go to the app.
                if let typed, draftLayerActive, !draft.isEmpty || DraftBuffer.opensDraft(typed) {
                    appendToDraft(typed, client: client)
                    sync(client: client)
                    rememberAsciiMode()
                    return true
                }
                if let typed, committedFirst {
                    client?.insertText(typed, replacementRange: NSRange(location: NSNotFound, length: 0))
                    hasMarkedText = false
                    recentText.append(typed)
                    rememberAsciiMode()
                    return true
                }
                if let typed { recentText.append(typed) }
                else if event.keyCode == 51 { recentText.deleteBackward() }
                else { recentText.reset() }
            }

        case .flagsChanged:
            engine.lastUserKeyAt = Date()
            // Two views of the same event: the raw value keeps device-dependent bits
            // (left vs right ⌥/⌃/⌘) for the menu-hold state machine; librime only
            // understands the device-independent mask, which merges the sides.
            let deviceFlags = event.modifierFlags.rawValue
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Modifier transitions only (never character keys): safe to log for diagnosis.
            engine.logger.debug("flagsChanged keyCode=\(event.keyCode, privacy: .public) flags=\(flags.rawValue, privacy: .public) last=\(self.lastModifiers.rawValue, privacy: .public)")
            menuHold.key = engine.features.menuHoldKey
            let hasSides = deviceFlags & menuHold.key.deviceMask != 0
            defer {
                lastModifiers = flags
                lastDeviceFlags = deviceFlags
                lastModifierKeyCode = event.keyCode
            }
            DebugLog.write("flagsChanged keyCode=\(event.keyCode) flags=\(flags.rawValue) last=\(lastModifiers.rawValue) ascii=\(session.option("ascii_mode")) hasSides=\(hasSides)")
            // Catalyst repeats events. Without device bits the opposite side joining
            // has identical flags too, but a different modifier key code.
            guard deviceFlags != lastDeviceFlags ||
                    (!hasSides && lastModifierKeyCode != nil && lastModifierKeyCode != event.keyCode)
            else { return false }
            // Hold-to-open for the quick menu. The release after a fired hold is kept from
            // librime, where a lone modifier tap can switch Chinese/English.
            if menuHold.consumeRelease(deviceFlags) {
                // The release we just swallowed was part of the hold; clear librime's
                // tap latch so a surviving opposite-side key can't end the sequence
                // with a lone release that ascii_composer reads as a 中/英 toggle tap.
                session.cancelModifierTap()
                return true
            }
            var rejection: String?
            if let token = menuHold.modifiersChanged(deviceFlags, keyCode: event.keyCode) {
                if menuAllowedHere(client: client) {
                    scheduleMenuHold(token: token)
                } else {
                    rejection = "noInsertionPoint"
                    menuHold.cancel() // no insertion point: a held ⌥ here is not for AIME
                }
            } else if !menuHold.isArmed {
                rejection = menuHold.rejectionReason
                engine.panel.hideHoldCue(animated: true) // let go early, or another modifier joined
            }
            if let rejection, rejection != lastMenuHoldRejection {
                DebugLog.write("menu hold rejected=\(rejection)")
            }
            lastMenuHoldRejection = rejection
            // Side-only changes (left ⌥ held, right ⌥ joins) carry no keysym for librime.
            guard flags != lastModifiers else { return false }
            guard let keysym = RimeKey.keysym(forVirtualKey: event.keyCode) else { return false }
            if keysym == RimeKey.capsLock {
                capsSwitch.pressed(asciiBefore: session.option("ascii_mode"), at: Date())
                // Caps Lock toggles on a single event; report press + release.
                let mask = RimeKey.capsLockMask(fromCocoaFlags: flags.rawValue)
                handled = session.processKey(keysym, modifiers: mask)
                session.processKey(keysym, modifiers: mask | RimeKey.releaseMask)
            } else {
                let pressed = flags.rawValue & ~lastModifiers.rawValue != 0
                let mask = pressed
                    ? RimeKey.mask(fromCocoaFlags: lastModifiers.rawValue)
                    : RimeKey.mask(fromCocoaFlags: lastModifiers.rawValue) | RimeKey.releaseMask
                handled = session.processKey(keysym, modifiers: mask)
            }

        default:
            return false
        }

        sync(client: client)
        rememberAsciiMode()
        return handled
    }

    // MARK: - Draft layer (输入图层)

    /// The layer is on for this field: enabled in Settings, and the app is not one where
    /// keys must reach it at once (terminals, editors, launchers, password managers).
    var draftLayerActive: Bool {
        engine.features.draftLayer && !DraftBuffer.isExempt(
            appStartsInEnglish: appOptions.asciiMode == true, bundleID: bundleID, secureInput: IsSecureEventInputEnabled())
    }

    /// The hint under a pending draft, led by a 中 / 英 chip: in English mode keys join
    /// the draft as letters, which must not look like a composition that lost its candidates.
    private var draftHint: PanelState {
        let hold: String = switch engine.features.menuHoldKey {
        case .option: "长按 ⌥ 动作"
        case .optionLeft: "长按左⌥ 动作"
        case .optionRight: "长按右⌥ 动作"
        case .control: "长按 ⌃ 动作"
        case .controlLeft: "长按左⌃ 动作"
        case .controlRight: "长按右⌃ 动作"
        case .command: "长按 ⌘ 动作"
        case .commandLeft: "长按左⌘ 动作"
        case .commandRight: "长按右⌘ 动作"
        case .off: "⌃⌥M 动作"
        }
        var state = PanelState(status: "↩ 上屏   \(hold)")
        state.statusBadge = liveSession?.option("ascii_mode") == true ? "英" : "中"
        return state
    }

    /// A rejected action leaves the composition intact. Restore its candidates too.
    func restorePanelAfterStatus() {
        guard ownsPanel, quickMenu == nil, polish == nil else { return }
        if candidateDrawer != nil, isComposing {
            showCandidateDrawer(client: textClient, transition: .none)
        } else if isComposing {
            showCandidates(compositionContext, client: textClient)
        } else if !draft.isEmpty {
            engine.panel.show(draftHint, at: cursorRect(client: textClient))
        } else {
            engine.panel.hide()
        }
    }

    /// Text a key event types on its own (no ⌘ / ⌃), or nil for control and function keys.
    static func printableText(_ event: NSEvent) -> String? {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty,
              let characters = event.characters, let scalar = characters.unicodeScalars.first,
              scalar.value >= 0x20, scalar.value != 0x7f, !(0xF700...0xF8FF).contains(scalar.value) else { return nil }
        return characters
    }

    private func appendToDraft(_ text: String, client: (any IMKTextInput)?, includeInRecent: Bool = true) {
        let pending = draft
        if let overflow = draft.append(text, includeInRecent: includeInRecent) {
            // Too long for one marked run: the older part goes into the app.
            client?.insertText(overflow, replacementRange: NSRange(location: NSNotFound, length: 0))
            hasMarkedText = false
            recentText.append(pending)
        }
    }

    /// Puts the draft into the app (replacing the marked text that showed it).
    func flushDraft(client: (any IMKTextInput)?) {
        draftTimer?.cancel()
        guard !draft.isEmpty else { return }
        let pending = draft
        let text = draft.take()
        draftEndRect = .zero
        (client ?? textClient)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        hasMarkedText = false
        recentText.append(pending)
        if ownsPanel, !isComposing, quickMenu == nil, polish == nil { engine.panel.hide() }
    }

    /// Restarts the auto-commit countdown; it only runs while a draft is pending and
    /// nothing is being composed, picked from a menu, or processed by AI.
    private func scheduleDraftAutoCommit() {
        draftTimer?.cancel()
        let delay = engine.features.draftAutoCommit
        guard delay > 0, !draft.isEmpty, !isComposing, quickMenu == nil, polish == nil else { return }
        draftTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.isComposing, self.quickMenu == nil, self.polish == nil else { return }
            self.flushDraft(client: nil)
        }
    }

    // MARK: - Output

    /// Menu text replaces unconfirmed composition, after preserving an existing draft.
    /// Both continuous and closing insertions must leave no old preedit to restore.
    func insertMenuText(_ text: String, client: (any IMKTextInput)?) {
        guard let client = client ?? textClient else { return }
        candidateDrawer = nil
        if isComposing { liveSession?.clearComposition() }
        compositionContext = RimeContextSnapshot()
        flushDraft(client: client)
        client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        hasMarkedText = false
    }

    /// Marked text with InputMethodKit's own highlight attributes. Hand-made attributes
    /// (e.g. a raw underline style) do not survive the IMK XPC bridge on macOS 26+, and
    /// clients then insert the preedit as ordinary text — the raw pinyin stays in the
    /// document next to the committed characters.
    func markedText(_ text: String, converted: Int, selectedEnd: Int) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text)
        let length = (text as NSString).length
        guard length > 0 else { return result }
        let convertedEnd = max(0, min(converted, length))
        let selectionEnd = max(convertedEnd, min(selectedEnd, length))
        func apply(_ style: Int, _ range: NSRange) {
            guard range.length > 0,
                  let attributes = mark(forStyle: style, at: range) as? [NSAttributedString.Key: Any] else { return }
            result.addAttributes(attributes, range: range)
        }
        apply(kTSMHiliteConvertedText, NSRange(location: 0, length: convertedEnd))
        apply(kTSMHiliteSelectedRawText, NSRange(location: convertedEnd, length: selectionEnd - convertedEnd))
        apply(kTSMHiliteRawText, NSRange(location: selectionEnd, length: length - selectionEnd))
        return result
    }

    private func clearMarkedText(_ client: (any IMKTextInput)?) {
        client?.setMarkedText("", selectionRange: NSRange(location: 0, length: 0),
                              replacementRange: NSRange(location: NSNotFound, length: 0))
        hasMarkedText = false
        compositionContext = RimeContextSnapshot()
        if ownsPanel { engine.panel.hide() }
    }

    enum CommitSource { case key, action, leave }

    @discardableResult
    func sync(client: (any IMKTextInput)?, source: CommitSource = .key) -> String? {
        guard let session = liveSession, let client else { return nil }

        let committed = session.consumeCommit()
        if let text = committed {
            DebugLog.write("commit length=\(text.count) hadMarked=\(hasMarkedText) draft=\(draftLayerActive)")
            engine.usage.record(text, app: bundleID)
            // compositionContext still describes the menu before this key. Actions
            // record only their verified candidate later in commitForAction.
            let remember = source == .key && !compositionContext.isRawCodeCommit(text)
            // A commit of only punctuation or digits does not open a draft.
            if source != .action, draftLayerActive, !draft.isEmpty || DraftBuffer.opensDraft(text) {
                appendToDraft(text, client: client, includeInRecent: remember)
            } else {
                // Replace the marked run in one insertion. An action reads back only the new suffix.
                let pending = draft
                let insertion = draft.take() + text
                draftEndRect = .zero
                client.insertText(insertion, replacementRange: NSRange(location: NSNotFound, length: 0))
                hasMarkedText = false
                if remember {
                    recentText.append(pending)
                    recentText.append(text)
                } else {
                    recentText.reset()
                }
            }
        }
        if source == .leave {
            // IMK may request a commit without deactivating. Flush before clearing history.
            flushDraft(client: client)
            recentText.reset()
        }

        let previousPreedit = compositionContext.composition.preedit
        let context = session.context()
        compositionContext = context
        if committed != nil || !isComposing || context.composition.preedit != previousPreedit {
            candidateDrawer = nil
        }
        let theme = engine.panel.theme
        let inline = appOptions.inline ?? theme.inlinePreedit

        // Marked text: the client shows the composition inline, or a placeholder
        // space when the panel carries the preedit (keeps cursor tracking alive).
        // A pending draft comes first, styled as converted text.
        let draftPrefix = draft.text
        let draftLength = draftPrefix.utf16.count
        if !isComposing, !draftPrefix.isEmpty {
            client.setMarkedText(markedText(draftPrefix, converted: draftLength, selectedEnd: draftLength),
                                 selectionRange: NSRange(location: draftLength, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            hasMarkedText = true
        } else if isComposing {
            let showsPreview = theme.inlineCandidate && context.commitTextPreview != nil
            let preedit = showsPreview ? context.commitTextPreview! : context.composition.preedit
            // Never hand the client an empty marked string while composing: terminals
            // (Ghostty, iTerm2…) then think no composition is active and print the raw
            // keys, so pinyin letters end up interleaved with committed characters.
            // Without inline preedit a single space stands in for the composition.
            let body = inline ? preedit : " "
            let display = draftPrefix + body
            // The caret must index the string actually shown: the librime cursor is a
            // byte offset into the preedit, meaningless for the candidate preview.
            let caret = draftLength + (!inline ? 0
                : showsPreview ? body.utf16.count
                : min(context.composition.utf16Offset(ofUTF8: context.composition.cursorPosition), body.utf16.count))
            let attributed = markedText(display, converted: draftLength + (showsPreview ? body.utf16.count
                : context.composition.utf16Offset(ofUTF8: context.composition.selectionStart)),
                selectedEnd: draftLength + (showsPreview ? body.utf16.count
                : context.composition.utf16Offset(ofUTF8: context.composition.selectionEnd)))
            DebugLog.write("marked length=\(display.count) inline=\(inline) caret=\(caret) attrs=\(attributed.length > 0 ? attributed.attributes(at: 0, effectiveRange: nil).count : 0)")
            client.setMarkedText(attributed, selectionRange: NSRange(location: caret, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            hasMarkedText = true
        } else if hasMarkedText {
            client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            hasMarkedText = false
        }

        // A delayed old-context commit still reaches that client, but cannot replace
        // the shared panel belonging to the newly active field.
        guard ownsPanel else { return committed }
        scheduleDraftAutoCommit()
        // The quick menu or an action's result list owns the panel until it closes. A
        // modifier release (⌃⌥P lets go of ⌃ and ⌥) also lands here, and must not hide
        // or redraw over it (#31).
        guard quickMenu == nil, polish == nil else { return committed }
        guard isComposing else {
            // A pending draft shows a small hint under it (what the layer is waiting for).
            if draft.isEmpty {
                engine.panel.hide()
            } else {
                engine.panel.show(draftHint, at: cursorRect(client: client))
            }
            return committed
        }

        if candidateDrawer != nil {
            showCandidateDrawer(client: client, transition: .none)
            return committed
        }
        showCandidates(context, client: client)
        return committed
    }

    private func showCandidates(_ context: RimeContextSnapshot, client: (any IMKTextInput)?) {
        let composition = context.composition
        let start = composition.utf16Offset(ofUTF8: composition.selectionStart)
        let end = composition.utf16Offset(ofUTF8: composition.selectionEnd)
        let state = PanelState(
            preedit: composition.preedit,
            preeditSelection: NSRange(location: start, length: max(0, end - start)),
            candidates: context.candidates.enumerated().map { index, candidate in
                PanelState.Candidate(label: context.labels[safe: index] ?? "\(index + 1)", text: candidate.text, comment: candidate.comment)
            },
            highlightedIndex: context.highlightedIndex,
            pageNumber: context.pageNumber,
            isLastPage: context.isLastPage,
            showsMenuButton: engine.features.panelMenuButton,
            showsExpandButton: drawerEnabled && (!context.isLastPage || context.pageNumber > 0)
        )
        engine.panel.view.onMenu = { [weak self] in self?.openMenu(client: nil) }
        engine.panel.view.onToggleExpand = { [weak self] in _ = self?.openCandidateDrawer(client: nil, stepDown: false) }
        engine.panel.view.onSelect = { [weak self] index in self?.select(index) }
        engine.panel.view.onPage = { [weak self] backward in self?.page(backward: backward) }
        engine.panel.view.onScrollRows = nil
        engine.panel.view.forcePreedit = !(appOptions.inline ?? engine.panel.theme.inlinePreedit)
        engine.panel.show(state, at: cursorRect(client: client))
    }

    private func select(_ index: Int) {
        guard let session = liveSession else { return }
        session.selectCandidate(onCurrentPage: index)
        sync(client: textClient)
    }

    private func page(backward: Bool) {
        guard let session = liveSession else { return }
        session.changePage(backward: backward)
        sync(client: textClient)
    }

    /// Cursor rectangle in screen coordinates.
    func cursorRect(client: (any IMKTextInput)? = nil) -> NSRect {
        guard let client = client ?? textClient else { return .zero }
        // With a pending draft the panel follows where typing continues — its end — not
        // its first character: a draft that wraps over several lines would otherwise be
        // covered by the panel sitting under its first line.
        let anchor = draft.isEmpty ? 0 : draft.text.utf16.count
        func place(_ index: Int) -> NSRect? {
            var rect = NSRect.zero
            client.attributes(forCharacterIndex: index, lineHeightRectangle: &rect)
            // Some apps answer an index they cannot place with an empty rect at the
            // screen origin: try the next candidate then.
            return rect != .zero && rect.origin != .zero ? rect : nil
        }
        guard anchor > 0 else {
            draftEndRect = .zero // a new draft may start somewhere else
            return place(0) ?? .zero
        }
        if let rect = place(anchor) ?? beforeEnd(anchor, place) {
            draftEndRect = rect
            return rect
        }
        // Electron/Chromium has not laid out what was just put in the draft yet (it
        // answers empty for its end until the next key): keep the last end found rather
        // than jumping back to the start of the draft and forth again on the next key.
        if draftEndRect != .zero { return draftEndRect }
        return place(0) ?? .zero
    }

    /// The draft's end worked out from its last character, for apps that cannot place
    /// the end itself yet: that character's rect is its leading edge, so it is moved on
    /// by the advance of the character before it (same line). Without this the panel
    /// sits one character short and steps forward when the app catches up.
    private func beforeEnd(_ anchor: Int, _ place: (Int) -> NSRect?) -> NSRect? {
        guard var rect = place(anchor - 1) else { return nil }
        if anchor >= 2, let before = place(anchor - 2), before.minY == rect.minY, rect.minX > before.minX {
            rect.origin.x += rect.minX - before.minX
        }
        return rect
    }

    // MARK: - Menu

    nonisolated override func menu() -> NSMenu! {
        // NSMenu is not Sendable; IMK asks for it on the main thread.
        nonisolated(unsafe) var menu: NSMenu?
        nonisolated(unsafe) let this = self
        MainActor.assumeIsolated { menu = this.buildMenu() }
        return menu
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu(title: "AIME")
        func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        // No key equivalent: input menu shortcuts are live in every app, so ⌘, here would
        // shadow each app's own Settings shortcut (#6).
        menu.addItem(item(String(localized: "艾么输入法设置…"), #selector(openSettings(_:))))
        if let update = engine.pendingUpdate {
            menu.addItem(item(String(localized: "更新到 \(update.version)…"), #selector(openUpdate(_:))))
        }
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "重新部署"), #selector(deploy(_:))))
        menu.addItem(item(String(localized: "同步用户数据"), #selector(syncUserData(_:))))
        menu.addItem(item(String(localized: "打开用户文件夹"), #selector(openUserFolder(_:))))
        menu.addItem(item(String(localized: "打开日志文件夹"), #selector(openLogFolder(_:))))
        return menu
    }

    @objc func openSettings(_ sender: Any?) { openSettings(pane: nil) }

    /// Opens AIME Settings, optionally on a pane ("stats", "ai", …). A running
    /// Settings app is told to switch through a distributed notification.
    func openSettings(pane: String?) { Self.openSettings(pane: pane) }

    static func openSettings(pane: String?) {
        let configuration = NSWorkspace.OpenConfiguration()
        if let pane { configuration.arguments = ["--pane", pane] }
        let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/Applications/AIME Settings.app")
        let url = FileManager.default.fileExists(atPath: embedded.path) ? embedded
            : NSWorkspace.shared.urlForApplication(withBundleIdentifier: "app.zool.aime.settings")
        guard let url else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        if let pane {
            DistributedNotificationCenter.default().postNotificationName(
                .init("app.zool.aime.settings.showPane"), object: nil, userInfo: ["pane": pane], deliverImmediately: true)
        }
    }

    @objc func openUpdate(_ sender: Any?) { openSettings(pane: "overview") }
    @objc func deploy(_ sender: Any?) { engine.redeploy() }
    @objc func syncUserData(_ sender: Any?) { engine.syncUserData() }
    @objc func openUserFolder(_ sender: Any?) { NSWorkspace.shared.open(engine.paths.userDataDir) }
    @objc func openLogFolder(_ sender: Any?) { NSWorkspace.shared.open(engine.paths.logDir) }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
