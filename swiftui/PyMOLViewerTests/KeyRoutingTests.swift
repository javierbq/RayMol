import XCTest
import AppKit
import SwiftUI
@testable import RayMol

/// Coverage for KeyRouting.token — the pure NSEvent-facts → PyMOL key-token
/// classifier behind cmd.set_key dispatch (#258).
///
/// The NSEvent monitor itself lives in ContentView and cannot be unit-tested
/// (a test cannot press a key), so ALL the routing policy lives here in a pure
/// function and is pinned down here instead.
final class KeyRoutingTests: XCTestCase {

    // Convenience: classify with no modifiers, neither field focused nor editing.
    //   focused: true  → textFieldFocused only (empty field, Tier A applies)
    //   editing: true  → textFieldFocused AND textEditingActive (Tier A+B apply)
    private func tok(_ keyCode: UInt16,
                     _ chars: String? = nil,
                     _ mods: NSEvent.ModifierFlags = [],
                     focused: Bool = false,
                     editing: Bool = false) -> String? {
        // editing implies focused
        KeyRouting.token(keyCode: keyCode,
                         charactersIgnoringModifiers: chars,
                         modifiers: mods,
                         textFieldFocused: focused || editing,
                         textEditingActive: editing)
    }

    // MARK: - Special keys

    func testBareSpecialKeys() {
        XCTAssertEqual(tok(123), "left")
        XCTAssertEqual(tok(124), "right")
        XCTAssertEqual(tok(125), "down")
        XCTAssertEqual(tok(126), "up")
        XCTAssertEqual(tok(116), "pgup")
        XCTAssertEqual(tok(121), "pgdn")
        XCTAssertEqual(tok(115), "home")
        XCTAssertEqual(tok(119), "end")
        XCTAssertEqual(tok(114), "insert")
    }

    func testFunctionKeys() {
        XCTAssertEqual(tok(122), "F1")
        XCTAssertEqual(tok(120), "F2")
        XCTAssertEqual(tok(99),  "F3")
        XCTAssertEqual(tok(118), "F4")
        XCTAssertEqual(tok(96),  "F5")
        XCTAssertEqual(tok(97),  "F6")
        XCTAssertEqual(tok(98),  "F7")
        XCTAssertEqual(tok(100), "F8")
        XCTAssertEqual(tok(101), "F9")
        XCTAssertEqual(tok(109), "F10")
        XCTAssertEqual(tok(103), "F11")
        XCTAssertEqual(tok(111), "F12")
    }

    func testModifiedSpecialKeys() {
        XCTAssertEqual(tok(116, nil, [.shift]), "SHFT-pgup")
        XCTAssertEqual(tok(116, nil, [.control]), "CTRL-pgup")
        XCTAssertEqual(tok(116, nil, [.control, .shift]), "CTSH-pgup")
        XCTAssertEqual(tok(116, nil, [.option]), "ALT-pgup")
    }

    /// modifier_keys has no token for ALT+SHFT or CTRL+ALT, so those pass
    /// through rather than being guessed at. Option+Shift+arrow in particular is
    /// a macOS text-selection gesture and must never fire an ALT- binding.
    func testUnrepresentableModifierCombosPassThrough() {
        XCTAssertNil(tok(116, nil, [.option, .shift]))     // ALT+SHFT special
        XCTAssertNil(tok(116, nil, [.control, .option]))   // CTRL+ALT special
        XCTAssertNil(tok(123, nil, [.option, .shift]))     // Option+Shift+left
        XCTAssertNil(tok(17, "t", [.option, .shift]))      // ALT+SHFT letter
        XCTAssertNil(tok(17, "t", [.control, .option]))    // CTRL+ALT letter
    }

    // MARK: - Tier A: yield when field is focused (even if empty)

    /// ALT-<letter> must yield whenever an editable field is focused, even with
    /// an EMPTY field (textEditingActive = false). This is the Critical bug:
    /// on non-US keyboards Option is the compose modifier — ⌥L = `@` (German),
    /// ⌥5 = `[`, ⌥7 = `|` — and PyMOL's ALT-A…Z defaults map to
    /// editor.attach_amino_acid which creates objects with no pk1.
    func testAltLetterYieldsWhenFieldFocusedEvenEmpty() {
        // focused=true, editing=false (empty field — Tier A, not Tier B)
        XCTAssertNil(tok(0,  "a", [.option], focused: true))   // ALT-A
        XCTAssertNil(tok(11, "b", [.option], focused: true))   // ALT-B
        XCTAssertNil(tok(8,  "c", [.option], focused: true))   // ALT-C
        XCTAssertNil(tok(37, "l", [.option], focused: true))   // ALT-L (German @)
    }

