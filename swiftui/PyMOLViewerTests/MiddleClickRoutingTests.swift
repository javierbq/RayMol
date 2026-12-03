#if os(macOS)
import XCTest
import AppKit
@testable import RayMol

// Middle-button routing (#936) through the REAL viewport handlers: a
// PyMOLMTKView in an offscreen window (never ordered in) with a
// MetalViewport.Coordinator, fed synthesized otherMouse NSEvents. The
// engine's viewportInputTap records what reaches the core instead of
// handing it over, so the shared camera never moves.
//
// - a bare middle click centres (PyMOL's single_middle
//   'cent') and sends no PyMOL button;
// - a middle drag still translates: button down at the press point, drags,
//   button up — and no centre;
// - a click that wobbles less than the slop is still a click;
// - the bare click centres in Trackpad mode too (the macOS default; gating
//   on it made the click a no-op on real installs);
// - modified clicks keep the old button down/up;
// - a diverted middle button (Logi Options+), whose motion arrives as plain
//   mouseMoved, still translates; a release past the slop never centres;
//   a lost up is finished by the next press;
// - a latched press the window server does not hold (the diverted case) ends
//   when the pointer leaves the view, the window resigns key or the app
//   deactivates, so a lost up never turns later hover into a translate; a
//   really held button keeps its latch through all three.

@MainActor
final class MiddleClickRoutingTests: XCTestCase {
    private var engine: PyMOLEngine { PyMOLEngine.shared }
    private final class Events { var list: [PyMOLEngine.ViewportInputEvent] = [] }

    private static let middle: Int32 = 1
    private static let down: Int32 = 0, up: Int32 = 1

    private let viewSize = CGSize(width: 800, height: 600)
    private var window: NSWindow?
    private var view: PyMOLMTKView!
    private var coordinator: MetalViewport.Coordinator!
    private var savedTrackpad = false
    private var events = Events()

    override func setUp() {
        super.setUp()
        savedTrackpad = engine.trackpadMode
        engine.setDesignMode(false)
        engine.setMeasureMode(nil)
        engine.setInteractionMode(.viewing)
        let frame = NSRect(origin: .zero, size: viewSize)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = PyMOLMTKView(frame: frame)
        window.contentView = view
        let coordinator = MetalViewport.Coordinator()
        coordinator.engine = engine
        coordinator.mtkView = view
        view.coordinator = coordinator
        // Deterministic: the test host's real button state and activation
        // changes must not end a latched press. Tests of that path set false.
        coordinator.middleButtonHeld = { true }
        self.window = window
        self.view = view
        self.coordinator = coordinator
        let events = Events()
        self.events = events
        engine.viewportInputTap = { events.list.append($0) }
    }

    override func tearDown() {
        engine.viewportInputTap = nil
        engine.trackpadMode = savedTrackpad
        window?.contentView = nil
        window?.close()
        window = nil
        view = nil
        coordinator = nil
        super.tearDown()
    }

    private func other(_ type: NSEvent.EventType, at p: CGPoint,
                       flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let window = try XCTUnwrap(window)
        // NSEvent.mouseEvent leaves buttonNumber 0 on other-mouse events; set
        // the physical middle button (2) through the event's CGEvent.
        let made = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: p, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let mcg = try XCTUnwrap(made.cgEvent)
        mcg.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        let e = try XCTUnwrap(NSEvent(cgEvent: mcg))
        XCTAssertEqual(e.buttonNumber, 2)
        XCTAssertEqual(e.locationInWindow, p, "location did not survive the CGEvent round trip")
        return e
    }

