import Foundation
import Testing
@testable import LiveDictateLogic

@Suite struct TypingPlanTests {
    @Test func typesDeltasThenOnlyTheFinishTail() {
        var plan = TypingPlan()
        #expect(plan.accept(delta: "Привет") == "Привет")
        #expect(plan.accept(delta: ", ми") == ", ми")
        #expect(plan.accept(delta: "") == "")
        #expect(plan.accept(final: "Привет, мир.") == "р.")
        #expect(plan.streamText == "Привет, мир.")
        #expect(plan.divergence == nil)
    }

    @Test func finishWithNothingNewTypesNothing() {
        var plan = TypingPlan()
        _ = plan.accept(delta: "готово")
        #expect(plan.accept(final: "готово") == "")
    }

    @Test func divergentFinalIsReportedNotTyped() {
        var plan = TypingPlan()
        _ = plan.accept(delta: "конфликтуют")
        #expect(plan.accept(final: "стартуют") == "")
        #expect(plan.divergence != nil)
        #expect(plan.streamText == "конфликтуют")
    }

    @Test func separatorPrecedesFirstTextOnlyOnce() {
        var plan = TypingPlan(leadingSeparator: " ")
        #expect(plan.accept(delta: "") == "")
        #expect(plan.accept(delta: " Да") == " Да")  // stream-leading space trimmed, separator added
        #expect(plan.accept(delta: " нет") == " нет")
        #expect(plan.streamText == "Да нет")
    }

    @Test func separatorAlsoAppliesWhenOnlyTheFinishHasText() {
        var plan = TypingPlan(leadingSeparator: " ")
        #expect(plan.accept(final: "Ок.") == " Ок.")
    }

    @Test func combiningMarkSplitAcrossDeltasStillMatchesFinal() {
        var plan = TypingPlan()
        _ = plan.accept(delta: "e")
        #expect(plan.accept(final: "e\u{301}t") == "\u{301}t")
        #expect(plan.divergence == nil)
    }

    @Test func separatorAfterPreviousDictation() {
        #expect(TypingPlan.separator(after: "") == "")
        #expect(TypingPlan.separator(after: "Готово.") == " ")
        #expect(TypingPlan.separator(after: "Готово.\n") == "")
    }

    /// The finish check follows the stream, so a corrected phrase on screen does
    /// not turn the stream's own tail into a divergence.
    @Test func finishTailIsUnaffectedByScreenCorrections() {
        var plan = TypingPlan()
        var ledger = PhraseLedger()
        var screen = SimulatedScreen()
        func type(_ s: String) { screen.type(s); ledger.typed(s, inputCount: 0) }
        type(plan.accept(delta: "Привет мир"))
        let n = ledger.closePhrase(endSample: 16_000)!
        type(plan.accept(delta: " как де"))
        guard case .edit(let e) = ledger.plan(phrase: n, offline: "Привет, мир.", guards: .init(sameApp: true, inputCount: 0))
        else { Issue.record("expected an edit"); return }
        screen.perform(e)
        ledger.apply(e)
        type(plan.accept(final: "Привет мир как дела"))
        #expect(plan.divergence == nil)
        #expect(screen.text == "Привет, мир. как дела")
        #expect(screen.text == ledger.screenText)
        #expect(ledger.streamText == plan.streamText)
    }
}

@Suite struct PhraseLedgerTests {
    static let ok = PhraseLedger.Guards(sameApp: true, inputCount: 7)

    /// Types `parts` as the stream would (each one a delta), closing a phrase at
    /// every nil, with the external-input counter at 7.
    static func ledger(_ parts: [String?], screen: inout SimulatedScreen) -> PhraseLedger {
        var l = PhraseLedger()
        var sample: Int64 = 0
        for part in parts {
            if let part {
                screen.type(part)
                l.typed(part, inputCount: 7)
            } else {
                sample += 16_000
                l.closePhrase(endSample: sample)
            }
        }
        return l
    }

    @Test func identicalTextChangesNothing() {
        var screen = SimulatedScreen()
        let l = Self.ledger(["Привет", ", мир.", nil], screen: &screen)
        #expect(l.plan(phrase: 0, offline: "Привет, мир.", guards: Self.ok) == .skip(.unchanged))
        // Surrounding whitespace in the offline result does not count as a change.
        #expect(l.plan(phrase: 0, offline: " Привет, мир.\n", guards: Self.ok) == .skip(.unchanged))
        // Nothing to do is decided before any guard: no misleading "external input" log.
        #expect(l.plan(phrase: 0, offline: "Привет, мир.", guards: .init(sameApp: false, inputCount: nil)) == .skip(.unchanged))
    }