    /// ALT-<digit> must similarly yield when focused (German `[`=⌥5, `}`=⌥9, …).
    func testAltDigitYieldsWhenFieldFocusedEvenEmpty() {
        XCTAssertNil(tok(18, "1", [.option], focused: true))   // ALT-1
        XCTAssertNil(tok(23, "5", [.option], focused: true))   // ALT-5
        XCTAssertNil(tok(25, "9", [.option], focused: true))   // ALT-9
    }

    /// CTSH-<letter> must yield when focused (even empty): ⌃⇧A/E/F/B/N/P are
    /// macOS extend-selection chords and PyMOL binds them to destructive ops
    /// (CTSH-A → redo, CTSH-N → replace N,4,3, etc.).
    func testCtrlShiftLetterYieldsWhenFieldFocusedEvenEmpty() {
        XCTAssertNil(tok(0,  "a", [.control, .shift], focused: true))   // CTSH-A
        XCTAssertNil(tok(14, "e", [.control, .shift], focused: true))   // CTSH-E
        XCTAssertNil(tok(3,  "f", [.control, .shift], focused: true))   // CTSH-F
        XCTAssertNil(tok(11, "b", [.control, .shift], focused: true))   // CTSH-B
        XCTAssertNil(tok(45, "n", [.control, .shift], focused: true))   // CTSH-N
    }

    // MARK: - Tier B: yield when actively editing (focused AND non-empty)

    /// Unmodified arrows yield while editing — they are caret movement / history.
    func testUnmodifiedArrowsYieldWhileEditing() {
        XCTAssertNil(tok(123, nil, [], editing: true))
        XCTAssertNil(tok(124, nil, [], editing: true))
        XCTAssertNil(tok(125, nil, [], editing: true))
        XCTAssertNil(tok(126, nil, [], editing: true))
    }

    /// MODIFIED arrows also yield while editing — ⌥←/⌥→ = word-movement,
    /// ⇧← = extend selection. These are text gestures, not bindings.
    func testModifiedArrowsYieldWhileEditing() {
        XCTAssertNil(tok(123, nil, [.option], editing: true))   // ⌥← word-left
        XCTAssertNil(tok(124, nil, [.option], editing: true))   // ⌥→ word-right
        XCTAssertNil(tok(123, nil, [.shift], editing: true))    // ⇧← extend sel
        XCTAssertNil(tok(126, nil, [.shift], editing: true))    // ⇧↑ extend sel
        XCTAssertNil(tok(123, nil, [.control], editing: true))  // ⌃← (line start on some layouts)
    }

    /// Unmodified Home and End yield while editing — caret-to-start / caret-to-end.
    func testUnmodifiedHomeEndYieldWhileEditing() {
        XCTAssertNil(tok(115, nil, [], editing: true))   // home
        XCTAssertNil(tok(119, nil, [], editing: true))   // end
    }

    /// MODIFIED Home/End also yield while editing — ⇧Home extends selection.
    func testModifiedHomeEndYieldsWhileEditing() {
        XCTAssertNil(tok(115, nil, [.shift], editing: true))    // ⇧Home
        XCTAssertNil(tok(119, nil, [.shift], editing: true))    // ⇧End
        XCTAssertNil(tok(115, nil, [.control], editing: true))  // ⌃Home
    }

    /// The 14 macOS emacs-style CTRL-letter text-editing chords yield while editing.
    func testTextEditingCtrlLettersYieldWhileEditing() {
        // A, E = begin/end of line; H = delete-backward; T = transpose; D = delete-fwd
        XCTAssertNil(tok(0,  "a", [.control], editing: true))   // CTRL-A
        XCTAssertNil(tok(14, "e", [.control], editing: true))   // CTRL-E
        XCTAssertNil(tok(4,  "h", [.control], editing: true))   // CTRL-H
        XCTAssertNil(tok(17, "t", [.control], editing: true))   // CTRL-T
        XCTAssertNil(tok(2,  "d", [.control], editing: true))   // CTRL-D
        XCTAssertNil(tok(11, "b", [.control], editing: true))   // CTRL-B
        XCTAssertNil(tok(3,  "f", [.control], editing: true))   // CTRL-F
        XCTAssertNil(tok(40, "k", [.control], editing: true))   // CTRL-K
        XCTAssertNil(tok(37, "l", [.control], editing: true))   // CTRL-L
        XCTAssertNil(tok(45, "n", [.control], editing: true))   // CTRL-N
        XCTAssertNil(tok(31, "o", [.control], editing: true))   // CTRL-O
        XCTAssertNil(tok(35, "p", [.control], editing: true))   // CTRL-P
        XCTAssertNil(tok(9,  "v", [.control], editing: true))   // CTRL-V
        XCTAssertNil(tok(16, "y", [.control], editing: true))   // CTRL-Y
    }

