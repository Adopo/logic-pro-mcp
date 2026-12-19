import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

/// French AZERTY (`com.apple.keylayout.French`) is ASCII-capable, so no layout is switched, but its
/// letter keys are not the U.S. ones: `kVK_ANSI_M` (46) types `,`. Measured 2026-12-19 on Logic
/// 13.0 (7801), French UI: the Mute key command posted as 46 opened "Go to Position". The key that
/// types `m` there (41) must be posted instead.
@Suite("Letter key commands under a remapping ASCII layout (AZERTY)")
struct KeyCommandCurrentLayoutKeyTests {
    /// Where AZERTY types these letters (a, q, z, w and m differ from U.S.), with or without Command.
    static let azerty: [String: CGKeyCode] = ["a": 12, "q": 0, "z": 13, "w": 6, "m": 41, "s": 1, "x": 7, "e": 14, "d": 2]
    /// "Dvorak - QWERTY ⌘": Dvorak letters without Command, U.S. letters with it.
    static let dvorak: [String: CGKeyCode] = ["d": 4, "h": 38, "s": 41, "z": 44, "m": 46]
    static func dvorakQwertyCommand(_ letter: String, _ command: Bool) -> CGKeyCode? {
        command ? CGEventChannel.Shortcut.usLetters.first { $0.value == letter }?.key : dvorak[letter]
    }

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked = false
        var asked: Bool { lock.withLock { _asked } }
        func mark() { lock.withLock { _asked = true } }
    }

    private final class SwitchingTIS: @unchecked Sendable {
        private let lock = NSLock()
        private var current = "com.apple.inputmethod.Korean.2SetKorean"
        func read() -> CGEventChannel.InputSourceReading {
            lock.withLock { .init(id: current, isASCIICapable: current.hasPrefix("com.apple.keylayout.")) }
        }
        func select(_ id: String) -> Bool { lock.withLock { current = id }; return true }
    }

    func source(ascii: Bool, layoutKey: @escaping @Sendable (String, Bool) -> CGKeyCode?) -> KeyCommandInputSource {
        KeyCommandInputSource(
            currentInputSource: { CGEventChannel.InputSourceReading(id: ascii ? "com.apple.keylayout.French" : "com.apple.inputmethod.Korean.2SetKorean", isASCIICapable: ascii) },
            asciiCapableLayoutID: { "com.apple.keylayout.ABC" },
            selectInputSource: { _ in true },
            layoutLetter: { _, code in CGEventChannel.Shortcut.usLetters[code] },
            layoutIsEnabled: { _ in true },
            currentLayoutKeyCode: layoutKey,
            sleepMicros: { _ in }
        )
    }

    @Test("AZERTY: Mute (U.S. M, 46) is posted as the key that types m (41)")
    func muteIsPostedAsTheAzertyM() {
        var posted: CGKeyCode?
        let outcome = source(ascii: true, layoutKey: { letter, _ in Self.azerty[letter] })
            .withKeyCommandLayout(keyCode: 46, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 41)
        guard case .posted(_, .asciiSource) = outcome else {
            Issue.record("expected an unswitched ASCII post, got \(outcome)"); return
        }
    }

    @Test("AZERTY: a key that types the same letter (S, 1) is posted unchanged")
    func sameLetterIsUnchanged() {
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { letter, _ in Self.azerty[letter] })
            .withKeyCommandLayout(keyCode: 1, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 1)
    }

    @Test("AZERTY: Command-Z is posted on the key that types z under Command (13), not ⌘W (6)")
    func azertyCommandChordIsRemapped() {
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { letter, _ in Self.azerty[letter] })
            .withKeyCommandLayout(keyCode: 6, flags: .maskCommand) { (code: CGKeyCode) in posted = code }
        #expect(posted == 13)
    }

    @Test("Dvorak - QWERTY ⌘: Command-D keeps the U.S. key (2) because the Command table is QWERTY")
    func dvorakQwertyCommandKeepsUSKeys() {
        var posted: CGKeyCode?
        let tis = source(ascii: true, layoutKey: { Self.dvorakQwertyCommand($0, $1) })
        _ = tis.withKeyCommandLayout(keyCode: 2, flags: .maskCommand) { (code: CGKeyCode) in posted = code }
        #expect(posted == 2)
        var plain: CGKeyCode?
        _ = tis.withKeyCommandLayout(keyCode: 46, flags: []) { (code: CGKeyCode) in plain = code }
        #expect(plain == 46)  // Dvorak types m on 46 as well
        var s: CGKeyCode?
        _ = tis.withKeyCommandLayout(keyCode: 1, flags: []) { (code: CGKeyCode) in s = code }
        #expect(s == 41)      // and s on 41 without Command
    }

    @Test("An unreadable current layout keeps the U.S. key code")
    func unreadableLayoutKeepsTheKey() {
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { _, _ in nil })
            .withKeyCommandLayout(keyCode: 46, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 46)
    }

    @Test("A non-letter key (Return, 36) is never remapped")
    func nonLetterIsUnchanged() {
        let probe = Probe()
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { _, _ in probe.mark(); return 99 })
            .withKeyCommandLayout(keyCode: 36, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 36)
        #expect(!probe.asked)
    }

    @Test("A switched layout (2-Set Korean to ABC) posts the U.S. key, never a remapped one")
    func switchedLayoutPostsTheUSKey() {
        let tis = SwitchingTIS()
        let probe = Probe()
        let input = KeyCommandInputSource(
            currentInputSource: { tis.read() },
            asciiCapableLayoutID: { "com.apple.keylayout.ABC" },
            selectInputSource: { tis.select($0) },
            layoutLetter: { _, code in CGEventChannel.Shortcut.usLetters[code] },
            layoutIsEnabled: { _ in true },
            currentLayoutKeyCode: { _, _ in probe.mark(); return 41 },
            sleepMicros: { _ in }
        )
        var posted: CGKeyCode?
        let outcome = input.withKeyCommandLayout(keyCode: 46, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 46)
        #expect(!probe.asked)
        guard case .posted(_, .switched) = outcome else {
            Issue.record("expected a switched post, got \(outcome)"); return
        }
    }

    @Test("Tempo entry text: integral without separator, fractional with the locale's separator")
    func tempoEntryText() {
        #expect(AccessibilityChannel.tempoEntryText(97, locale: Locale(identifier: "fr_FR")) == "97")
        #expect(AccessibilityChannel.tempoEntryText(97.5, locale: Locale(identifier: "fr_FR")) == "97,5")
        #expect(AccessibilityChannel.tempoEntryText(97.5, locale: Locale(identifier: "en_US")) == "97.5")
        #expect(AccessibilityChannel.tempoEntryText(97.00001, locale: Locale(identifier: "fr_FR")) == "97")
        #expect(AccessibilityChannel.tempoEntryText(100.25, locale: Locale(identifier: "de_DE")) == "100,25")
    }
}
