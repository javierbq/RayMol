// SequenceScrollBar.swift — the sequence viewer's horizontal scrollbar.
//
// A scrollbar that is always on screen (the system one only appears during a
// scroll gesture, so a plain mouse had no way through a long sequence), with
// marks on its track showing where the selected residues sit in the whole
// sequence — as PyMOL's sequence viewer does (SeqDraw in layer1/Seq.cpp: one
// band of the track per object row, a mark per run of selected columns).
//
// The maths is pure and lives in `SequenceScrollMath` so it can be tested
// without a window; the AppKit/SwiftUI pieces below are macOS-only (iOS and
// iPadOS scroll by touch).

import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Pure maths

enum SequenceScrollMath {

    /// What the scroll view reports, in points along the horizontal axis.
    struct Metrics: Equatable {
        /// Full width of the scrollable document.
        var documentWidth: CGFloat = 0
        /// Width of the visible part.
        var visibleWidth: CGFloat = 0
        /// Leading edge of the visible part within the document.
        var offset: CGFloat = 0
        /// Where the sequence content's leading edge sits in the document
        /// (non-zero when the scroll view centres content narrower than itself).
        var contentMinX: CGFloat = 0

        var overflows: Bool { SequenceScrollMath.maxOffset(self) > 0.5 }
    }

    static func maxOffset(_ m: Metrics) -> CGFloat {
        max(0, m.documentWidth - m.visibleWidth)
    }

    static func clampOffset(_ offset: CGFloat, _ m: Metrics) -> CGFloat {
        min(max(0, offset), maxOffset(m))
    }

    // MARK: Selection runs

    /// Runs of adjacent selected columns in one object row (half-open column
    /// ranges). Gap, chain-break and chain-label cells are never selected, so
    /// they end a run. O(n) in the row length; returns [] straight away when
    /// nothing is selected.
    static func selectedRuns(in residues: [SequenceResidue],
                             selected: Set<String>) -> [Range<Int>] {
        guard !selected.isEmpty else { return [] }
        var runs: [Range<Int>] = []
        var start: Int? = nil
        // A het group spreads over several cells with one key, and neighbours
        // often share object/chain, so remember the last key's answer.
        var lastKey = ""
        var lastHit = false
        for (i, r) in residues.enumerated() {
            var hit = false
            if r.isSelectable {
                let key = r.selKey
                if key != lastKey {
                    lastKey = key
                    lastHit = selected.contains(key)
                }
                hit = lastHit
            }
            if hit {
                if start == nil { start = i }
            } else if let s = start {
                runs.append(s..<i)
                start = nil
            }
        }
        if let s = start { runs.append(s..<residues.count) }
        return runs
    }

    // MARK: Marks on the track

    /// Rectangles (in the track's own coordinates) marking the selected runs.
    ///
    /// The track stands for the whole document, so a column's x on the track
    /// is its x in the document scaled by `trackSize.width / documentWidth`.
    /// Each object row gets its own horizontal band of the track, top row
    /// first, as in PyMOL. A mark is never thinner than `minWidth`, and marks
    /// that touch or overlap within a band are merged, so the count stays
    /// bounded by the track's width however many residues are selected.
    ///
    /// - Parameters:
    ///   - rows: selected runs per object row (`selectedRuns`).
    ///   - columnOrigin: document x of column 0 (content leading edge + gutter).
    static func markRects(rows: [[Range<Int>]],
                          columnOrigin: CGFloat,
                          cellWidth: CGFloat,
                          documentWidth: CGFloat,
                          trackSize: CGSize,
                          minWidth: CGFloat = 2,
                          verticalInset: CGFloat = 1) -> [CGRect] {
        guard documentWidth > 0, trackSize.width > 0, !rows.isEmpty else { return [] }
        let scale = trackSize.width / documentWidth
        let usable = max(1, trackSize.height - 2 * verticalInset)
        let band = usable / CGFloat(rows.count)
        var rects: [CGRect] = []
        for (rowIndex, runs) in rows.enumerated() {
            let y = verticalInset + band * CGFloat(rowIndex)
            let h = max(1, band)
            var last: CGRect? = nil
            for run in runs where !run.isEmpty {
                var x0 = (columnOrigin + CGFloat(run.lowerBound) * cellWidth) * scale
                var x1 = (columnOrigin + CGFloat(run.upperBound) * cellWidth) * scale
                if x1 - x0 < minWidth {
                    let mid = (x0 + x1) / 2
                    x0 = mid - minWidth / 2
                    x1 = mid + minWidth / 2
                }
                // Keep a widened mark on the track.
                if x0 < 0 { x1 -= x0; x0 = 0 }
                if x1 > trackSize.width { x0 -= (x1 - trackSize.width); x1 = trackSize.width }
                x0 = max(0, x0)
                if let l = last, x0 <= l.maxX {
                    last = CGRect(x: l.minX, y: y, width: max(l.maxX, x1) - l.minX, height: h)
                } else {
                    if let l = last { rects.append(l) }
                    last = CGRect(x: x0, y: y, width: x1 - x0, height: h)
                }
            }
            if let l = last { rects.append(l) }
        }
        return rects
    }