    /// CTRL-W and CTRL-G are NOT text-editing chords and still dispatch while editing.
    func testNonTextEditingCtrlLettersDispatchWhileEditing() {
        XCTAssertEqual(tok(13, "w", [.control], editing: true), "CTRL-W")
        XCTAssertEqual(tok(5,  "g", [.control], editing: true), "CTRL-G")
    }

    /// pgup, pgdn, insert, and F-keys have no text-field meaning and dispatch
    /// even when both flags are true — these are how user bindings stay reachable
    /// while the command line holds focus.
    func testPageKeysInsertAndFKeysDispatchWhenBothFlagsTrue() {
        XCTAssertEqual(tok(116, nil, [], editing: true), "pgup")
        XCTAssertEqual(tok(121, nil, [], editing: true), "pgdn")
        XCTAssertEqual(tok(114, nil, [], editing: true), "insert")
        XCTAssertEqual(tok(122, nil, [], editing: true), "F1")
        XCTAssertEqual(tok(120, nil, [], editing: true), "F2")
        XCTAssertEqual(tok(111, nil, [], editing: true), "F12")
    }

    // MARK: - Both flags false: everything dispatches as usual

    /// When neither flag is set (viewport has focus or field is empty), arrows
    /// and home/end dispatch normally — no keys are stolen.
    func testSpecialKeysDispatchWhenBothFlagsFalse() {
        XCTAssertEqual(tok(123, nil, [], focused: false), "left")
        XCTAssertEqual(tok(124, nil, [], focused: false), "right")
        XCTAssertEqual(tok(125, nil, [], focused: false), "down")
        XCTAssertEqual(tok(126, nil, [], focused: false), "up")
        XCTAssertEqual(tok(115, nil, [], focused: false), "home")
        XCTAssertEqual(tok(119, nil, [], focused: false), "end")
    }

    /// When flags are false, ALT letters and CTSH letters dispatch normally.
    func testAltAndCtshDispatchWhenBothFlagsFalse() {
        XCTAssertEqual(tok(0,  "a", [.option]),              "ALT-A")
        XCTAssertEqual(tok(18, "1", [.option]),              "ALT-1")
        XCTAssertEqual(tok(11, "b", [.control, .shift]),     "CTSH-B")
    }

    /// When the field is empty (focused=true, editing=false), Tier A still
    /// applies but Tier B does NOT — arrows and CTRL letters dispatch.
    func testArrowsAndCtrlLettersDispatchWhenFocusedButEmpty() {
        // Tier B (arrows/home/end/ctrl-letters) requires editing=true
        XCTAssertEqual(tok(123, nil, [], focused: true), "left")
        XCTAssertEqual(tok(115, nil, [], focused: true), "home")
        XCTAssertEqual(tok(0,  "a", [.control], focused: true), "CTRL-A")
        XCTAssertEqual(tok(17, "t", [.control], focused: true), "CTRL-T")
    }

    // MARK: - Letters and digits

    func testControlLetters() {
        XCTAssertEqual(tok(17, "t", [.control]), "CTRL-T")
        XCTAssertEqual(tok(2,  "d", [.control]), "CTRL-D")
        XCTAssertEqual(tok(46, "m", [.control]), "CTRL-M")
    }

    func testAltLettersAndDigits() {
        XCTAssertEqual(tok(0,  "a", [.option]), "ALT-A")
        XCTAssertEqual(tok(18, "1", [.option]), "ALT-1")
    }

    func testControlShiftLetters() {
        XCTAssertEqual(tok(11, "b", [.control, .shift]), "CTSH-B")
    }

    /// The classifier must read charactersIgnoringModifiers. If an
    /// implementation reads .characters it sees "\u{14}" for Ctrl-T and "å" for
    /// Alt-A; neither uppercases into a valid token.
    func testRejectsControlCodesAndComposedGlyphs() {
        XCTAssertNil(tok(17, "\u{14}", [.control]))
        XCTAssertNil(tok(0,  "å",      [.option]))
    }

    // MARK: - Pass-through cases

    /// ⌘ belongs to the macOS menus, and set_key has no CMD modifier.
    func testCommandAlwaysPassesThrough() {
        XCTAssertNil(tok(31, "o", [.command]))
        XCTAssertNil(tok(31, "o", [.command, .shift]))
        XCTAssertNil(tok(46, "m", [.command, .option]))
        XCTAssertNil(tok(46, "m", [.control, .command]))
        XCTAssertNil(tok(123, nil, [.command]))
    }

    /// Bare printables belong to the command line; set_key rejects them too
    /// ("Can't map regular letters"), as it does SHFT-<letter>.
    func testBarePrintablesAndShiftLettersPassThrough() {
        XCTAssertNil(tok(17, "t", []))
        XCTAssertNil(tok(17, "t", [.shift]))
        XCTAssertNil(tok(18, "1", []))
    }

