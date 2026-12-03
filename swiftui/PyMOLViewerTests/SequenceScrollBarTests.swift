import XCTest
import SwiftUI
@testable import RayMol

/// The sequence viewer's horizontal scrollbar: where the selection marks go
/// on the track, and the thumb <-> scroll-offset maths.
final class SequenceScrollBarTests: XCTestCase {

    private typealias M = SequenceScrollMath

    private func res(_ obj: String, _ chain: String, _ resi: Int,
                     cell: Int = 0) -> SequenceResidue {
        SequenceResidue(id: "\(obj)/\(chain)/\(resi)/\(cell)", objectName: obj,
                        chain: chain, oneLetter: "A", resi: "\(resi)",
                        resn: "ALA", color: .white)
    }

    private func row(_ obj: String, _ chain: String, _ range: ClosedRange<Int>) -> [SequenceResidue] {
        range.map { res(obj, chain, $0) }
    }

    private func metrics(document: CGFloat, visible: CGFloat, offset: CGFloat = 0,
                         contentMinX: CGFloat = 0) -> M.Metrics {
        M.Metrics(documentWidth: document, visibleWidth: visible,
                  offset: offset, contentMinX: contentMinX)
    }

    // MARK: Selection runs

    func testNoSelectionGivesNoRuns() {
        XCTAssertEqual(M.selectedRuns(in: row("m", "A", 1...50), selected: []), [])
    }

    func testAdjacentSelectedColumnsFormOneRun() {
        let sel: Set<String> = ["m/A/3", "m/A/4", "m/A/5", "m/A/9", "m/A/20"]
        XCTAssertEqual(M.selectedRuns(in: row("m", "A", 1...20), selected: sel),
                       [2..<5, 8..<9, 19..<20])
    }

    func testRunReachingTheLastColumnIsClosed() {
        XCTAssertEqual(M.selectedRuns(in: row("m", "A", 1...4),
                                      selected: ["m/A/1", "m/A/2", "m/A/3", "m/A/4"]),
                       [0..<4])
    }

    /// The same residue number in another object or chain is a different key.
    func testRunsAreScopedToObjectAndChain() {
        let sel: Set<String> = ["a/A/2", "b/B/3"]
        XCTAssertEqual(M.selectedRuns(in: row("a", "A", 1...4), selected: sel), [1..<2])
        XCTAssertEqual(M.selectedRuns(in: row("b", "B", 1...4), selected: sel), [2..<3])
        XCTAssertEqual(M.selectedRuns(in: row("b", "A", 1...4), selected: sel), [])
    }

    /// Chain-break, chain-label and gap cells take a column but are never
    /// selected: column indices keep counting them, and they end a run.
    func testPlaceholderCellsKeepTheirColumnAndSplitRuns() {
        var cells: [SequenceResidue] = []
        cells.append(SequenceResidue(id: "m/chid/0", objectName: "m", chain: "A",
                                     oneLetter: "", resi: "", resn: "", color: .gray,
                                     isChainLabel: true, chainLabel: "A"))
        cells += row("m", "A", 1...2)                                   // cols 1,2
        cells.append(SequenceResidue(id: "m/brk/2", objectName: "m", chain: "",
                                     oneLetter: "", resi: "", resn: "", color: .gray,
                                     isBreak: true))                    // col 3
        cells.append(SequenceResidue(id: "m/chid/2", objectName: "m", chain: "B",
                                     oneLetter: "", resi: "", resn: "", color: .gray,
                                     isChainLabel: true, chainLabel: "B")) // col 4
        cells += row("m", "B", 1...2)                                   // cols 5,6
        cells.append(SequenceResidue(id: "m/gap/9", objectName: "m", chain: "",
                                     oneLetter: "-", resi: "", resn: "-", color: .gray,
                                     isGap: true))                      // col 7
        let sel: Set<String> = ["m/A/1", "m/A/2", "m/B/1", "m/B/2", "m//"]
        XCTAssertEqual(M.selectedRuns(in: cells, selected: sel), [1..<3, 5..<7])
    }

    /// A ligand spreads over several cells sharing one key: all of them mark.
    func testHetGroupCellsMarkTogether() {
        let cells = row("m", "A", 1...2)
            + (0..<3).map { res("m", "A", 301, cell: $0) }
        XCTAssertEqual(M.selectedRuns(in: cells, selected: ["m/A/301"]), [2..<5])
    }

    // MARK: Marks