    // MARK: Thumb

    /// The thumb's leading x and length on a track `trackWidth` wide, or nil
    /// when the content fits (nothing to scroll).
    static func thumb(_ m: Metrics, trackWidth: CGFloat,
                      minLength: CGFloat = 24) -> (x: CGFloat, length: CGFloat)? {
        let maxOff = maxOffset(m)
        guard maxOff > 0.5, trackWidth > 0, m.documentWidth > 0 else { return nil }
        let natural = trackWidth * m.visibleWidth / m.documentWidth
        let length = min(trackWidth, max(minLength, natural))
        let travel = trackWidth - length
        let x = travel * clampOffset(m.offset, m) / maxOff
        return (x, length)
    }

    /// Scroll offset that puts the thumb's leading edge at `thumbX`
    /// (the inverse of `thumb`), clamped to the scrollable range.
    static func offset(forThumbX thumbX: CGFloat, _ m: Metrics,
                       trackWidth: CGFloat, minLength: CGFloat = 24) -> CGFloat {
        let maxOff = maxOffset(m)
        guard maxOff > 0, trackWidth > 0, m.documentWidth > 0 else { return 0 }
        let natural = trackWidth * m.visibleWidth / m.documentWidth
        let length = min(trackWidth, max(minLength, natural))
        let travel = trackWidth - length
        guard travel > 0 else { return 0 }
        return clampOffset(thumbX / travel * maxOff, m)
    }

    /// Scroll offset that centres the document point under track position
    /// `trackX` in the visible area — a click on the track (or on a mark)
    /// jumps there.
    static func offset(centeringTrackX trackX: CGFloat, _ m: Metrics,
                       trackWidth: CGFloat) -> CGFloat {
        guard trackWidth > 0 else { return 0 }
        let documentX = trackX / trackWidth * m.documentWidth
        return clampOffset(documentX - m.visibleWidth / 2, m)
    }
}

#if os(macOS)

// MARK: - Scroll view bridge

/// Tracks the sequence ScrollView's NSScrollView: publishes its horizontal
/// metrics and scrolls it. Held by SequencePanel with @State (not
/// @StateObject) so a scroll tick re-renders only the scrollbar, never the
/// residue grid.
final class SequenceScrollModel: ObservableObject {
    @Published private(set) var metrics = SequenceScrollMath.Metrics()

    private weak var scrollView: NSScrollView?
    private weak var probe: NSView?
    private var observers: [NSObjectProtocol] = []
    private var refreshQueued = false

    deinit { detach() }

    private func detach() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    /// Called by the probe once it sits inside the scroll view's document.
    func attach(probe: NSView) {
        self.probe = probe
        let found = probe.enclosingScrollView
        if found !== scrollView {
            detach()
            scrollView = found
            if let sv = found {
                let clip = sv.contentView
                clip.postsBoundsChangedNotifications = true
                clip.postsFrameChangedNotifications = true
                let nc = NotificationCenter.default
                for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                    observers.append(nc.addObserver(forName: name, object: clip, queue: .main) {
                        [weak self] _ in self?.refresh()
                    })
                }
            }
        }
        setNeedsRefresh()
    }

    /// Coalesced refresh for calls made during layout (publishing there would
    /// change state in the middle of a view update).
    func setNeedsRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshQueued = false
            self?.refresh()
        }
    }

    private func refresh() {
        guard let sv = scrollView else { return }
        let clip = sv.contentView
        var m = SequenceScrollMath.Metrics()
        m.visibleWidth = clip.bounds.width
        m.offset = clip.bounds.origin.x
        if let doc = sv.documentView {
            m.documentWidth = doc.bounds.width
            if let probe, probe.window != nil {
                m.contentMinX = probe.convert(probe.bounds, to: doc).minX
            }
        }
        if m != metrics { metrics = m }
    }

    func scroll(toOffset offset: CGFloat) {
        guard let sv = scrollView else { return }
        let clip = sv.contentView
        var origin = clip.bounds.origin
        let x = SequenceScrollMath.clampOffset(offset, metrics)
        guard abs(origin.x - x) > 0.01 else { return }
        origin.x = x
        clip.scroll(to: origin)
        sv.reflectScrolledClipView(clip)
    }
}

/// Invisible view placed behind the sequence content; it finds the enclosing
/// NSScrollView and reports the content's size changes to the model.
struct SequenceScrollProbe: NSViewRepresentable {
    let model: SequenceScrollModel