    /// Esc (53) must yield no token so the separate Esc monitor still sees it.
    func testEscapeAndUnknownKeysPassThrough() {
        XCTAssertNil(tok(53))
        XCTAssertNil(tok(36))   // Return
        XCTAssertNil(tok(48))   // Tab
        XCTAssertNil(tok(51))   // Delete
    }

    // MARK: - Selection-mode cycling (Tab / Shift+Tab, #319)

    /// Tab must never yield a set_key token, whatever the modifiers or focus —
    /// otherwise the cycling monitor and the cmd.set_key monitor would both act
    /// on the same event.
    func testTabNeverYieldsAKeyToken() {
        for mods: NSEvent.ModifierFlags in [[], [.shift], [.control], [.option],
                                            [.command], [.control, .shift]] {
            XCTAssertNil(tok(48, "\t", mods))
            XCTAssertNil(tok(48, "\t", mods, focused: true))
            XCTAssertNil(tok(48, "\t", mods, editing: true))
        }
    }

    func testTabCyclesForwardAndShiftTabBack() {
        XCTAssertEqual(KeyRouting.selectionModeStep(keyCode: 48, modifiers: [],
                                                    textEditingActive: false), 1)
        XCTAssertEqual(KeyRouting.selectionModeStep(keyCode: 48, modifiers: [.shift],
                                                    textEditingActive: false), -1)
    }

    /// ⌘⇥ is the app switcher and ⌃⇥ switches tabs — only bare Tab is ours.
    func testModifiedTabPassesThrough() {
        for mods: NSEvent.ModifierFlags in [[.command], [.control], [.option],
                                            [.command, .shift], [.control, .shift],
                                            [.option, .shift]] {
            XCTAssertNil(KeyRouting.selectionModeStep(keyCode: 48, modifiers: mods,
                                                      textEditingActive: false))
        }
    }

    /// Mid-edit, Tab belongs to the field (the command line completes with it).
    /// A focused-but-empty field is NOT mid-edit and still cycles — the command
    /// line holds focus indefinitely once clicked (#73).
    func testTabPassesThroughWhileEditingOnly() {
        XCTAssertNil(KeyRouting.selectionModeStep(keyCode: 48, modifiers: [],
                                                  textEditingActive: true))
        XCTAssertNil(KeyRouting.selectionModeStep(keyCode: 48, modifiers: [.shift],
                                                  textEditingActive: true))
        XCTAssertEqual(KeyRouting.selectionModeStep(keyCode: 48, modifiers: [],
                                                    textEditingActive: false), 1)
    }

    func testNonTabKeysNeverCycle() {
        for keyCode: UInt16 in [53, 36, 51, 123, 17, 48 + 1] {
            XCTAssertNil(KeyRouting.selectionModeStep(keyCode: keyCode, modifiers: [],
                                                      textEditingActive: false))
        }
    }

    /// The mode ring wraps both ways and survives an out-of-range setting value.
    func testSelectionModeRingWraps() {
        let n = SelectionModeMenu.modes.count
        XCTAssertEqual(n, 7)
        XCTAssertEqual((0..<n).map { SelectionModeMenu.nextMode(from: $0, forward: true) },
                       [1, 2, 3, 4, 5, 6, 0])
        XCTAssertEqual((0..<n).map { SelectionModeMenu.nextMode(from: $0, forward: false) },
                       [6, 0, 1, 2, 3, 4, 5])
        XCTAssertTrue((0..<n).contains(SelectionModeMenu.nextMode(from: 42, forward: true)))
        XCTAssertTrue((0..<n).contains(SelectionModeMenu.nextMode(from: -3, forward: false)))
    }

    /// The names the inspector menu and the viewport chip (#937) show: one per
    /// mode, and an unknown setting value reads as the app default (Residues).
    func testSelectionModeNames() {
        XCTAssertEqual(SelectionModeMenu.modes.map { SelectionModeMenu.name(of: $0.0) },
                       ["Atoms", "Residues", "Chains", "Segments", "Objects", "Molecules", "C-α"])
        XCTAssertEqual(SelectionModeMenu.name(of: 42), "Residues")
        XCTAssertEqual(SelectionModeMenu.name(of: -1), "Residues")
    }
}

/// AppShortcuts (#360, #361) — the one table behind every registered shortcut
/// and every hint the user sees. In the same file as KeyRoutingTests because the
/// two contracts interlock: KeyRouting's pass-through rules are what make the
/// table's ⌘/⌃ split safe.
final class AppShortcutsTests: XCTestCase {

    /// Two commands sharing a key equivalent would fight silently; the table
    /// exists to make that impossible to miss.
    func testNoDuplicateBindings() {
        XCTAssertEqual(Set(AppShortcuts.all).count, AppShortcuts.all.count,
                       "AppShortcuts.all contains a duplicate key equivalent")
    }