    @Test func lastWordDiffers() {
        var screen = SimulatedScreen()
        var l = Self.ledger(["Сегодня хорошая по", "года", nil], screen: &screen)
        guard case .edit(let e) = l.plan(phrase: 0, offline: "Сегодня хорошая погода.", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        // Common prefix "Сегодня хорошая погода": nothing erased, "." appended.
        #expect(e.backspaces == 0)
        #expect(e.text == ".")
        var l2screen = SimulatedScreen()
        var l2 = Self.ledger(["Сегодня хорошая погоня", nil], screen: &l2screen)
        guard case .edit(let e2) = l2.plan(phrase: 0, offline: "Сегодня хорошая погода", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        #expect(e2.backspaces == 2)  // "ня"
        #expect(e2.text == "да")
        l2screen.perform(e2)
        l2.apply(e2)
        #expect(l2screen.text == "Сегодня хорошая погода")
        #expect(l2.screenText == l2screen.text)
        screen.perform(e)
        l.apply(e)
        #expect(screen.text == "Сегодня хорошая погода.")
        #expect(l.phrases[0].corrected)
        #expect(l.plan(phrase: 0, offline: "Другое", guards: Self.ok) == .skip(.alreadyCorrected))
    }

    /// Phrase N is re-checked while N+1 is already being typed: erase N's tail
    /// and everything after it, retype the corrected tail and the later text.
    @Test func correctionOfPhraseNWhileNPlus1IsTyping() {
        var screen = SimulatedScreen(" Before.")  // text that was there before the dictation
        var l = Self.ledger(["Первая фраза с ашипкой", nil, " Вторая на"], screen: &screen)
        #expect(l.phrases[1].lead == " ")
        #expect(l.phrases[1].screen == "Вторая на")
        guard case .edit(let e) = l.plan(phrase: 0, offline: "Первая фраза с ошибкой.", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        #expect(e.phraseBackspaces == "ашипкой".count)
        #expect(e.backspaces == "ашипкой".count + " Вторая на".count)
        #expect(e.text == "ошибкой." + " Вторая на")
        screen.perform(e)
        l.apply(e)
        #expect(screen.text == " Before.Первая фраза с ошибкой. Вторая на")
        // The stream goes on typing phrase N+1 after the correction.
        screen.type("чалась")
        l.typed("чалась", inputCount: 7)
        #expect(screen.text.hasSuffix(l.screenText))
        #expect(l.screenText == "Первая фраза с ошибкой. Вторая началась")
        #expect(l.streamText == "Первая фраза с ашипкой Вторая началась")
        // N+1 closes and is corrected after N was: only its own tail moves.
        let n1 = l.closePhrase(endSample: 48_000)!
        guard case .edit(let e1) = l.plan(phrase: n1, offline: "Вторая началась.", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        #expect(e1.backspaces == 0 && e1.text == ".")
        screen.perform(e1)
        l.apply(e1)
        #expect(screen.text == " Before." + l.screenText)
    }

    /// Later phrases that were themselves corrected are retyped as corrected.
    @Test func outOfOrderResultsKeepLaterCorrections() {
        var screen = SimulatedScreen()
        var l = Self.ledger(["раз два", nil, " три чатыре", nil], screen: &screen)
        guard case .edit(let e1) = l.plan(phrase: 1, offline: "три четыре", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        screen.perform(e1); l.apply(e1)
        guard case .edit(let e0) = l.plan(phrase: 0, offline: "Раз, два.", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        screen.perform(e0); l.apply(e0)
        #expect(screen.text == "Раз, два. три четыре")
        #expect(screen.text == l.screenText)
    }

    @Test func limitOnBackspaces() {
        var screen = SimulatedScreen()
        let long = String(repeating: "слово ", count: 20)  // 120 Characters after phrase 0
        let l = Self.ledger(["кот", nil, " " + long], screen: &screen)
        #expect(l.plan(phrase: 0, offline: "кит", guards: Self.ok)
            == .skip(.tooLong(backspaces: 2 + 1 + long.count, limit: 80)))
        // Exactly at the limit is allowed.
        let atLimit = PhraseLedger.Guards(sameApp: true, inputCount: 7, maxBackspaces: 2 + 1 + long.count)
        if case .edit = l.plan(phrase: 0, offline: "кит", guards: atLimit) {} else { Issue.record("expected an edit") }
    }

    @Test func guardsBlockTheEdit() {
        var screen = SimulatedScreen()
        let l = Self.ledger(["кот", nil], screen: &screen)
        #expect(l.plan(phrase: 0, offline: "кит", guards: .init(sameApp: false, inputCount: 7)) == .skip(.otherApp))
        #expect(l.plan(phrase: 0, offline: "кит", guards: .init(sameApp: true, inputCount: nil)) == .skip(.inputUnknown))
        #expect(l.plan(phrase: 0, offline: "кит", guards: .init(sameApp: true, inputCount: 9)) == .skip(.externalInput(2)))
        #expect(l.plan(phrase: 1, offline: "кит", guards: Self.ok) == .skip(.phraseOpen))
        #expect(l.plan(phrase: 5, offline: "кит", guards: Self.ok) == .skip(.unknownPhrase))
        // The tap was not running when the phrase began: unknown, not allowed.
        var blind = PhraseLedger()
        blind.typed("кот", inputCount: nil)
        blind.closePhrase(endSample: 1)
        #expect(blind.plan(phrase: 0, offline: "кит", guards: Self.ok) == .skip(.inputUnknown))
    }

    @Test func emptyOfflineResultNeverErases() {
        var screen = SimulatedScreen()
        let l = Self.ledger(["Что-то сказал", nil], screen: &screen)
        #expect(l.plan(phrase: 0, offline: "", guards: Self.ok) == .skip(.emptyOffline))
        #expect(l.plan(phrase: 0, offline: "  \n", guards: Self.ok) == .skip(.emptyOffline))
    }

    @Test func cyrillicYoAndEmojiCountAsOneBackspaceEach() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"  // man ZWJ woman ZWJ girl: 5 scalars, 1 Character
        let thumbs = "\u{1F44D}\u{1F3FD}"  // thumbs up + skin tone: 2 scalars, 4 UTF-16 units, 1 Character
        var screen = SimulatedScreen()
        // Decomposed "ё" (е + U+0308) on screen, precomposed offline: equal Characters.
        var l = Self.ledger(["Ещ", "е\u{308} \(thumbs) и \(family) тут", nil], screen: &screen)
        guard case .edit(let e) = l.plan(phrase: 0, offline: "Ещ\u{451} \(thumbs) и \(family) там", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        #expect(e.backspaces == 2)  // "ут" → "ам"; ё and the emoji are kept
        #expect(e.text == "ам")
        screen.perform(e); l.apply(e)
        #expect(screen.text == "Еще\u{308} \(thumbs) и \(family) там")
        // Erasing across emoji: one Delete per grapheme cluster, not per scalar or UTF-16 unit.
        var s2 = SimulatedScreen()
        let l2 = Self.ledger(["ок \(family)\(thumbs)", nil, " дальше"], screen: &s2)
        guard case .edit(let e2) = l2.plan(phrase: 0, offline: "ок.", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        #expect(e2.phraseBackspaces == 3)  // " ", the family, the thumbs
        #expect(e2.backspaces == 3 + 7)
        #expect(family.unicodeScalars.count == 5 && thumbs.utf16.count == 4 && family.count == 1)
        s2.perform(e2)
        #expect(s2.text == "ок. дальше")
    }

    @Test func leadIsKeptAndEmptyPhrasesAreNotClosed() {
        var l = PhraseLedger()
        l.typed(" ", inputCount: 1)  // separator from the previous dictation, before any text
        #expect(l.closePhrase(endSample: 8_000) == nil)  // nothing to re-check
        #expect(l.phrases.count == 1 && l.phrases[0].startSample == 8_000)
        l.typed("Да", inputCount: 2)
        #expect(l.phrases[0].lead == " " && l.phrases[0].stream == "Да" && l.phrases[0].inputMark == 2)
        #expect(l.closePhrase(endSample: 20_000) == 0)
        #expect(l.phrases[0].startSample == 8_000 && l.phrases[0].endSample == 20_000)
        #expect(l.phrases[1].startSample == 20_000)
        guard case .edit(let e) = l.plan(phrase: 0, offline: "Да.", guards: .init(sameApp: true, inputCount: 2))
        else { Issue.record("expected an edit"); return }
        #expect(e.backspaces == 0 && e.text == ".")
        l.apply(e)
        #expect(l.screenText == " Да.")
    }

    @Test func offlineTextShorterThanScreen() {
        var screen = SimulatedScreen()
        var l = Self.ledger(["ну это самое значит", nil], screen: &screen)
        guard case .edit(let e) = l.plan(phrase: 0, offline: "Ну это", guards: Self.ok)
        else { Issue.record("expected an edit"); return }
        #expect(e.backspaces == "ну это самое значит".count)  // differs from the first letter
        screen.perform(e); l.apply(e)
        #expect(screen.text == "Ну это")
    }
}

@Suite struct PhraseAudioBufferTests {
    @Test func phrasesAreCutAtEndpoints() {
        var b = PhraseAudioBuffer(maxSamples: 1_000)
        b.append((0..<300).map(Float.init))
        b.append((300..<500).map(Float.init))
        let first = b.takePhrase(endingAt: 350)
        #expect(first == (0..<350).map(Float.init))
        #expect(b.phraseStart == 350 && b.position == 500)
        b.append((500..<600).map(Float.init))
        #expect(b.takePhrase(endingAt: 600) == (350..<600).map(Float.init))
        #expect(b.takePhrase(endingAt: 600) == nil)  // empty phrase
        // An endpoint past what was pushed is clamped to the pushed audio.
        b.append([1, 2])
        #expect(b.takePhrase(endingAt: 10_000) == [1, 2])
    }

    @Test func overlongPhraseIsDroppedAndTheNextOneIsWhole() {
        var b = PhraseAudioBuffer(maxSamples: 100)
        for i in 0..<20 { b.append([Float](repeating: Float(i), count: 20)) }  // 400 samples, no endpoint
        #expect(b.takePhrase(endingAt: 390) == nil)
        b.append([Float](repeating: 99, count: 30))
        let next = b.takePhrase(endingAt: 430)
        #expect(next?.count == 40)
        #expect(next?.first == 19 && next?.last == 99)
    }
}

@Suite struct ChunkingTests {
    @Test func utf16ChunksNeverSplitSurrogatePairs() {
        let s = String(repeating: "a", count: 15) + "😀" + "b"
        let chunks = utf16Chunks(s)
        #expect(chunks.map(\.count) == [15, 3])
        #expect(String(utf16CodeUnits: chunks.flatMap { $0 }, count: chunks.flatMap { $0 }.count) == s)
    }
}

@Suite struct HotkeyTests {
    @Test func idsRoundTripAndUnknownFallsBackToDefault() {
        for key in Hotkey.all { #expect(Hotkey(id: key.id) == key) }
        #expect(Hotkey(id: "f12") == .default)
        #expect(Hotkey(id: "nonsense") == .default)
        // F12 (kVK_F12) is the default dictation key.
        #expect(Hotkey.default.id == "F12")
        #expect(Hotkey.default.functionKeycode == 111)
    }

    @Test func toggleTapFiresOnCleanQuickRelease() {
        var g = HotkeyState(kind: .modifier, mode: .toggle)
        #expect(g.key(down: true, at: 0) == .none)
        #expect(g.key(down: false, at: 0.2) == .press)
        #expect(g.key(down: true, at: 1) == .none)
        #expect(g.key(down: false, at: 1.6) == .none)  // too slow
        #expect(g.key(down: true, at: 2) == .none)
        g.otherInput()  // ⌥+key combo
        #expect(g.key(down: false, at: 2.1) == .none)
    }

    @Test func holdPressesAndReleases() {
        var g = HotkeyState(kind: .modifier, mode: .hold)
        #expect(g.key(down: true, at: 0) == .press)
        g.otherInput()
        #expect(g.key(down: false, at: 5) == .release)
    }
}

/// The hotkey's state comes from the key's real state, never from toggling: launching
/// the app with Right ⌘ held used to invert hold-to-talk for the whole run
/// (recording while up, stopping on press).
@Suite struct HotkeyStateTests {
    typealias Out = HotkeyState.Output

    @Test func launchWhileHeldIgnoresThatReleaseThenWorks() {
        for kind in [HotkeyState.Kind.modifier, .function] {
            var g = HotkeyState(kind: kind, mode: .hold)
            #expect(g.sync(down: true) == .none, "held at launch: not a press")
            #expect(g.heldAtStart && !g.isDown)
            #expect(g.key(down: true, at: 0.1) == .none, "repeats of the held state (autorepeat, other flags)")
            #expect(g.key(down: false, at: 1) == .none, "its release does not start anything")
            #expect(!g.heldAtStart)
            #expect(g.key(down: true, at: 2) == .press, "then it works the right way round")
            #expect(g.key(down: false, at: 3) == .release)
            #expect(g.key(down: true, at: 4) == .press)
            #expect(g.key(down: false, at: 5) == .release)
        }
    }

    @Test func launchWhileHeldInToggleModeIsNoTap() {
        var g = HotkeyState(kind: .modifier, mode: .toggle)
        #expect(g.sync(down: true) == .none)
        #expect(g.key(down: false, at: 0.1) == .none, "a quick release of a key held at launch is not a tap")
        #expect(g.key(down: true, at: 1) == .none)
        #expect(g.key(down: false, at: 1.2) == .press)
        // An F-key in toggle mode: press on down (the app toggles), release ignored by the app.
        var f = HotkeyState(kind: .function, mode: .toggle)
        #expect(f.sync(down: true) == .none)
        #expect(f.key(down: false, at: 0.1) == .none)
        #expect(f.key(down: true, at: 1) == .press)
        #expect(f.key(down: false, at: 1.1) == .release)
    }

    @Test func aLostKeyUpEndsTheHoldAtResync() {
        var g = HotkeyState(kind: .modifier, mode: .hold)
        #expect(g.key(down: true, at: 0) == .press)
        // The tap was disabled (tapDisabledByTimeout) and the key-up went by unseen.
        #expect(g.sync(down: false) == .release, "the dictation stops cleanly")
        #expect(!g.isDown)
        #expect(g.key(down: false, at: 2) == .none, "a late up changes nothing")
        #expect(g.key(down: true, at: 3) == .press, "the next press is a press, not a release")
        #expect(g.key(down: false, at: 4) == .release)
        // In toggle mode a tap in progress is forgotten, not fired.
        var t = HotkeyState(kind: .modifier, mode: .toggle)
        #expect(t.key(down: true, at: 0) == .none)
        #expect(t.sync(down: false) == .none)
        #expect(t.key(down: true, at: 1) == .none)
        #expect(t.key(down: false, at: 1.1) == .press)
    }

    @Test func aResyncThatAgreesChangesNothing() {
        var g = HotkeyState(kind: .modifier, mode: .hold)
        #expect(g.sync(down: false) == .none)
        #expect(g.key(down: true, at: 0) == .press)
        #expect(g.sync(down: true) == .none, "still held: still ours")
        #expect(!g.heldAtStart)
        #expect(g.key(down: false, at: 1) == .release)
        // Released while the tap was off after being held at start.
        var h = HotkeyState(kind: .function, mode: .hold)
        #expect(h.sync(down: true) == .none)
        #expect(h.sync(down: false) == .none)
        #expect(h.key(down: true, at: 1) == .press)
    }

    @Test func repeatedStatesAreNotToggles() {
        // State, not toggling: the same "down" twice is one press, an "up" without a down nothing.
        var g = HotkeyState(kind: .modifier, mode: .hold)
        #expect(g.key(down: false, at: 0) == .none)
        #expect(g.key(down: true, at: 1) == .press)
        #expect(g.key(down: true, at: 1.5) == .none)
        #expect(g.key(down: false, at: 2) == .release)
        #expect(g.key(down: false, at: 2.5) == .none)
    }

    @Test func onlyTheHotkeysOwnDeviceBitCounts() {
        let rightCommand = Hotkey.rightCommandTap
        let maskCommand: UInt64 = 0x10_0000  // device-independent ⌘ (CGEventFlags.maskCommand)
        #expect(rightCommand.isDown(flags: maskCommand | 0x10) == true)
        #expect(rightCommand.isDown(flags: maskCommand | 0x08) == false, "left ⌘ is not the hotkey")
        #expect(rightCommand.isDown(flags: maskCommand | 0x08 | 0x10) == true)
        #expect(rightCommand.isDown(flags: 0) == false)
        let rightOption = Hotkey.rightOptionTap
        let maskAlternate: UInt64 = 0x8_0000
        #expect(rightOption.isDown(flags: maskAlternate | 0x40) == true)
        #expect(rightOption.isDown(flags: maskAlternate | 0x20) == false, "left ⌥ is not the hotkey")
        #expect(Hotkey.default.isDown(flags: 0x10) == nil, "an F-key has no flag bit")

        // Left ⌘ pressed and released while Right ⌘ is the hold hotkey: nothing fires.
        var g = HotkeyState(hotkey: rightCommand, mode: .hold)
        for flags in [maskCommand | 0x08, 0] {
            #expect(g.key(down: rightCommand.isDown(flags: flags)!, at: 0) == .none)
        }
        #expect(g.key(down: rightCommand.isDown(flags: maskCommand | 0x10)!, at: 1) == .press)
        // Left ⌘ joins and leaves while Right ⌘ is held: still held.
        #expect(g.key(down: rightCommand.isDown(flags: maskCommand | 0x18)!, at: 2) == .none)
        #expect(g.key(down: rightCommand.isDown(flags: maskCommand | 0x10)!, at: 3) == .none)
        #expect(g.key(down: rightCommand.isDown(flags: 0)!, at: 4) == .release)
    }

    /// Review I1: a flagsChanged posted by another process (Keyboard Maestro, a
    /// password manager's auto-type) while Right ⌘ is held must not end or start
    /// a dictation, whatever device bits it carries.
    @Test func onlyTheHotkeysOwnEventDrivesItsState() {
        let hk = Hotkey.rightCommandTap
        let shift: Int64 = 56, leftCommand: Int64 = 55
        let maskCommand: UInt64 = 0x10_0000, maskShift: UInt64 = 0x2_0000
        #expect(HotkeyState.route(flagsChangedKeycode: 54, flags: maskCommand | 0x10, hotkey: hk) == .key(down: true))
        #expect(HotkeyState.route(flagsChangedKeycode: 54, flags: 0, hotkey: hk) == .key(down: false))
        #expect(HotkeyState.route(flagsChangedKeycode: shift, flags: maskShift | 0x02, hotkey: hk) == .other,
                "a Shift without Right ⌘'s bit is not a release")
        #expect(HotkeyState.route(flagsChangedKeycode: shift, flags: 0x10, hotkey: hk) == .other,
                "a stray 0x10 on a Shift-up is not a press")
        #expect(HotkeyState.route(flagsChangedKeycode: leftCommand, flags: maskCommand | 0x08, hotkey: hk) == .other)
        #expect(HotkeyState.route(flagsChangedKeycode: 54, flags: 0x10, hotkey: .default) == nil, "an F-key hotkey")

        // Through the state, hold mode: Right ⌘ down, a synthetic Shift down/up with
        // no 0x10, then one with a stray 0x10, then Right ⌘ up.
        var g = HotkeyState(hotkey: hk, mode: .hold)
        func feed(_ keycode: Int64, _ flags: UInt64, _ t: Double) -> HotkeyState.Output {
            switch HotkeyState.route(flagsChangedKeycode: keycode, flags: flags, hotkey: hk) {
            case .key(let down): return g.key(down: down, at: t)
            case .other: g.otherInput(); return .none
            case nil: return .none
            }
        }
        #expect(feed(54, maskCommand | 0x10, 0) == .press)
        #expect(feed(shift, maskShift | 0x02, 1) == .none, "no release mid-hold")
        #expect(feed(shift, 0, 1.1) == .none)
        #expect(g.isDown)
        #expect(feed(54, 0, 2) == .release)
        #expect(feed(shift, 0x10, 3) == .none, "no press from a stray bit")
        #expect(!g.isDown)
        // Toggle mode: the other modifier makes it a combo, not a tap.
        var t = HotkeyState(hotkey: hk, mode: .toggle)
        #expect(t.key(down: true, at: 0) == .none)
        if HotkeyState.route(flagsChangedKeycode: shift, flags: maskShift | 0x02 | 0x10, hotkey: hk) == .other {
            t.otherInput()
        }
        #expect(t.key(down: false, at: 0.2) == .none)
    }

    @Test func kindFollowsTheHotkey() {
        #expect(HotkeyState(hotkey: .default, mode: .hold).kind == .function)
        #expect(HotkeyState(hotkey: .rightOptionTap, mode: .toggle).kind == .modifier)
    }
}

@Suite struct ModelCatalogTests {
    @Test func catalogPinsBothModels() {
        #expect(ModelCatalog.all.map(\.id) == ["gigaam-v4", "gigaam-multilingual-v2"])
        #expect(ModelCatalog.default == ModelCatalog.small)
        let small = ModelCatalog.small, large = ModelCatalog.large
        #expect(small.fileName == "gigaam-v4-rnnt-q8_0.gguf")
        #expect(small.expectedSize == 270_912_032)
        #expect(small.expectedSHA256 == "14ad051b9e61a732aca2b7de8466553a64a6d6749341f2440cc5afa59c4ebe53")
        #expect(small.url.absoluteString.hasSuffix("/395373afe9eae8f21834bb8f43c3623c9da3c220/gigaam-v4-rnnt-q8_0.gguf"))
        #expect(large.fileName == "gigaam-multilingual-v2-rnnt-q8_0.gguf")
        #expect(large.expectedSize == 867_834_368)
        #expect(large.expectedSHA256 == "8f51325379f1a82eb6b96af1c21e3e9ab1b93177ab95d7dd5e5d6af382ac9d3f")
        #expect(large.url.absoluteString == "https://huggingface.co/audio-cpp/audio.cpp-gguf/resolve/"
            + "6ce7ba8b319aa35d385a9481d69fc03de14ac72f/GigaAM-ASR-GGUF/gigaam-multilingual-v2-rnnt-q8_0.gguf")
        #expect(small.megabytes == 271 && large.megabytes == 868)
        #expect(large.languages.count == 21 && large.languages.prefix(2) == ["ru", "en"])
        #expect(!small.supportsLanguageHint && large.supportsLanguageHint)
        for m in ModelCatalog.all {
            #expect(m.expectedSHA256.count == 64 && m.expectedSHA256.allSatisfy(\.isHexDigit))
            #expect(m.url.lastPathComponent == m.fileName)
            #expect(!m.url.absoluteString.contains("/main/"), "pinned to a revision")
        }
        #expect(Set(ModelCatalog.all.map(\.fileName)).count == ModelCatalog.all.count, "files coexist")
    }

    @Test func unknownOrMissingSelectionIsTheSmallModel() {
        #expect(ModelCatalog.resolve(id: nil) == ModelCatalog.small)
        #expect(ModelCatalog.resolve(id: "whisper") == ModelCatalog.small)
        #expect(ModelCatalog.resolve(id: "gigaam-multilingual-v2") == ModelCatalog.large)
    }

    @Test func onboardingNeedsBothPermissionsAndAnyOneModel() {
        let none: Set<String> = [], small: Set<String> = ["gigaam-v4"], large: Set<String> = ["gigaam-multilingual-v2"]
        #expect(!ModelCatalog.onboardingComplete(microphone: true, accessibility: true, installed: none))
        #expect(ModelCatalog.onboardingComplete(microphone: true, accessibility: true, installed: small))
        #expect(ModelCatalog.onboardingComplete(microphone: true, accessibility: true, installed: large))
        #expect(!ModelCatalog.onboardingComplete(microphone: false, accessibility: true, installed: small))
        #expect(!ModelCatalog.onboardingComplete(microphone: true, accessibility: false, installed: small))
        #expect(!ModelCatalog.onboardingComplete(microphone: true, accessibility: true, installed: ["stale-id"]))
        // The diarization model is downloadable but not a recognition model: it alone does not count.
        let diar: Set<String> = [ModelCatalog.diarization.id]
        #expect(!ModelCatalog.onboardingComplete(microphone: true, accessibility: true, installed: diar))
        #expect(ModelCatalog.onboardingComplete(microphone: true, accessibility: true, installed: diar.union(small)))
    }

    @Test func settingsModelsListsEveryDownloadableModelRecognitionFirst() {
        #expect(ModelCatalog.downloadable.map(\.id)
            == ["gigaam-v4", "gigaam-multilingual-v2", "nemotron-3-diarization", "gigaedge-tts"])
    }

    @Test func deletingTheSelectedModelUnloadsItAndLeavesItMissing() {
        let small = ModelCatalog.small, large = ModelCatalog.large
        func plan(_ m: ModelSpec, selected: String? = "gigaam-v4", speakers: Bool = false, dictating: Bool = false,
                  downloading: String? = nil, retranscribing: String? = nil) -> ModelCatalog.Deletion {
            ModelCatalog.deletion(of: m, selectedID: selected, speakersOn: speakers, dictating: dictating,
                                  downloadingID: downloading, retranscribingID: retranscribing)
        }
        #expect(plan(small) == .init(unloadsDictationModel: true))
        #expect(plan(small, selected: nil) == .init(unloadsDictationModel: true), "nil selects the default")
        #expect(plan(large) == .init(), "not selected: only the file goes")
        #expect(plan(large, selected: large.id) == .init(unloadsDictationModel: true))
        // Blocked while it downloads, while any dictation records, while a recording is re-transcribed with it.
        #expect(plan(small, downloading: small.id).blocked == .downloading)
        #expect(plan(large, dictating: true).blocked == .dictating, "the loaded model may be the previous selection")
        #expect(plan(large, retranscribing: large.id).blocked == .retranscribing)
        #expect(plan(large, retranscribing: small.id).blocked == nil)
        // A missing selection afterwards: refused, never replaced by the other model.
        #expect(ModelCatalog.readiness(selectedID: small.id, installed: [large.id])
            == .selectedMissing(small, othersInstalled: true))
    }

    @Test func deletingTheDiarizationModelFreesItAndSwitchesSpeakersOff() {
        let diar = ModelCatalog.diarization
        func plan(speakers: Bool, dictating: Bool = false, downloading: String? = nil) -> ModelCatalog.Deletion {
            ModelCatalog.deletion(of: diar, selectedID: "gigaam-v4", speakersOn: speakers, dictating: dictating,
                                  downloadingID: downloading, retranscribingID: nil)
        }
        #expect(plan(speakers: true) == .init(releasesDiarizer: true, switchesSpeakersOff: true))
        #expect(plan(speakers: false) == .init(releasesDiarizer: true))
        #expect(plan(speakers: true, dictating: true).blocked == nil, "dictation does not use it")
        #expect(!plan(speakers: true).unloadsDictationModel)
        #expect(plan(speakers: true, downloading: diar.id).blocked == .downloading)
    }

    @Test func aMissingSelectionIsNeverReplacedByTheOtherModel() {
        #expect(ModelCatalog.readiness(selectedID: "gigaam-v4", installed: ["gigaam-v4"]) == .ready(ModelCatalog.small))
        #expect(ModelCatalog.readiness(selectedID: "gigaam-multilingual-v2", installed: ["gigaam-v4"])
            == .selectedMissing(ModelCatalog.large, othersInstalled: true))
        #expect(ModelCatalog.readiness(selectedID: nil, installed: [])
            == .selectedMissing(ModelCatalog.small, othersInstalled: false))
        #expect(ModelCatalog.readiness(selectedID: "gigaam-multilingual-v2",
                                       installed: ["gigaam-v4", "gigaam-multilingual-v2"]) == .ready(ModelCatalog.large))
    }

    @Test func theFirstModelDownloadedBecomesTheSelection() {
        // Fresh install, the large model downloaded first: it is the only one, so it is used.
        #expect(ModelCatalog.selectionAfterDownload(selectedID: nil, downloadedID: "gigaam-multilingual-v2",
                                                    installed: ["gigaam-multilingual-v2"]) == "gigaam-multilingual-v2")
        // The selected model is on disk: a second download does not change it.
        #expect(ModelCatalog.selectionAfterDownload(selectedID: "gigaam-v4", downloadedID: "gigaam-multilingual-v2",
                                                    installed: ["gigaam-v4", "gigaam-multilingual-v2"]) == "gigaam-v4")
        // The large model is selected but missing and the small one is downloaded first: it is
        // the only model on disk, so it becomes the selection (otherwise nothing would work).
        #expect(ModelCatalog.selectionAfterDownload(selectedID: "gigaam-multilingual-v2", downloadedID: "gigaam-v4",
                                                    installed: ["gigaam-v4"]) == "gigaam-v4")
        // Another model was already on disk: no silent switch.
        #expect(ModelCatalog.selectionAfterDownload(selectedID: "gigaam-multilingual-v2", downloadedID: "gigaam-v4",
                                                    installed: ["gigaam-v4", "other"]) == "gigaam-multilingual-v2")
        // The selected model itself was downloaded.
        #expect(ModelCatalog.selectionAfterDownload(selectedID: "gigaam-multilingual-v2",
                                                    downloadedID: "gigaam-multilingual-v2",
                                                    installed: ["gigaam-v4", "gigaam-multilingual-v2"])
            == "gigaam-multilingual-v2")
    }

    @Test func languageHintOnlyForMultilingual() {
        #expect(ModelCatalog.languageHints(for: ModelCatalog.small).isEmpty)
        let hints = ModelCatalog.languageHints(for: ModelCatalog.large)
        #expect(hints.first == "" && hints.contains("ru-en") && hints.contains("es") && hints.count == 23)
        #expect(ModelCatalog.effectiveLanguage("es", for: ModelCatalog.small) == "")
        #expect(ModelCatalog.effectiveLanguage(" ES ", for: ModelCatalog.large) == "es")
        #expect(ModelCatalog.effectiveLanguage("ru-en", for: ModelCatalog.large) == "ru-en")
        #expect(ModelCatalog.effectiveLanguage("xx", for: ModelCatalog.large) == "")
        #expect(ModelCatalog.effectiveLanguage("", for: ModelCatalog.large) == "")
    }
}

