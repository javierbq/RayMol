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
// - modified clicks keep the old button down/up.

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
}
#endif