    /// The symbol hints tooltips show, in macOS glyph order (⌃⌥⇧⌘).
    func testHintSymbols() {
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.moveTool), "⌃M")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.measureTool), "⌃E")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.designTool), "⌃D")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.predictTool), "⌃P")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.binderDesignTool), "⌃B")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.boxSelect), "⌃S")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.lightsTool), "⌃L")  // #873
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.consolePane), "⌘1")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.sequencePane), "⌘2")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.sidePanel), "⌘3")
        XCTAssertEqual(
            AppShortcuts.hint(KeyboardShortcut("k", modifiers: [.command, .shift, .option, .control])),
            "⌃⌥⇧⌘K")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.openFile), "⌘O")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.fetchPDB), "⇧⌘O")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.saveSession), "⌘S")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.saveSessionAs), "⇧⌘S")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.exportImage), "⇧⌘E")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.copyImage), "⌘C")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.editTimeline), "⌥⌘M")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.insertNoteViewLink), "⌥⌘L")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.toggleNotePreview), "⌥⌘P")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.increaseNoteFontSize), "⌥⌘+")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.decreaseNoteFontSize), "⌥⌘-")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.aiControl), "⌃⌘M")
        XCTAssertEqual(AppShortcuts.hint(AppShortcuts.keyboardShortcuts), "⌘/")
    }

    /// Every ⌃ shortcut without ⌘ must be mirrored in the Python launch audit
    /// (modules/pymol/raymol_keys.py APP_SHORTCUTS), which warns when a
    /// ~/.raymolrc binding shadows a menu command. Pin the set here so a new ⌃
    /// (or ⌃⇧) entry fails this test until the audit table learns it. Entries
    /// carrying ⌘ (including ⌃⌘M) need no mirror — KeyRouting passes ⌘ straight
    /// through to the menus.
    func testControlShortcutsMatchPythonAuditTable() {
        let ctrl = AppShortcuts.all.filter {
            $0.modifiers.contains(.control) && !$0.modifiers.contains(.command)
        }
        XCTAssertEqual(Set(ctrl.map { String($0.key.character) }),
                       ["m", "e", "d", "p", "b", "s", "l"])
    }

    /// The pane toggles are one plain-⌘ family (#361): immune to raymolrc
    /// shadowing, and consistent with each other as the issue asks.
    func testPaneTogglesAreCommandFamily() {
        for s in [AppShortcuts.consolePane, AppShortcuts.sequencePane, AppShortcuts.sidePanel] {
            XCTAssertEqual(s.shortcut.modifiers, .command)
        }
    }

    /// Every .swift file under swiftui/PyMOLViewer as (file name, text), with
    /// comment lines blanked (line numbers kept) so a doc comment quoting a
    /// shortcut cannot count as a registration.
    private func appSources() throws -> [(file: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()          // PyMOLViewerTests
            .deletingLastPathComponent()          // swiftui
            .appendingPathComponent("PyMOLViewer")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles])
        var out: [(file: String, text: String)] = []
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let lines = try String(contentsOf: url, encoding: .utf8)
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : $0 }
            out.append((url.lastPathComponent, lines.joined(separator: "\n")))
        }
        return out
    }

    /// The cheat sheet (#368) is only complete if no shortcut is registered
    /// around the table: every `.keyboardShortcut(` in the app takes an
    /// `AppShortcuts` case (dialog Return/Esc buttons and the rail tongue's
    /// forwarded case excepted), and nothing outside PyMOLApp.swift builds a
    /// `KeyboardShortcut` of its own. The regex runs over whole files, so a
    /// call split across lines is still checked.
    func testEveryShortcutInTheAppComesFromTheTable() throws {
        let regex = try NSRegularExpression(pattern: #"\.keyboardShortcut\(([^)]*)\)"#)
        var calls = 0
        for (file, text) in try appSources() {
            func lineOf(_ range: NSRange) -> Int {
                (text as NSString).substring(to: range.location)
                    .components(separatedBy: "\n").count
            }
            if file != "PyMOLApp.swift" {
                let ctor = (text as NSString).range(of: "KeyboardShortcut(")
                XCTAssertEqual(ctor.location, NSNotFound,
                               "\(file):\(lineOf(ctor)) constructs a KeyboardShortcut outside AppShortcuts")
            }
            let all = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: all) {
                calls += 1
                guard let r = Range(match.range(at: 1), in: text) else { continue }
                let arg = text[r].trimmingCharacters(in: .whitespacesAndNewlines)
                // The one forwarded case: railTongue's `shortcut: AppShortcuts?`.
                let forwarded = file == "ContentView.swift" && arg == "shortcut?.shortcut"
                XCTAssertTrue(arg.hasPrefix("AppShortcuts.") || forwarded
                              || [".cancelAction", ".defaultAction"].contains(arg),
                              "\(file):\(lineOf(match.range)) registers a shortcut outside AppShortcuts: \(arg)")
            }
        }
        // A wrong path would scan nothing and pass; there are 30+ calls today.
        XCTAssertGreaterThanOrEqual(calls, 20)
    }

    /// The reverse direction: a table entry no call site registers would put a
    /// dead key on the sheet.
    func testEveryTableEntryIsRegistered() throws {
        let source = try appSources().map(\.text).joined(separator: "\n")
        for c in AppShortcuts.allCases {
            let call = ".keyboardShortcut(AppShortcuts.\(c))"
            XCTAssertTrue(source.contains(call), "No call site registers \(call)")
        }
    }

    /// The sheet renders every entry exactly once, in its group, groups in
    /// `Section` order, with the viewport keys last.
    func testSheetListsEveryEntryGrouped() {
        let sections = AppShortcuts.sheetSections(includeUnavailable: true)
        XCTAssertEqual(
            sections.map(\.title),
            AppShortcuts.Section.allCases.map(\.title) + [AppShortcuts.viewportSectionTitle]
        )

        let nonViewportRows = sections.dropLast().flatMap(\.rows)
        let expectedRows = AppShortcuts.allCases.map {
            ShortcutSheetRow(keys: AppShortcuts.hint($0), title: $0.title)
        }
        XCTAssertEqual(nonViewportRows, expectedRows)

        for c in AppShortcuts.allCases {
            guard let section = sections.first(where: { $0.title == c.section.title }) else {
                XCTFail("Missing section for \(c.section.title)")
                continue
            }
            XCTAssertTrue(
                section.rows.contains(where: { $0.title == c.title }),
                "Section \(section.title) does not contain row \(c.title)"
            )
        }

        guard let lastSection = sections.last else {
            XCTFail("No sections in sheetSections")
            return
        }
        XCTAssertEqual(lastSection.rows, AppShortcuts.viewportKeys)
        let keys = Set(lastSection.rows.map(\.keys))
        XCTAssertTrue(keys.contains("Esc"))
        XCTAssertTrue(keys.contains("⇥"))
        XCTAssertTrue(keys.contains("⇧⇥"))
    }

    /// Outside tests the sheet hides what this build does not register (⌃D
    /// without RAYMOL_MPNN, ⌃B without the experimental flag, ⌃⌘M on MAS).
    func testSheetShowsOnlyAvailableEntries() {
        let defaultSections = AppShortcuts.sheetSections()
        let nonViewportRows = defaultSections.dropLast().flatMap(\.rows)
        let expectedRows = AppShortcuts.allCases.filter(\.isAvailable).map {
            ShortcutSheetRow(keys: AppShortcuts.hint($0), title: $0.title)
        }
        XCTAssertEqual(nonViewportRows, expectedRows)
        XCTAssertEqual(KeyboardShortcutsView().sections, AppShortcuts.sheetSections())
    }

    /// ⌘/ is unused elsewhere in the table, is not the system Help-search key
    /// (⇧⌘/ i.e. ⌘?), and as a ⌘ chord is never routed to a set_key binding.
    func testCheatSheetShortcutIsFree() {
        XCTAssertEqual(AppShortcuts.keyboardShortcuts.shortcut, KeyboardShortcut("/", modifiers: .command))
        for c in AppShortcuts.allCases where c != .keyboardShortcuts {
            XCTAssertNotEqual(c.shortcut.key.character, "/", "Case \(c) also uses key /")
        }
        XCTAssertNotEqual(AppShortcuts.keyboardShortcuts.shortcut, KeyboardShortcut("?", modifiers: .command))
        XCTAssertNotEqual(AppShortcuts.keyboardShortcuts.shortcut, KeyboardShortcut("/", modifiers: [.command, .shift]))
        XCTAssertNil(KeyRouting.token(keyCode: 44, charactersIgnoringModifiers: "/", modifiers: .command, textFieldFocused: false, textEditingActive: false))
    }

    /// Help ▸ Keyboard Shortcuts opens one reusable NSPanel hosting the sheet
    /// view (an NSPanel is what ContentView's key monitors yield Esc to), and
    /// Esc closes it. Not a visual check: it only proves the window plumbing.
    @MainActor
    func testPanelShowsReusesAndClosesOnEsc() throws {
        KeyboardShortcutsPanel.show()
        let panel = try XCTUnwrap(KeyboardShortcutsPanel.panel)
        defer { panel.close() }
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.title, "Keyboard Shortcuts")
        XCTAssertTrue(panel.contentViewController is NSHostingController<KeyboardShortcutsView>)

        // A real Esc key-down through the panel's event path, not a direct
        // cancelOperation call: the hosted SwiftUI view is first responder.
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        panel.sendEvent(esc)
        XCTAssertFalse(panel.isVisible, "Esc should close the panel")

        KeyboardShortcutsPanel.show()
        XCTAssertTrue(KeyboardShortcutsPanel.panel === panel, "the panel is reused, not rebuilt")
        XCTAssertTrue(panel.isVisible)
    }
}