@Suite struct SettingsTabTests {
    /// The toolbar order; the raw values are stored (the pane shown last), so they stay.
    @Test func tabsInToolbarOrder() {
        #expect(SettingsTab.allCases == [.general, .recognition, .models, .speakers, .corrections, .recordings])
        #expect(SettingsTab.allCases.map(\.rawValue)
            == ["general", "recognition", "models", "speakers", "corrections", "recordings"])
    }
}

/// My Recordings' app column: the installed app's name, else this fallback.
@Suite struct AppNameTests {
    @Test func fallbackIsTheLastComponentOfTheBundleID() {
        #expect(AppName.fallback(bundleId: "com.apple.TextEdit") == "TextEdit")
        #expect(AppName.fallback(bundleId: "com.apple.mail") == "mail", "not installed: as the id spells it")
        #expect(AppName.fallback(bundleId: "single") == "single")
        #expect(AppName.fallback(bundleId: nil) == "—")
        #expect(AppName.fallback(bundleId: "") == "—")
    }

    @Test func theNameFollowsTheInterfaceLanguage() {
        // Mail's InfoPlist.loctable (abridged) on a Mac whose system language is Russian.
        let mail: [String: [String: String]] = ["en": ["CFBundleName": "Mail"], "ru": ["CFBundleDisplayName": "Почта"]]
        let info = ["CFBundleName": "Mail"]
        #expect(AppName.pick(language: "en", loctable: mail, lprojStrings: nil, info: info, finder: "Почта") == "Mail")
        #expect(AppName.pick(language: "ru", loctable: mail, lprojStrings: nil, info: info, finder: "Почта") == "Почта")
        #expect(AppName.pick(language: "ru", loctable: ["ru_RU": ["CFBundleName": "Заметки"]], lprojStrings: nil,
                             info: nil, finder: nil) == "Заметки", "a regional key")
        // An older app: <language>.lproj/InfoPlist.strings; display name before bundle name.
        #expect(AppName.pick(language: "ru", loctable: nil,
                             lprojStrings: ["CFBundleName": "Ред", "CFBundleDisplayName": "Редактор"],
                             info: info, finder: nil) == "Редактор")
        // Not localized: Info.plist, then Finder's name (without ".app").
        #expect(AppName.pick(language: "ru", loctable: mail.filter { $0.key == "en" }, lprojStrings: nil,
                             info: ["CFBundleName": "Ghostty"], finder: nil) == "Ghostty")
        #expect(AppName.pick(language: "en", loctable: nil, lprojStrings: nil, info: nil, finder: "Tool.app") == "Tool")
        #expect(AppName.pick(language: "en", loctable: nil, lprojStrings: nil, info: [:], finder: nil) == nil)
    }

    @Test func displayNamesLoseTheirAppExtension() {
        #expect(AppName.cleaned("Mail") == "Mail")
        #expect(AppName.cleaned("Mail.app") == "Mail")
        #expect(AppName.cleaned("Visual Studio Code.APP") == "Visual Studio Code")
        #expect(AppName.cleaned("  ") == nil)
        #expect(AppName.cleaned(".app") == nil)
    }
}