    // A plain pointer move with no button bit: what AppKit delivers between a
    // diverted middle button's re-posted down and up (Logi Options+).
    private func plain(_ type: NSEvent.EventType, at p: CGPoint) throws -> NSEvent {
        let window = try XCTUnwrap(window)
        let e = try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: p, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
            pressure: type == .mouseMoved ? 0 : 1))
        XCTAssertEqual(e.locationInWindow, p)
        return e
    }

    private var drags: [PyMOLEngine.ViewportInputEvent] {
        events.list.filter { if case .drag = $0 { return true } else { return false } }
    }

    private var hoverAreaIsActiveAlways: Bool {
        view.trackingAreas.contains { $0.options.contains(.mouseMoved) && $0.options.contains(.activeAlways) }
    }

    private var centres: [PyMOLEngine.ViewportInputEvent] {
        events.list.filter { if case .center = $0 { return true } else { return false } }
    }

    private var buttons: [(Int32, Int32)] {
        events.list.compactMap {
            if case let .button(b, s, _, _, _) = $0 { return (b, s) } else { return nil }
        }
    }

    func testBareMiddleClickCentresInThreeButtonViewing() throws {
        engine.trackpadMode = false
        let p = CGPoint(x: 600, y: 450)   // window coords, bottom-left
        view.otherMouseDown(with: try other(.otherMouseDown, at: p))
        view.otherMouseUp(with: try other(.otherMouseUp, at: p))
        XCTAssertEqual(centres.count, 1, "\(events.list)")
        XCTAssertTrue(buttons.isEmpty, "a centring click must not reach PyMOL's button path")
        if case let .center(x, y) = centres.first {
            XCTAssertEqual(x, 0.5, accuracy: 1e-4)
            XCTAssertEqual(y, 0.5, accuracy: 1e-4)
        }
    }

    func testSmallWobbleIsStillAClick() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.otherMouseDragged(with: try other(.otherMouseDragged, at: CGPoint(x: 402, y: 301)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 402, y: 301)))
        XCTAssertEqual(centres.count, 1, "\(events.list)")
        XCTAssertTrue(buttons.isEmpty)
    }

    func testMiddleDragStillTranslates() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        for k in 1...5 {
            view.otherMouseDragged(with: try other(.otherMouseDragged,
                                                   at: CGPoint(x: 400 + 10 * k, y: 300)))
        }
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 450, y: 300)))
        XCTAssertTrue(centres.isEmpty)
        XCTAssertEqual(buttons.first?.0, Self.middle)
        XCTAssertEqual(buttons.first?.1, Self.down)
        XCTAssertEqual(buttons.last?.1, Self.up)
        XCTAssertEqual(buttons.count, 2)
        let drags = events.list.filter { if case .drag = $0 { return true } else { return false } }
        XCTAssertEqual(drags.count, 5)
        // The button-down lands at the press point, before the first drag tick.
        guard case let .button(_, _, downX, _, _) = events.list.first,
              case let .drag(firstDragX, _, _) = events.list[1] else {
            return XCTFail("expected button-down then drag: \(events.list)")
        }
        XCTAssertLessThan(downX, firstDragX)
    }

    // The 1.14.2 RC regression: the centre was gated on engine.trackpadMode.
    // Trackpad is the macOS default mode (and the flag is only synced while
    // the mouse legend is on screen, and never by a typed `mouse` command), so
    // on a real install a middle click usually did nothing at all. A bare
    // middle click must centre whatever the flag says.
    func testTrackpadModeAlsoCentres() throws {
        engine.trackpadMode = true
        let p = CGPoint(x: 400, y: 300)
        view.otherMouseDown(with: try other(.otherMouseDown, at: p))
        view.otherMouseUp(with: try other(.otherMouseUp, at: p))
        XCTAssertEqual(centres.count, 1, "\(events.list)")
        XCTAssertTrue(buttons.isEmpty, "a centring click must not reach PyMOL's button path")
    }

    func testTrackpadModeMiddleDragStillTranslates() throws {
        engine.trackpadMode = true
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.otherMouseDragged(with: try other(.otherMouseDragged, at: CGPoint(x: 440, y: 300)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 440, y: 300)))
        XCTAssertTrue(centres.isEmpty)
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up])
    }

    func testModifiedClickReachesPyMOL() throws {
        engine.trackpadMode = false
        let p = CGPoint(x: 400, y: 300)
        view.otherMouseDown(with: try other(.otherMouseDown, at: p, flags: [.control]))
        view.otherMouseUp(with: try other(.otherMouseUp, at: p, flags: [.control]))
        XCTAssertTrue(centres.isEmpty)
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up])
    }

    func testModifiedClickReachesPyMOLInTrackpadMode() throws {
        engine.trackpadMode = true
        let p = CGPoint(x: 400, y: 300)
        view.otherMouseDown(with: try other(.otherMouseDown, at: p, flags: [.shift]))
        view.otherMouseUp(with: try other(.otherMouseUp, at: p, flags: [.shift]))
        XCTAssertTrue(centres.isEmpty)
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up])
    }

    // MARK: Diverted middle button (Logi Options+): motion as .mouseMoved

    // Logi Options+ re-posts the MX Master middle button as a synthetic
    // otherMouseDown/Up, and the motion in between arrives as plain mouseMoved
    // (no middle bit). That must still translate, not centre on release.
    func testMouseMovedDuringMiddlePressTranslates() throws {
        engine.trackpadMode = false
        view.updateTrackingAreas()
        XCTAssertFalse(hoverAreaIsActiveAlways)
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        XCTAssertTrue(hoverAreaIsActiveAlways, "moves must arrive while held, key window or not")
        for k in 1...5 {
            view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 400 + 10 * k, y: 300)))
        }
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 450, y: 300)))
        XCTAssertFalse(hoverAreaIsActiveAlways, "the release restores the key-window hover area")
        XCTAssertTrue(centres.isEmpty, "\(events.list)")
        XCTAssertEqual(buttons.map { $0.0 }, [Self.middle, Self.middle])
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up])
        XCTAssertEqual(drags.count, 5)
        guard case let .button(_, _, downX, _, _) = events.list.first,
              case let .drag(firstDragX, _, _) = events.list[1],
              case .button(_, Self.up, _, _, _) = events.list.last else {
            return XCTFail("expected down, drags, up: \(events.list)")
        }
        XCTAssertLessThan(downX, firstDragX, "the button-down lands at the press point")
    }

    func testMouseMovedUnderSlopStillCentres() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 402, y: 301)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 402, y: 301)))
        XCTAssertEqual(centres.count, 1, "\(events.list)")
        XCTAssertTrue(buttons.isEmpty)
        XCTAssertTrue(drags.isEmpty)
    }

    // No motion events at all (they went elsewhere), but the release is past
    // the slop from the press: a drag, not a click. Never centre there.
    func testReleaseFarFromPressWithoutMovesDoesNotCentre() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 404, y: 300)))
        XCTAssertTrue(centres.isEmpty, "\(events.list)")
        XCTAssertTrue(buttons.isEmpty)
        XCTAssertTrue(drags.isEmpty)
    }

    // The up of a dragging middle press is lost: the next press finishes that
    // drag (PyMOL button-up) and starts clean, so its own click still centres.
    func testLostUpAfterDragIsRecoveredByNextMiddlePress() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 420, y: 300)))
        view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 440, y: 300)))
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down])
        // No otherMouseUp. A new press:
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 600, y: 450)))
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up], "\(events.list)")
        if case let .button(_, _, upX, _, _) = events.list.last,
           case let .drag(lastDragX, _, _) = events.list[events.list.count - 2] {
            XCTAssertEqual(upX, lastDragX, "the recovered up lands where the drag last was")
        } else {
            XCTFail("expected drag then up: \(events.list)")
        }
        XCTAssertTrue(hoverAreaIsActiveAlways, "the new press is latched")
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 600, y: 450)))
        XCTAssertEqual(centres.count, 1, "\(events.list)")
        XCTAssertEqual(buttons.count, 2)
        XCTAssertFalse(hoverAreaIsActiveAlways)
    }

    // A lost up of a press that never moved: another button's press drops the
    // latch without sending anything, and later moves are hover again, not drags.
    func testLostUpWithoutDragIsDroppedByOtherButton() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.rightMouseDown(with: try plain(.rightMouseDown, at: CGPoint(x: 500, y: 300)))
        XCTAssertFalse(hoverAreaIsActiveAlways)
        XCTAssertTrue(events.list.isEmpty, "\(events.list)")
        // The real middle up after the reset is swallowed: no centre, and no
        // unmatched PyMOL MIDDLE UP that would end the right/left gesture.
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 400, y: 300)))
        XCTAssertTrue(centres.isEmpty)
        XCTAssertTrue(events.list.isEmpty, "\(events.list)")
    }

    // A left press while a middle drag is latched also ends it with a PyMOL up.
    func testLostUpAfterDragIsRecoveredByLeftPress() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 430, y: 300)))
        view.mouseDown(with: try plain(.leftMouseDown, at: CGPoint(x: 430, y: 300)))
        XCTAssertEqual(buttons.map { $0.0 }, [Self.middle, Self.middle])
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up], "\(events.list)")
        XCTAssertFalse(hoverAreaIsActiveAlways)
        XCTAssertTrue(centres.isEmpty)
    }

    // A real middle drag stream and stray mouseMoved interleaved behave as one
    // drag: one down, one up.
    func testMixedOtherDraggedAndMouseMovedIsOneDrag() throws {
        engine.trackpadMode = false
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.otherMouseDragged(with: try other(.otherMouseDragged, at: CGPoint(x: 420, y: 300)))
        view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 440, y: 300)))
        view.otherMouseDragged(with: try other(.otherMouseDragged, at: CGPoint(x: 460, y: 300)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 460, y: 300)))
        XCTAssertTrue(centres.isEmpty)
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up])
        XCTAssertEqual(drags.count, 3)
    }

    // MARK: Stale latch: the diverted button's up never comes back

    private func latchDivertedDrag() throws {
        coordinator.middleButtonHeld = { false }   // a diverted, re-posted press
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 420, y: 300)))
        view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 440, y: 300)))
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down])
        XCTAssertTrue(hoverAreaIsActiveAlways)
    }

    // The gesture ended with one PyMOL up where the drag last was, the
    // key-window hover area is back, and later moves are hover, not drags.
    private func assertEndedAndHoverIsHover(line: UInt = #line) throws {
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up], "\(events.list)", line: line)
        if case let .button(_, _, upX, _, _) = events.list.last,
           case let .drag(lastDragX, _, _) = events.list[events.list.count - 2] {
            XCTAssertEqual(upX, lastDragX, "the up lands where the drag last was", line: line)
        } else {
            XCTFail("expected drag then up: \(events.list)", line: line)
        }
        XCTAssertFalse(hoverAreaIsActiveAlways, line: line)
        let before = events.list.count
        for k in 1...4 {
            view.mouseMoved(with: try plain(.mouseMoved, at: CGPoint(x: 200 + 20 * k, y: 200)))
        }
        XCTAssertEqual(events.list.count, before,
                       "hover after the gesture must not drag: \(events.list)", line: line)
        XCTAssertTrue(centres.isEmpty, line: line)
    }

    // The reviewed scenario: drag out of the view and release over another
    // window, whose re-posted up never reaches RayMol. Leaving the view ends it.
    func testUnheldPressEndsWhenPointerLeavesView() throws {
        engine.trackpadMode = false
        try latchDivertedDrag()
        view.mouseExited(with: try plain(.mouseMoved, at: CGPoint(x: 900, y: 300)))
        try assertEndedAndHoverIsHover()
    }

    // If that up does arrive after all (released back over the view), it is
    // swallowed: no second PyMOL up, no centre. The next click is normal.
    func testUpAfterAbandonIsSwallowed() throws {
        engine.trackpadMode = false
        try latchDivertedDrag()
        view.mouseExited(with: try plain(.mouseMoved, at: CGPoint(x: 900, y: 300)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 440, y: 300)))
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up], "\(events.list)")
        XCTAssertTrue(centres.isEmpty)
        let p = CGPoint(x: 600, y: 450)
        view.otherMouseDown(with: try other(.otherMouseDown, at: p))
        view.otherMouseUp(with: try other(.otherMouseUp, at: p))
        XCTAssertEqual(centres.count, 1, "\(events.list)")
        XCTAssertEqual(buttons.count, 2)
    }

    func testUnheldPressEndsWhenWindowResignsKey() throws {
        engine.trackpadMode = false
        try latchDivertedDrag()
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try assertEndedAndHoverIsHover()
    }

    func testUnheldPressEndsWhenAppDeactivates() throws {
        engine.trackpadMode = false
        try latchDivertedDrag()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        try assertEndedAndHoverIsHover()
    }

    // Another window resigning key is not ours: the latch stays.
    func testOtherWindowResigningKeyKeepsLatch() throws {
        engine.trackpadMode = false
        try latchDivertedDrag()
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                             styleMask: [.borderless], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: other)
        other.close()
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down])
        XCTAssertTrue(hoverAreaIsActiveAlways)
    }

    // A button the window server really holds keeps its latch when the pointer
    // leaves: AppKit routes its drags and its up back to this view.
    func testHeldPressSurvivesExitAndFinishesOnUp() throws {
        engine.trackpadMode = false
        coordinator.middleButtonHeld = { true }
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.otherMouseDragged(with: try other(.otherMouseDragged, at: CGPoint(x: 430, y: 300)))
        view.mouseExited(with: try plain(.mouseMoved, at: CGPoint(x: 900, y: 300)))
        view.otherMouseDragged(with: try other(.otherMouseDragged, at: CGPoint(x: 900, y: 300)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 900, y: 300)))
        XCTAssertEqual(buttons.map { $0.1 }, [Self.down, Self.up], "\(events.list)")
        XCTAssertEqual(drags.count, 2)
        XCTAssertTrue(centres.isEmpty)
        XCTAssertFalse(hoverAreaIsActiveAlways)
    }

    // An unheld press that never moved past the slop is dropped on exit,
    // with no centre and no PyMOL button, and its late up is swallowed.
    func testUnheldClickDroppedOnExitSendsNothing() throws {
        engine.trackpadMode = false
        coordinator.middleButtonHeld = { false }
        view.otherMouseDown(with: try other(.otherMouseDown, at: CGPoint(x: 400, y: 300)))
        view.mouseExited(with: try plain(.mouseMoved, at: CGPoint(x: 402, y: 300)))
        view.otherMouseUp(with: try other(.otherMouseUp, at: CGPoint(x: 400, y: 300)))
        XCTAssertTrue(events.list.isEmpty, "\(events.list)")
        XCTAssertFalse(hoverAreaIsActiveAlways)
    }
}
#endif