/// KeyRouting.lightNudge: the arrows that nudge the selected light (#700).
final class LightNudgeRoutingTests: XCTestCase {
    private func nudge(_ key: UInt16, _ mods: NSEvent.ModifierFlags = [],
                       lights: Bool = true, selected: Bool = true,
                       text: Bool = false) -> LightNudge? {
        KeyRouting.lightNudge(keyCode: key, modifiers: mods, lightsMode: lights,
                              lightSelected: selected, textFieldFocused: text)
    }

    func testArrowsMapToOrbitAndPitch() {
        let table: [(UInt16, LightParameter, Double)] = [
            (123, .orbit, -1), (124, .orbit, 1), (125, .pitch, -1), (126, .pitch, 1),
        ]
        for (key, parameter, sign) in table {
            XCTAssertEqual(nudge(key), LightNudge(parameter: parameter, delta: sign * 1))
            XCTAssertEqual(nudge(key, .shift), LightNudge(parameter: parameter, delta: sign * 10))
        }
    }

    func testArrowFunctionAndNumericPadFlagsStillNudge() {
        let arrow: NSEvent.ModifierFlags = [.function, .numericPad]
        XCTAssertEqual(nudge(124, arrow), LightNudge(parameter: .orbit, delta: 1))
        XCTAssertEqual(nudge(126, arrow.union(.shift)), LightNudge(parameter: .pitch, delta: 10))
    }