    final class ProbeView: NSView {
        weak var model: SequenceScrollModel?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { model?.attach(probe: self) }
        }
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if window != nil { model?.attach(probe: self) }
        }
        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            model?.setNeedsRefresh()
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.model = model
        return v
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.model = model
        model.setNeedsRefresh()
    }
}

// MARK: - Scrollbar view

struct SequenceScrollBar: View {
    @ObservedObject var model: SequenceScrollModel
    /// Selected column runs per object row (SequenceScrollMath.selectedRuns).
    let rows: [[Range<Int>]]
    /// x of column 0 within the sequence content (padding + name gutter).
    let columnInset: CGFloat
    let cellWidth: CGFloat

    @EnvironmentObject private var themeManager: ThemeManager
    /// Pointer's distance from the thumb's leading edge while dragging.
    @State private var grab: CGFloat? = nil
    @State private var hovering = false

    static let height: CGFloat = 12
    private static let trackInset: CGFloat = 2

    var body: some View {
        let theme = themeManager.active
        let m = model.metrics
        GeometryReader { geo in
            let trackSize = CGSize(width: max(0, geo.size.width - 2 * Self.trackInset),
                                   height: geo.size.height - 2)
            Canvas { ctx, _ in
                ctx.translateBy(x: Self.trackInset, y: 1)
                let track = CGRect(origin: .zero, size: trackSize)
                ctx.fill(Path(roundedRect: track, cornerRadius: 3),
                         with: .color(theme.panelText.color.opacity(0.08)))
                // Marks first, the translucent thumb over them (PyMOL draws
                // its handle at 0.35 alpha for the same reason).
                let marks = SequenceScrollMath.markRects(
                    rows: rows,
                    columnOrigin: m.contentMinX + columnInset,
                    cellWidth: cellWidth,
                    documentWidth: m.documentWidth,
                    trackSize: trackSize)
                let markColor = GraphicsContext.Shading.color(theme.selectionName.color)
                for r in marks { ctx.fill(Path(r), with: markColor) }
                if let t = SequenceScrollMath.thumb(m, trackWidth: trackSize.width) {
                    let thumb = CGRect(x: t.x, y: 0, width: t.length, height: trackSize.height)
                    let active = hovering || grab != nil
                    let p = Path(roundedRect: thumb, cornerRadius: 3)
                    ctx.fill(p, with: .color(theme.panelText.color.opacity(active ? 0.42 : 0.28)))
                    ctx.stroke(p, with: .color(theme.panelText.color.opacity(0.55)), lineWidth: 0.5)
                }
            }
            .contentShape(Rectangle())
            .gesture(drag(trackWidth: trackSize.width))
            .onHover { hovering = $0 }
        }
        .frame(height: Self.height)
        .accessibilityElement()
        .accessibilityLabel("Sequence scroll position")
        .accessibilityValue(accessibilityValue(m))
        .accessibilityAdjustableAction { direction in
            let step = max(cellWidth, model.metrics.visibleWidth / 2)
            switch direction {
            case .increment: model.scroll(toOffset: model.metrics.offset + step)
            case .decrement: model.scroll(toOffset: model.metrics.offset - step)
            @unknown default: break
            }
        }
    }

    private func accessibilityValue(_ m: SequenceScrollMath.Metrics) -> String {
        let maxOff = SequenceScrollMath.maxOffset(m)
        guard maxOff > 0.5 else { return "All of the sequence is visible" }
        return "\(Int((m.offset / maxOff * 100).rounded())) percent"
    }

    /// Press on the thumb drags it; press anywhere else on the track jumps
    /// there (centred) and keeps dragging from that point.
    private func drag(trackWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let m = model.metrics
                guard m.overflows else { return }
                let x = value.location.x - Self.trackInset
                if grab == nil {
                    let startX = value.startLocation.x - Self.trackInset
                    if let t = SequenceScrollMath.thumb(m, trackWidth: trackWidth),
                       startX >= t.x, startX <= t.x + t.length {
                        grab = startX - t.x
                    } else {
                        let target = SequenceScrollMath.offset(
                            centeringTrackX: startX, m, trackWidth: trackWidth)
                        var jumped = m
                        jumped.offset = target
                        let t = SequenceScrollMath.thumb(jumped, trackWidth: trackWidth)
                        grab = startX - (t?.x ?? 0)
                        model.scroll(toOffset: target)
                        if value.translation == .zero { return }
                    }
                }
                model.scroll(toOffset: SequenceScrollMath.offset(
                    forThumbX: x - (grab ?? 0), m, trackWidth: trackWidth))
            }
            .onEnded { _ in grab = nil }
    }
}

#endif
