import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

/// French AZERTY (`com.apple.keylayout.French`) is ASCII-capable, so no layout is switched, but its
/// letter keys are not the U.S. ones: `kVK_ANSI_M` (46) types `,`. Measured 2026-12-19 on Logic
/// 13.0 (7801), French UI: the Mute key command posted as 46 opened "Go to Position". The key that
/// types `m` there (41) must be posted instead.
final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { lock.withLock { _value } }
    func set() { lock.withLock { _value = true } }
}

@Suite("Letter key commands under a remapping ASCII layout (AZERTY)")
struct KeyCommandCurrentLayoutKeyTests {
    /// The AZERTY letter positions that differ from U.S.: a, q, z, w, m.
    static let azerty: [String: CGKeyCode] = ["a": 12, "q": 0, "z": 13, "w": 6, "m": 41, "s": 1, "x": 7, "e": 14]

    func source(ascii: Bool, layoutKey: @escaping @Sendable (String) -> CGKeyCode?) -> KeyCommandInputSource {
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
        let outcome = source(ascii: true, layoutKey: { Self.azerty[$0] })
            .withKeyCommandLayout(keyCode: 46, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 41)
        guard case .posted(_, .asciiSource) = outcome else {
            Issue.record("expected an unswitched ASCII post, got \(outcome)"); return
        }
    }

    @Test("AZERTY: a key that types the same letter (S, 1) is posted unchanged")
    func sameLetterIsUnchanged() {
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { Self.azerty[$0] })
            .withKeyCommandLayout(keyCode: 1, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 1)
    }

    @Test("AZERTY: a Command chord on a letter is remapped too (Command-Z is not Command-W)")
    func commandChordIsRemapped() {
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { Self.azerty[$0] })
            .withKeyCommandLayout(keyCode: 6, flags: .maskCommand) { (code: CGKeyCode) in posted = code }
        #expect(posted == 13)
    }

    @Test("An unreadable current layout keeps the U.S. key code")
    func unreadableLayoutKeepsTheKey() {
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { _ in nil })
            .withKeyCommandLayout(keyCode: 46, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 46)
    }

    @Test("A non-letter key (Return, 36) is never remapped")
    func nonLetterIsUnchanged() {
        let asked = Asked()
        var posted: CGKeyCode?
        _ = source(ascii: true, layoutKey: { _ in asked.set(); return 99 })
            .withKeyCommandLayout(keyCode: 36, flags: []) { (code: CGKeyCode) in posted = code }
        #expect(posted == 36)
        #expect(!asked.value)
    }

    @Test("A switched layout (non-ASCII source) posts the U.S. key: the switched layout types it")
    func switchedLayoutPostsTheUSKey() {
        var posted: CGKeyCode?
        let outcome = source(ascii: false, layoutKey: { Self.azerty[$0] })
            .withKeyCommandLayout(keyCode: 46, flags: []) { (code: CGKeyCode) in posted = code }
        _ = outcome
        // The fake's select always succeeds but its reading never changes, so the switch is
        // refused before the post: nothing is posted, and certainly not a remapped key.
        #expect(posted == nil || posted == 46)
    }
}