    func testNotLightsModeNoSelectionOrTextFieldIsNil() {
        XCTAssertNil(nudge(124, lights: false))
        XCTAssertNil(nudge(124, selected: false))
        XCTAssertNil(nudge(124, text: true))
    }

    func testCommandControlOptionAreNotNudges() {
        XCTAssertNil(nudge(124, .command))
        XCTAssertNil(nudge(124, .control))
        XCTAssertNil(nudge(124, .option))
        XCTAssertNil(nudge(124, [.option, .shift]))
    }

    func testNonArrowKeysAreNil() {
        for key: UInt16 in [116, 0, 53, 48] { XCTAssertNil(nudge(key)) }
    }
}

/// "Send Key Bindings to Viewport While Typing" (#261): the toggle × focus ×
/// user-bound matrix for the ALT-/CTSH- combos that Tier A otherwise yields to
/// the focused command line. Pure routing only: no real key was pressed and no
/// engine was consulted (the isUserBound answer is injected).
final class KeyRoutingViewportKeysWhileTypingTests: XCTestCase {

    private enum Combo: CaseIterable {
        case altLetter, altDigit, ctshLetter

        var keyCode: UInt16 { switch self { case .altLetter: return 0   // A
                                            case .altDigit: return 18   // 1
                                            case .ctshLetter: return 0 } }
        var chars: String { switch self { case .altLetter: return "a"
                                          case .altDigit: return "1"
                                          case .ctshLetter: return "a" } }
        var mods: NSEvent.ModifierFlags { switch self { case .altLetter, .altDigit: return [.option]
                                                        case .ctshLetter: return [.control, .shift] } }
        var token: String { switch self { case .altLetter: return "ALT-A"
                                          case .altDigit: return "ALT-1"
                                          case .ctshLetter: return "CTSH-A" } }
    }

    /// Routes `combo`; `userBound` stands in for the engine's answer and every
    /// token the router asks about is recorded in `asked`.
    private func route(_ combo: Combo, toggle: Bool, focused: Bool, userBound: Bool,
                       editing: Bool = false, asked: UnsafeMutablePointer<[String]>? = nil) -> String? {
        var seen: [String] = []
        let result = KeyRouting.token(
            keyCode: combo.keyCode, charactersIgnoringModifiers: combo.chars,
            modifiers: combo.mods, textFieldFocused: focused || editing,
            textEditingActive: editing, viewportKeysWhileTyping: toggle,
            isUserBound: { seen.append($0); return userBound })
        asked?.pointee = seen
        return result
    }

    /// Every cell of toggle × focused × user-bound × modifier class.
    func testFullMatrix() {
        for combo in Combo.allCases {
            for toggle in [false, true] {
                for focused in [false, true] {
                    for bound in [false, true] {
                        // Only one cell is stolen from the text field: toggle on,
                        // field focused, and a user-defined binding. Everywhere else
                        // the old rule stands: an unfocused field always routes,
                        // a focused one always yields.
                        let expected: String? = (!focused || (toggle && bound)) ? combo.token : nil
                        XCTAssertEqual(
                            route(combo, toggle: toggle, focused: focused, userBound: bound),
                            expected,
                            "\(combo) toggle=\(toggle) focused=\(focused) userBound=\(bound)")
                    }
                }
            }
        }
    }