/// My Recordings' Play/Stop.
@Suite struct RecordingPlaybackTests {
    @Test func playToggles() {
        var p = RecordingPlayback()
        #expect(p.handle(.toggle("a", dictating: false)) == .play("a") && p.playing == "a")
        #expect(p.handle(.toggle("a", dictating: false)) == .stop && p.playing == nil)
        #expect(p.handle(.toggle("a", dictating: false)) == .play("a"))
        #expect(p.handle(.toggle("b", dictating: false)) == .play("b") && p.playing == "b", "one at a time: b replaces a")
        #expect(p.handle(.finished("a")) == .none && p.playing == "b", "a late end of a changes nothing")
        #expect(p.handle(.finished("b")) == .none && p.playing == nil)
    }

    @Test func otherActionsStopIt() {
        for event: RecordingPlayback.Event in [.selected("b"), .selected(nil), .deleted("a"), .deletedAll,
                                                .windowClosed, .quit, .retranscribing("b"), .dictationStarted] {
            var p = RecordingPlayback()
            _ = p.handle(.toggle("a", dictating: false))
            #expect(p.handle(event) == .stop, "\(event)")
            #expect(p.playing == nil)
        }
    }

    /// Review: Play during a dictation would be typed into the target app by the microphone.
    @Test func playIsRefusedWhileDictating() {
        var p = RecordingPlayback()
        #expect(p.handle(.toggle("a", dictating: true)) == .refuse && p.playing == nil)
        _ = p.handle(.toggle("a", dictating: false))
        #expect(p.handle(.toggle("b", dictating: true)) == .refuse && p.playing == "a", "nothing replaced")
        #expect(p.handle(.toggle("a", dictating: true)) == .stop && p.playing == nil, "Stop always works")
    }

    @Test func unrelatedEventsLeaveItPlaying() {
        var p = RecordingPlayback()
        _ = p.handle(.toggle("a", dictating: false))
        #expect(p.handle(.selected("a")) == .none, "reselecting the same one")
        #expect(p.handle(.deleted("b")) == .none)
        #expect(p.playing == "a")
        var idle = RecordingPlayback()
        #expect(idle.handle(.dictationStarted) == .none && idle.handle(.windowClosed) == .none)
    }
}