    func testMarkSitsAtTheRunsShareOfTheDocument() {
        // 1000pt document on a 500pt track: scale 0.5. Columns start at 100pt.
        let rects = M.markRects(rows: [[10..<30]], columnOrigin: 100, cellWidth: 10,
                                documentWidth: 1000,
                                trackSize: CGSize(width: 500, height: 10),
                                verticalInset: 1)
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].minX, 100, accuracy: 1e-9)   // (100 + 10*10) * 0.5
        XCTAssertEqual(rects[0].maxX, 200, accuracy: 1e-9)   // (100 + 30*10) * 0.5
        XCTAssertEqual(rects[0].minY, 1, accuracy: 1e-9)
        XCTAssertEqual(rects[0].height, 8, accuracy: 1e-9)
    }

    /// One residue among thousands is far thinner than a point on the track;
    /// it must still be visible, centred on its true position.
    func testTinyMarkIsWidenedToTheMinimumAroundItsCentre() {
        let rects = M.markRects(rows: [[2500..<2501]], columnOrigin: 0, cellWidth: 10,
                                documentWidth: 50_000,
                                trackSize: CGSize(width: 500, height: 10), minWidth: 2)
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].width, 2, accuracy: 1e-9)
        XCTAssertEqual(rects[0].midX, 250.05, accuracy: 1e-9)
    }

    func testWidenedMarksStayOnTheTrack() {
        let size = CGSize(width: 500, height: 10)
        let rects = M.markRects(rows: [[0..<1, 4999..<5000]], columnOrigin: 0,
                                cellWidth: 10, documentWidth: 50_000,
                                trackSize: size, minWidth: 2)
        XCTAssertEqual(rects.count, 2)
        XCTAssertGreaterThanOrEqual(rects[0].minX, 0)
        XCTAssertLessThanOrEqual(rects[1].maxX, size.width + 1e-9)
        XCTAssertEqual(rects[1].width, 2, accuracy: 1e-9)
    }

    /// Each object row owns a band of the track, top row first (PyMOL).
    func testRowsGetTheirOwnBands() {
        let rects = M.markRects(rows: [[0..<10], [], [0..<10]], columnOrigin: 0,
                                cellWidth: 10, documentWidth: 1000,
                                trackSize: CGSize(width: 500, height: 11),
                                verticalInset: 1)
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(rects[0].minY, 1, accuracy: 1e-9)
        XCTAssertEqual(rects[0].height, 3, accuracy: 1e-9)
        XCTAssertEqual(rects[1].minY, 7, accuracy: 1e-9)      // third band of three
        XCTAssertEqual(rects[1].maxY, 10, accuracy: 1e-9)
    }

    /// Alternate residues selected across a long chain would be thousands of
    /// rectangles; touching marks merge, so the count stays small.
    func testTouchingMarksMergeSoTheCountStaysBounded() {
        let runs = stride(from: 0, to: 10_000, by: 2).map { $0..<($0 + 1) }
        let rects = M.markRects(rows: [runs], columnOrigin: 0, cellWidth: 10,
                                documentWidth: 100_000,
                                trackSize: CGSize(width: 500, height: 10), minWidth: 2)
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].minX, 0, accuracy: 1e-9)
        XCTAssertEqual(rects[0].maxX, 500, accuracy: 0.1)
    }

    /// Content narrower than the scroll view may sit away from the document's
    /// leading edge; the caller folds that into columnOrigin.
    func testColumnOriginShiftsTheMarks() {
        let a = M.markRects(rows: [[0..<10]], columnOrigin: 0, cellWidth: 10,
                            documentWidth: 1000, trackSize: CGSize(width: 1000, height: 10))
        let b = M.markRects(rows: [[0..<10]], columnOrigin: 250, cellWidth: 10,
                            documentWidth: 1000, trackSize: CGSize(width: 1000, height: 10))
        XCTAssertEqual(b[0].minX - a[0].minX, 250, accuracy: 1e-9)
    }

    func testNoDocumentNoMarks() {
        XCTAssertEqual(M.markRects(rows: [[0..<3]], columnOrigin: 0, cellWidth: 10,
                                   documentWidth: 0,
                                   trackSize: CGSize(width: 500, height: 10)), [])
    }

    // MARK: Thumb and offsets

    func testNoThumbWhenTheContentFits() {
        XCTAssertNil(M.thumb(metrics(document: 400, visible: 400), trackWidth: 400))
        XCTAssertNil(M.thumb(metrics(document: 300, visible: 400), trackWidth: 400))
        XCTAssertFalse(metrics(document: 300, visible: 400).overflows)
        XCTAssertTrue(metrics(document: 401, visible: 400).overflows)
    }

    func testThumbLengthIsTheVisibleShare() throws {
        let t = try XCTUnwrap(M.thumb(metrics(document: 2000, visible: 500, offset: 0),
                                      trackWidth: 400))
        XCTAssertEqual(t.length, 100, accuracy: 1e-9)
        XCTAssertEqual(t.x, 0, accuracy: 1e-9)
    }

    func testThumbReachesBothEndsOfTheTrack() throws {
        let end = try XCTUnwrap(M.thumb(metrics(document: 2000, visible: 500, offset: 1500),
                                        trackWidth: 400))
        XCTAssertEqual(end.x + end.length, 400, accuracy: 1e-9)
        let mid = try XCTUnwrap(M.thumb(metrics(document: 2000, visible: 500, offset: 750),
                                        trackWidth: 400))
        XCTAssertEqual(mid.x, 150, accuracy: 1e-9)
    }

    /// A very long sequence would shrink the thumb to nothing; it keeps a
    /// grabbable minimum and still travels the whole track.
    func testThumbKeepsAMinimumLength() throws {
        let m = metrics(document: 50_000, visible: 900, offset: 49_100)
        let t = try XCTUnwrap(M.thumb(m, trackWidth: 900, minLength: 24))
        XCTAssertEqual(t.length, 24, accuracy: 1e-9)
        XCTAssertEqual(t.x + t.length, 900, accuracy: 1e-9)
    }

    func testThumbPositionRoundTripsToTheOffset() throws {
        for (doc, vis) in [(CGFloat(2000), CGFloat(500)), (50_000, 900), (901, 900)] {
            for frac in [CGFloat(0), 0.13, 0.5, 0.99, 1] {
                let m = metrics(document: doc, visible: vis, offset: (doc - vis) * frac)
                let t = try XCTUnwrap(M.thumb(m, trackWidth: 700))
                XCTAssertEqual(M.offset(forThumbX: t.x, m, trackWidth: 700),
                               m.offset, accuracy: 1e-6, "doc \(doc) frac \(frac)")
            }
        }
    }

    func testDraggingPastTheEndsClamps() {
        let m = metrics(document: 2000, visible: 500)
        XCTAssertEqual(M.offset(forThumbX: -50, m, trackWidth: 400), 0)
        XCTAssertEqual(M.offset(forThumbX: 9999, m, trackWidth: 400), 1500)
        XCTAssertEqual(M.clampOffset(-1, m), 0)
        XCTAssertEqual(M.clampOffset(1e9, m), 1500)
    }

    func testOffsetIsZeroWhenNothingScrolls() {
        let m = metrics(document: 300, visible: 400)
        XCTAssertEqual(M.offset(forThumbX: 120, m, trackWidth: 400), 0)
        XCTAssertEqual(M.offset(centeringTrackX: 120, m, trackWidth: 400), 0)
    }

    /// Clicking a mark centres the residues it stands for.
    func testClickOnAMarkCentresItsResidues() {
        let m = metrics(document: 10_000, visible: 1000)
        let track: CGFloat = 500
        let rects = M.markRects(rows: [[600..<610]], columnOrigin: 0, cellWidth: 10,
                                documentWidth: m.documentWidth,
                                trackSize: CGSize(width: track, height: 10))
        let offset = M.offset(centeringTrackX: rects[0].midX, m, trackWidth: track)
        // Columns 600..<610 span 6000...6100 in the document.
        XCTAssertEqual(offset + m.visibleWidth / 2, 6050, accuracy: 1e-6)
    }

    func testClickNearAnEndClampsTheJump() {
        let m = metrics(document: 10_000, visible: 1000)
        XCTAssertEqual(M.offset(centeringTrackX: 2, m, trackWidth: 500), 0)
        XCTAssertEqual(M.offset(centeringTrackX: 499, m, trackWidth: 500), 9000)
    }

    // MARK: Scroll view bridge

    /// The model against a real NSScrollView: it reads the metrics the bar
    /// draws from, and scrolling through it moves the clip view (clamped).
    func testModelTracksAndScrollsARealScrollView() {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 60)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let scrollView = NSScrollView(frame: frame)
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 2000, height: 60))
        scrollView.documentView = document
        let probe = SequenceScrollProbe.ProbeView(
            frame: NSRect(x: 30, y: 0, width: 1900, height: 40))
        document.addSubview(probe)
        window.contentView = scrollView

        let model = SequenceScrollModel()
        probe.model = model
        model.attach(probe: probe)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(model.metrics.documentWidth, 2000, accuracy: 0.5)
        XCTAssertEqual(model.metrics.visibleWidth, 400, accuracy: 0.5)
        XCTAssertEqual(model.metrics.contentMinX, 30, accuracy: 0.5)
        XCTAssertEqual(model.metrics.offset, 0, accuracy: 0.5)
        XCTAssertTrue(model.metrics.overflows)

        model.scroll(toOffset: 500)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 500, accuracy: 0.5)
        XCTAssertEqual(model.metrics.offset, 500, accuracy: 0.5)

        model.scroll(toOffset: 99_999)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 1600, accuracy: 0.5)
        XCTAssertEqual(model.metrics.offset, 1600, accuracy: 0.5)

        // A scroll made by anything else (wheel, trackpad) is picked up too.
        scrollView.contentView.scroll(to: NSPoint(x: 120, y: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.metrics.offset, 120, accuracy: 0.5)
        window.close()
    }

    /// The bar itself, in a window, driven by mouse events: a press on the
    /// track jumps there, and dragging on from that point moves the thumb
    /// with the pointer. Skipped (not failed) where the session will not
    /// deliver synthetic events to SwiftUI.
    func testPressAndDragOnTheBarScrollTheView() throws {
        let scrollFrame = NSRect(x: 0, y: 0, width: 400, height: 60)
        let scrollWindow = NSWindow(contentRect: scrollFrame, styleMask: [.borderless],
                                    backing: .buffered, defer: true)
        scrollWindow.isReleasedWhenClosed = false
        let scrollView = NSScrollView(frame: scrollFrame)
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 2000, height: 60))
        scrollView.documentView = document
        let probe = SequenceScrollProbe.ProbeView(frame: document.bounds)
        document.addSubview(probe)
        scrollWindow.contentView = scrollView
        let model = SequenceScrollModel()
        probe.model = model
        model.attach(probe: probe)

        let barFrame = NSRect(x: 0, y: 0, width: 400, height: SequenceScrollBar.height)
        let barWindow = NSWindow(contentRect: barFrame, styleMask: [.borderless],
                                 backing: .buffered, defer: false)
        barWindow.isReleasedWhenClosed = false
        barWindow.contentView = NSHostingView(rootView:
            SequenceScrollBar(model: model, rows: [], columnInset: 0, cellWidth: 10)
                .environmentObject(ThemeManager.shared)
                .frame(width: 400, height: SequenceScrollBar.height))
        barWindow.orderFrontRegardless()
        defer { barWindow.close(); scrollWindow.close() }
        func spin(_ t: TimeInterval = 0.1) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
        spin(0.3)
        XCTAssertEqual(model.metrics.documentWidth, 2000, accuracy: 0.5)

        func send(_ type: NSEvent.EventType, x: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: SequenceScrollBar.height / 2),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: barWindow.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            barWindow.sendEvent(event)
            spin()
        }

        // Track is 396pt wide, inset 2pt: x = 300 is track 298, i.e. document
        // 298/396 * 2000 = 1505.05, centred in the 400pt view -> offset 1305.05.
        try send(.leftMouseDown, x: 300)
        try XCTSkipIf(model.metrics.offset == 0,
                      "synthetic mouse events are not delivered to SwiftUI here")
        XCTAssertEqual(model.metrics.offset, 1305.05, accuracy: 1)
        XCTAssertEqual(scrollView.contentView.bounds.origin.x, 1305.05, accuracy: 1)

        // Thumb is 79.2pt, so it travels 316.8pt for 1600pt of offset:
        // 30pt of drag = 151.5pt of scroll.
        try send(.leftMouseDragged, x: 315)
        try send(.leftMouseDragged, x: 330)
        XCTAssertEqual(model.metrics.offset, 1305.05 + 151.5, accuracy: 2)

        // Dragging far past the end clamps; release ends the drag.
        try send(.leftMouseDragged, x: 900)
        XCTAssertEqual(model.metrics.offset, 1600, accuracy: 0.5)
        try send(.leftMouseUp, x: 900)

        // A new press on the thumb (now at the right end) drags without a jump.
        try send(.leftMouseDown, x: 380)
        XCTAssertEqual(model.metrics.offset, 1600, accuracy: 0.5)
        try send(.leftMouseDragged, x: 340)
        XCTAssertEqual(model.metrics.offset, 1600 - 40 / 316.8 * 1600, accuracy: 2)
        try send(.leftMouseUp, x: 340)
    }

    // MARK: Cost

    /// A whole-structure selection on a large complex: one pass, well inside
    /// a frame.
    func testRunsOverALargeStructureAreCheap() {
        let cells = (0..<20).flatMap { c in row("big", "C\(c)", 1...1000) }
        let sel = Set(cells.map { $0.selKey })
        measure {
            let runs = M.selectedRuns(in: cells, selected: sel)
            XCTAssertEqual(runs, [0..<20_000])
        }
    }
}