    /// An empty focused field and a field mid-edit behave the same for Tier A.
    func testEditingFieldBehavesLikeFocusedField() {
        for combo in Combo.allCases {
            XCTAssertEqual(route(combo, toggle: true, focused: true, userBound: true, editing: true),
                           combo.token)
            XCTAssertNil(route(combo, toggle: true, focused: true, userBound: false, editing: true))
            XCTAssertNil(route(combo, toggle: false, focused: true, userBound: true, editing: true))
        }
    }

    /// The default (no toggle argument) is the pre-#261 behaviour.
    func testDefaultsKeepTheOldYield() {
        for combo in Combo.allCases {
            XCTAssertNil(KeyRouting.token(
                keyCode: combo.keyCode, charactersIgnoringModifiers: combo.chars,
                modifiers: combo.mods, textFieldFocused: true, textEditingActive: false))
        }
    }

    /// The router asks about the exact canonical token, and only when it matters:
    /// toggle on, field focused. Ordinary typing never reaches the engine.
    func testBindingTableIsAskedLazilyAboutTheCanonicalToken() {
        for combo in Combo.allCases {
            var asked: [String] = []
            _ = route(combo, toggle: true, focused: true, userBound: false, asked: &asked)
            XCTAssertEqual(asked, [combo.token])
            _ = route(combo, toggle: false, focused: true, userBound: true, asked: &asked)
            XCTAssertEqual(asked, [], "toggle off must not consult the binding table")
            _ = route(combo, toggle: true, focused: false, userBound: true, asked: &asked)
            XCTAssertEqual(asked, [], "an unfocused field needs no table lookup")
        }
        // Plain typing (no modifiers) never asks either.
        var asked: [String] = []
        _ = KeyRouting.token(keyCode: 0, charactersIgnoringModifiers: "a", modifiers: [],
                             textFieldFocused: true, textEditingActive: true,
                             viewportKeysWhileTyping: true,
                             isUserBound: { asked.append($0); return true })
        XCTAssertEqual(asked, [])
    }

    /// Text-editing shortcuts keep working with the toggle on, even when the
    /// user has bound the same token: Tier B is unaffected.
    func testTextEditingChordsStillYieldWithToggleOn() {
        func tok(_ keyCode: UInt16, _ chars: String?, _ mods: NSEvent.ModifierFlags) -> String? {
            KeyRouting.token(keyCode: keyCode, charactersIgnoringModifiers: chars,
                             modifiers: mods, textFieldFocused: true, textEditingActive: true,
                             viewportKeysWhileTyping: true, isUserBound: { _ in true })
        }
        XCTAssertNil(tok(123, nil, [.option]))            // ⌥← word-left
        XCTAssertNil(tok(124, nil, [.option]))            // ⌥→ word-right
        XCTAssertNil(tok(123, nil, [.shift]))             // ⇧← extend selection
        XCTAssertNil(tok(115, nil, [.shift]))             // ⇧Home
        XCTAssertNil(tok(0, "a", [.control]))             // ⌃A begin of line
        XCTAssertNil(tok(14, "e", [.control]))            // ⌃E end of line
        XCTAssertNil(tok(40, "k", [.control]))            // ⌃K kill line
    }

    /// Option+Shift and Control+Option letters have no token at all, so the
    /// toggle never makes them fire, bound or not.
    func testUnrepresentableCombosStayNilWithToggleOn() {
        for mods: NSEvent.ModifierFlags in [[.option, .shift], [.control, .option]] {
            XCTAssertNil(KeyRouting.token(
                keyCode: 0, charactersIgnoringModifiers: "a", modifiers: mods,
                textFieldFocused: true, textEditingActive: false,
                viewportKeysWhileTyping: true, isUserBound: { _ in true }))
        }
    }

    /// ⌘ still belongs to the menus.
    func testCommandStillPassesThroughWithToggleOn() {
        XCTAssertNil(KeyRouting.token(
            keyCode: 0, charactersIgnoringModifiers: "a", modifiers: [.option, .command],
            textFieldFocused: true, textEditingActive: false,
            viewportKeysWhileTyping: true, isUserBound: { _ in true }))
    }

    /// The persisted key the menu Toggle, the monitor and the audit share, and
    /// that an absent key reads as off.
    func testPreferenceKeyDefaultsToOff() {
        XCTAssertEqual(KeyRouting.viewportKeysWhileTypingKey, "raymol.keys.viewportWhileTyping")
        let suite = UserDefaults(suiteName: "KeyRoutingViewportKeysTests")!
        suite.removePersistentDomain(forName: "KeyRoutingViewportKeysTests")
        XCTAssertFalse(suite.bool(forKey: KeyRouting.viewportKeysWhileTypingKey))
    }
}
