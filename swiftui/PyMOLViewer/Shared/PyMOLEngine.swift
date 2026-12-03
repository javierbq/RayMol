// PyMOLEngine.swift — Singleton managing the PyMOL instance lifecycle
// Wraps the C bridge API and publishes observable state for SwiftUI views.

import Foundation
import Combine
import SwiftUI
import MetalKit
#if os(iOS)
import UIKit
#endif
#if RAYMOL_MPNN
import MPNNKit
#endif

/// Frequently-changing movie/timeline playback state, kept in its OWN
/// ObservableObject so the ≈10/s frame ticks during playback re-render only the
/// TransportBar (the lone observer) and not the inspector/menus that observe
/// PyMOLEngine. Mirrors the core; updated by PyMOLEngine.parsePlaybackFeedback.
final class PlaybackState: ObservableObject {
    @Published var currentFrame: Int = 1   // 1-based, == cmd.get_frame()
    @Published var frameCount: Int = 1     // == cmd.count_frames()
    @Published var isPlaying: Bool = false // == cmd.get_movie_playing()
    @Published var movieFPS: Double = 15   // == movie_fps setting
    @Published var movieLoop: Bool = true  // == movie_loop setting
}

enum MeasureKind: String { case distance, angle, dihedral }

/// One PyMOL setting for the Settings panel. type: 1 bool, 2 int, 3 float,
/// 4 float3, 5 color, 6 string (pymol.setting type codes).
struct SettingItem: Identifiable, Equatable, Codable {
    let name: String
    let type: Int
    var val: String
    var id: String { name }
}

/// Progress of a model-weight download, decoded from the Python fetcher's
/// `WEIGHTS:` marker (#284).
///
/// The key set is a contract with `pymol/predictors/fetching.py`. It is deliberately a
/// handful of scalars: unlike the object panel's list it cannot grow with the session,
/// so it stays far under PyMOL's 1024-char feedback-line cap and can ride the line
/// inline instead of needing the tempfile dance OBJPANEL: uses.
struct WeightsFetchState: Codable, Equatable {
    /// Bundle id, e.g. "boltz2-mlx-int8".
    let id: String
    /// running | done | error | cancelled
    let state: String
    /// download | extract | cached
    let phase: String
    let fraction: Double
    /// Bytes so far, and the bundle's total. `received` is 0 outside the download
    /// phase: the extract fraction is a share of the archive's UNCOMPRESSED size,
    /// so scaling `total` -- the compressed download's size -- by it would be a
    /// plausible-looking lie.
    let received: Int
    let total: Int
    /// Seconds since the transfer began. Optional so a payload from an older Python
    /// side still decodes — a missing ETA is a cosmetic loss, a failed decode would
    /// take the whole progress sheet with it.
    let elapsed: Double?
    let error: String?

    var isRunning: Bool { state == "running" }
    var isError: Bool { state == "error" }
    var isExtracting: Bool { phase == "extract" }

    /// Seconds remaining, from the AVERAGE rate so far, or nil when it cannot be
    /// estimated honestly (no elapsed, nothing received yet, or not downloading).
    ///
    /// Average rather than instantaneous on purpose: chunk-to-chunk timings jitter
    /// enough that an instantaneous estimate swings between wildly different numbers.
    /// Suppressed for the first second, where the divisor is small enough to produce
    /// an absurd figure.
    var secondsRemaining: Double? {
        guard phase == "download", total > 0, received > 0,
              let elapsed, elapsed > 1.0 else { return nil }
        let rate = Double(received) / elapsed
        guard rate > 0 else { return nil }
        return Double(total - received) / rate
    }
}

/// The atom/residue under a long-press, for the iOS context menu. `isEmpty`
/// means the press landed on background (no atom) → scene-level actions.
struct LongPressHit: Equatable, Identifiable {
    let id = UUID()
    var isEmpty: Bool
    var obj = "", chain = "", resi = "", resn = "", name = "", sel = ""
    /// Menu title, e.g. "ALA 42 · chain A" (or "Scene" for empty space).
    var title: String {
        if isEmpty { return "Scene" }
        var t = resn.isEmpty ? resi : "\(resn) \(resi)"
        if !chain.isEmpty { t += " · chain \(chain)" }
        return t
    }
}

/// The drawn surface point and normal under a screen point (#614), from
/// `PyMOLBridge_SurfacePick`: the camera ray, clipped to the slab, against the
/// geometry surfaces, cartoons, spheres and sticks actually draw (Metal's clip
/// rules included). World (model) space, the same space `cmd.get_coords` uses.
struct SurfacePick: Equatable {
    /// The hit point.
    var point: SIMD3<Float>
    /// Unit normal facing the camera. On a grazing hit (`facing` < 0.05) it is
    /// nudged toward the camera until it faces it by 0.05 (about 3° at most
    /// when `facing` >= 0).
    var normal: SIMD3<Float>
    /// Eye-space distance along the view axis, in Å.
    var depth: Float
    /// dot(oriented normal, toward-camera direction) BEFORE the nudge: > 0 on
    /// every hit that is not grazing.
    var facing: Float
    /// The ray met the geometry from inside: the far wall of a clipped closed
    /// shape. On open two-sided geometry (cartoon sheets) it only means "back
    /// face", so orient things with `normal` and `facing`, not with this.
    var inside: Bool
    /// A flat interior cap at a clip plane (`metal_interior_cap`).
    var cap: Bool

    /// Floats `PyMOLBridge_SurfacePick` writes: x, y, z, nx, ny, nz, depth, facing.
    static let rawCount = 8

    /// Parse the bridge's output. `flags` is its return value: 0 on a miss,
    /// else 1 | inside << 1 | cap << 2. nil on a miss, a wrong count or a
    /// non-finite value.
    init?(raw: [Float], flags: Int32) {
        guard flags & 1 != 0, raw.count == Self.rawCount,
              raw.allSatisfy({ $0.isFinite }) else { return nil }
        point = SIMD3(raw[0], raw[1], raw[2])
        normal = SIMD3(raw[3], raw[4], raw[5])
        depth = raw[6]
        facing = raw[7]
        inside = flags & 2 != 0
        cap = flags & 4 != 0
    }

    /// View NDC (x and y in [-1, 1] over the whole view, +y up, as the viewport
    /// computes it from the view bounds) to the scene viewport's NDC, the space
    /// the pick takes.
    ///
    /// Mirrors `PyMOLBridge_RenderMetalFrame`: with a letterbox aspect the scene
    /// is drawn into a centred sub-rect of that aspect, full height when the
    /// view is wider than it and full width when it is taller, and PyMOL is
    /// reshaped to that sub-rect. A `letterboxAspect` <= 0 (or not finite) means
    /// the scene fills the view: the identity, whatever `viewAspect` is.
    ///
    /// nil in the bars around the sub-rect, or for a non-finite input. The
    /// bridge rounds the sub-rect to whole pixels; this works in continuous NDC,
    /// so the two can differ by under a pixel at its edge.
    static func sceneNDC(viewNDC: SIMD2<Float>, viewAspect: Float,
                         letterboxAspect: Float) -> SIMD2<Float>? {
        guard viewNDC.x.isFinite, viewNDC.y.isFinite else { return nil }
        guard letterboxAspect.isFinite, letterboxAspect > 0 else { return viewNDC }
        guard viewAspect.isFinite, viewAspect > 0 else { return nil }
        var s = viewNDC
        if viewAspect > letterboxAspect {
            s.x *= viewAspect / letterboxAspect   // bars left and right
        } else {
            s.y *= letterboxAspect / viewAspect   // bars top and bottom
        }
        // A point on the sub-rect's edge must not fall into the bar by rounding.
        let slack: Float = 1e-5
        guard abs(s.x) <= 1 + slack, abs(s.y) <= 1 + slack else { return nil }
        return SIMD2(min(max(s.x, -1), 1), min(max(s.y, -1), 1))
    }
}

final class PyMOLEngine: ObservableObject {
    static let shared = PyMOLEngine()

    // Published state for UI binding
    @Published var feedbackLog: [String] = []
    @Published var objects: [MoleculeObject] = []
    // Loaded multiple-sequence alignments (#296). Not objects: they carry no geometry
    // and the Executive knows nothing about them, so they ride the same OBJPANEL:
    // payload but live in their own list and their own panel section.
    @Published var alignments: [AlignmentEntry] = []
    // MSA searches still running (#298). Separate from `alignments` because a search is
    // not an alignment yet — it has no depth, no columns and nothing to attach — and it
    // stops existing the moment it becomes one.
    @Published var msaSearches: [MSASearchEntry] = []
    // Recently failed MSA searches with their reasons (#598). Read only by the Predict
    // bar, on `panelPolled`, so not @Published: it must not repaint the panel.
    var msaFailures: [MSAFailureEntry] = []
    // Fires once per object-panel poll, whether or not anything changed. The guarded
    // @Published lists above emit only on change, and a search that fails changes
    // nothing a state machine waiting on it can see (#598).
    let panelPolled = PassthroughSubject<Void, Never>()
    @Published var sequences: [SequenceObject] = []
    @Published var selectedResidueKeys: Set<String> = []
    // Set when an iOS long-press identifies an atom/residue (or empty space);
    // ContentView observes this to present the context menu, then clears it.
    @Published var longPressHit: LongPressHit?
    @Published var isReady = false
    // Long-op ("Calculating…") overlay state. isBusy flips on only after a 2s
    // delay so quick ops never flash it; busyLabel describes the operation.
    @Published var isBusy = false
    @Published var busyLabel = ""
    // Model-weight download in flight, mirrored from the Python fetcher's WEIGHTS:
    // marker (#284). nil means nothing to show. A FAILED fetch is deliberately left
    // here after it settles, so the sheet can say why nothing happened rather than
    // just vanishing; success and cancellation clear it.
    @Published var weightsFetch: WeightsFetchState?
    /// Running predictions, newest-object-first, refreshed by the 500 ms panel
    /// poll. Rendered by ProgressTray. Guarded on assignment like every other
    /// collection here -- an unguarded 2 Hz assignment re-lays-out the tray on
    /// every tick even when nothing changed.
    @Published var predictionJobs: [PredictionJobState] = []
    /// Running backbone designs (#342), refreshed by the same poll. A separate array from
    /// `predictionJobs`, not a merged one: they are separate job tables with separate
    /// cancel commands, and the tray renders them with different words. Same record type,
    /// because `designing.pending_info` publishes the same keys as
    /// `predicting.pending_info` deliberately. Guarded on assignment for the same reason.
    @Published var designJobs: [PredictionJobState] = []
    /// Running and recently-settled MORPH jobs (#morph), refreshed by the same poll.
    /// Separate from `predictionJobs`/`designJobs` — different cancel/dismiss commands,
    /// different tray card words. Guarded on assignment for the same reason.
    @Published var morphJobs: [PredictionJobState] = []
    /// Completed morph name → source-object name, refreshed by the panel poll.
    /// Populated once the Python side confirms delivery; cleared when the morph
    /// object is deleted. Used by the inspector sheet to connect a re-morph to
    /// the correct source without a separate lookup.
    @Published var morphSources: [String: String] = [:]
    /// Completed morph name → the settings that produced it, derived from the
    /// wire spec in the payload. Populated in lock-step with `morphSources`.
    /// `movieSmooth` is left at its default (the wire does not carry it).
    @Published var morphSpecs: [String: MorphSettings] = [:]
    /// Bytes one morph frame of each multi-state molecule would hold, from the
    /// panel payload's `morph_bytes_per_frame` (Python's `bytes_per_frame`). The
    /// Morph sheet and the Play-models sheet multiply it by their frame count.
    /// Its keys are also relied on as the multi-state molecules not being built
    /// (the morph-name resolver, the card's Morph… button): Python publishes a
    /// figure only for those (appkit_inspector._morph_frame_costs), and a
    /// molecule whose figure failed drops out until its next one.
    @Published var morphBytesPerFrame: [String: Int] = [:]
    /// Atoms one morph frame of each multi-state molecule would hold (state 1),
    /// from the panel payload's `morph_atoms_per_frame` (`morph_estimate`'s
    /// `atoms`). The Morph sheet's build-time hint counts these: a discrete
    /// object's own atom count is every state's atoms.
    @Published var morphAtomsPerFrame: [String: Int] = [:]
    /// The panel payload's `morph_drawn_cap` (`morph_jobs.drawn_cap`): what the
    /// morph estimate adds for frames the Metal renderer keeps once drawn, at
    /// most. 0 when not counted (outside iOS, an older bundled Python), -1 for
    /// no limit, else bytes. Both morph sheets pass it to
    /// `MorphSettings.summary`.
    @Published var morphDrawnCap: Int = 0
    /// Morph names for which the tray's "auto-play on completion" flag is set.
    /// Keyed by the TARGET name (settings.morphName(for: source)); consumed and
    /// removed by `morphDidComplete(_:)`, dropped by each poll for a job that can
    /// no longer complete (`autoPlayAfterPoll`) and by a morph of that target
    /// started without auto-play. Not @Published — purely internal bookkeeping
    /// (readable for tests).
    private(set) var morphAutoPlay: Set<String> = []
    /// Currently-running morph names (isError == false in morph_jobs), tracked by
    /// the parse path to detect completions across consecutive polls.
    /// Updated only on the main thread inside `parseObjectPanelFeedback`.
    var runningMorphs: Set<String> = []
    /// Build numbers (`morph_jobs` `MorphJob.build`) of the finished morphs a panel
    /// poll has already reported. A number not in here is a morph built since the
    /// last poll, whether or not a poll saw it building: a small morph starts and
    /// finishes inside one poll's pump, so it never enters `runningMorphs`, and a
    /// rebuild with the same settings publishes the same source and spec.
    /// Main thread only, like `runningMorphs`.
    var seenMorphBuilds: Set<Int> = []
    /// Objects that a states clip in the lane names but that are not loaded, as of
    /// the last two panel polls (`clipObjectsPoll`). The lane dims such a clip and
    /// says why it plays nothing: a morph a session saved while it was still being
    /// built comes back without its object, and so does any clip whose object was
    /// deleted.
    @Published var missingClipObjects: Set<String> = []
    /// What the last poll found missing, before the two-poll rule.
    var absentClipObjects: Set<String> = []
    #if os(macOS)
    /// Binder Design mode (#342). macOS only, and GATED rather than merely unused: the
    /// controller it drives lives behind `#if os(macOS)` because RFD3Kit is macOS-only,
    /// and this file compiles on both platforms. An ungated reference here is exactly the
    /// leak that has broken the iOS slice three times (#174, #226/#238).
    @Published var binderDesignMode = false
    /// Experimental gate for Binder Design (#342). The RFD3 de-novo backbone path is not
    /// ready to be a shipped, advertised feature yet, so the Tools-menu item and the
    /// tool-picker row that ENTER the mode are hidden unless this is set. Off by default;
    /// enable for a dev/experimental session with RAYMOL_EXPERIMENTAL_BINDER_DESIGN=1
    /// (matches the debugPickEnabled / bullseyeEnabled env-flag pattern). The mode and its
    /// controller still compile and run — this only controls whether the UI OFFERS it.
    static let binderDesignExperimentalEnabled =
        ProcessInfo.processInfo.environment["RAYMOL_EXPERIMENTAL_BINDER_DESIGN"] != nil
    #endif
    // Restored from the last launch (#332). A session (.pse) that turns seq_view
    // on still wins — it assigns this property after launch, like any other setter.
    @Published var sequenceVisible = UserDefaults.standard
        .bool(forKey: PanelLayout.sequenceVisibleKey) {
        // Showing the strip must (re)fetch the sequence data — toggling the
        // panel on (menu/toolbar) only flipped this bool, so the strip rendered
        // empty until an unrelated load/refresh happened to repopulate it (the
        // "sequence only shows when the console is open" bug). Fetch on the
        // false→true edge; fetchSequences() no-ops until the engine is ready,
        // and the load path re-fetches then.
        didSet {
            UserDefaults.standard.set(sequenceVisible, forKey: PanelLayout.sequenceVisibleKey)
            if sequenceVisible && !oldValue { fetchSequences() }
        }
    }
    #if os(macOS)
    // #914: the side panel in a window too narrow to dock it (see
    // PanelLayout.macInspectorPresentation). ContentView keeps `macInspectorNarrow`
    // in step with the window; `macInspectorNarrowOpen` is the user opening the
    // panel anyway, which shows it full-width. Session-only, and reset on every
    // crossing, so a window that turns narrow always auto-hides the panel. Lives
    // here rather than in ContentView so the View-menu command (PyMOLApp) and the
    // tongue read and write the same state.
    @Published var macInspectorNarrow = false
    @Published var macInspectorNarrowOpen = false
    #endif
    // Names the sequence strip was last built from (issue #380): the panel only
    // rows ENABLED objects, so any path that changes what is enabled — the object
    // panel checkbox, "all", a group cascade, `disable` at the prompt, a scene or
    // session recall — has to republish it. Rather than hooking each of those,
    // parseObjectPanelFeedback compares the core's authoritative enabled set
    // against this and re-fetches on a mismatch, which is also immune to the
    // optimistic-UI flip racing the enable/disable command.
    var lastSequenceEnabled: Set<String> = []

    // True while the Theme studio preview is active: the viewport shows the
    // reserved __theme_preview example, so the sequence panel must read THAT
    // object (it's underscore-prefixed → excluded from public_objects) to stay
    // in sync with the displayed structure instead of the user's hidden objects.
    var themePreviewActive = false
    // True from `endThemePreview` until its THEMEPREVIEW:restore line is read.
    // The restore's set_session announces TIMELINE:ready like a session load,
    // but it puts back the session the studio hid, so the per-object players
    // (a morph's auto-play, an object's Play) keep going through it. Read and
    // cleared on the main thread, in feedback order: the restore prints its
    // line after set_session has announced the Timeline.
    private(set) var themeRestorePending = false

    // macOS "Trackpad" mouse mode: when on, the MetalViewport trackpad gesture
    // handlers (scroll/pinch) drive rotate/pan/zoom/roll/clip directly, mirroring
    // the iOS touch defaults, rather than routing the bare wheel to PyMOL's
    // mouse_mode binding (slab). Toggled by selecting "Trackpad" in MousePanel;
    // the chosen mode is persisted via @AppStorage in MousePanel.
    @Published var trackpadMode: Bool = false

    // Current MTKView drawable size in backing pixels (updated by the viewport
    // coordinator on resize). Used by the Export menu's "current size" render.
    @Published var viewportPixelSize: CGSize = .zero

    // While true (set during a panel-divider drag), the MetalViewport freezes its
    // drawable size so a fast drag doesn't reallocate all offscreen targets every
    // frame (choppy + OOM). Cleared on release → one reshape at the final size.
    var suppressDrawableResize = false

    // While a movie export is rendering, it owns the core off the main thread
    // (renderHiResPNG temporarily reshapes global core state + blocks on the
    // GPU). The live draw loop and the feedback poll — the other main-thread
    // core accessors — gate on this flag and skip, so the exporter is the sole
    // core user and the per-frame render no longer beachballs the UI. Set/cleared
    // on the main thread by MovieExporter; the export sheet is modal so no
    // interleaved commands run meanwhile. (#58 L-59)
    var exportRenderActive = false

    // Representation inspector state.
    // Per-object active representations + their current setting values + color
    // override, populated by pollDetails()/parseObjectDetailFeedback().
    @Published var objectDetails: [String: [RepState]] = [:]

    /// Materials the Inspector may offer, `default` first (#490). Delivered once
    /// by the core rather than compiled in: the table lives in
    /// layer1/Material.cpp, and a hard-coded copy would drift from it and offer
    /// looks this build cannot draw. Only the IMPLEMENTED rows arrive here --
    /// the rest are real ids that still work by name from the command line.
    @Published var materialNames: [(id: Int, name: String)] = []
    /// Each material's Custom knobs (#569), by material id, from the
    /// `MATKNOBS:<id>:` lines that follow MATERIALS.
    @Published var materialKnobs: [Int: [MaterialKnobInfo]] = [:]
    /// The layer Looks (pymol.looks), from the `LOOKS:` line after MATERIALS.
    @Published var materialLooks: [MaterialLook] = []
    /// How many times the material table has been asked for; see
    /// requestMaterialsIfNeeded().
    private var materialRequests = 0

    // Global "Scene" parameters (metal_*, depth_cue, fog, fov, surface_quality, bg).
    @Published var sceneState = SceneState()
    // Per-object state metadata (effective current state + overlay-all) for the
    // inspector STATE row; populated alongside objectDetails for expanded cards.
    @Published var objectMeta: [String: ObjStateMeta] = [:]
    // Saved scenes (ordered) + the current scene name, for the Scenes strip.
    @Published var sceneNames: [String] = []
    @Published var currentScene: String = ""
    // Live atom-count preview for the selection builder (nil = not previewing).
    @Published var selectionPreviewCount: Int? = nil
    // Set by the action menu's "Rename" to request a rename modal for this object
    // name (PyMOL's `wizard renaming` has no UI on the Metal/SwiftUI app). The
    // ObjectPanel observes this and presents a name-entry alert.
    @Published var pendingRename: String? = nil
    // Request channel for "New Group…" (#255): the object to put in a new group.
    // ObjectPanel presents the name-entry alert, mirroring pendingRename.
    @Published var pendingGroupFor: String? = nil
    // Request channel for "Copy to Object ▸ New Object…" (#461): the selection to
    // copy into a brand-new object. Same shape as pendingGroupFor — ObjectPanel
    // presents the name-entry alert, prefilled with PyMOL's own objNN default.
    @Published var pendingCopyToNew: String? = nil
    // Pick-debug instrumentation (active when PYMOL_PICKDEBUG is set): the last
    // click point in viewport (top-down, SwiftUI) points, drawn as a crosshair so
    // a screenshot shows click-vs-selection alignment. Set by MetalViewport.
    static let debugPickEnabled = ProcessInfo.processInfo.environment["PYMOL_PICKDEBUG"] != nil
    @Published var debugClickPoint: CGPoint? = nil
    // Interactive measurement: nil = off; otherwise taps pick atoms for a
    // distance/angle/dihedral. measureStatus is the prompt/result shown in the UI.
    @Published var measureMode: MeasureKind? = nil
    @Published var measureStatus: String = ""
    // Move mode: rigid-body object manipulation via an on-screen gizmo (driven by
    // metal_move.py / TTT matrix). interactionMode gates gesture routing in
    // MetalViewport; gizmo holds the projected handle geometry the overlay draws
    // and the handlers hit-test; armedAxis is the iOS tap-to-arm state.
    @Published var interactionMode: InteractionMode = .viewing
    // Design mode: protein-design overlay (MPNN score/design). Mutually exclusive
    // with Move and Measure modes — entering any one clears the others.
    @Published var designMode: Bool = false
    // Predict tool: an exclusive interaction mode like Move/Measure/Design, but its
    // "bar" is a form that composes cmd.predict rather than a viewport tool. Compiled
    // for BOTH platforms; on iOS whether it is OFFERED is a runtime question, and the
    // answer is PredictAvailability (Simulator / iOS version), not a #if.
    @Published var predictMode: Bool = false
    @Published var activeMoveObject: String? = nil
    @Published var armedAxis: GizmoHandle? = nil        // iOS tap-to-arm
    // Box Select (#358): the rubber-band rectangle, in viewport NDC. nil = the
    // mode is on but no box has been drawn yet. interactionMode == .boxSelect
    // gates gesture routing in MetalViewport (which freezes the camera while it
    // is on); boxDrag is the in-flight grab, live only between press and release.
    @Published var boxRect: BoxRect? = nil
    var boxDrag: BoxDrag? = nil
    // Adjust-frame mode: gizmo controls re-anchor the gizmo's own frame (origin +
    // inclination) instead of moving the structure — for precise custom pivots.
    // Active when the overlay toggle is on OR Shift is held (macOS). The gizmo
    // renders gray + semitransparent while active. Synced to metal_move.set_adjust.
    @Published var adjustFrameToggle = false { didSet { syncAdjustFrame() } }
    // @Published so the overlay toggle reflects Shift; callers must only assign it
    // on an actual change (it's polled on every hover move) to avoid re-render spam.
    @Published var moveShiftHeld = false { didSet { syncAdjustFrame() } }
    private var lastAdjustSent = false
    var adjustFrameActive: Bool { interactionMode == .move && (adjustFrameToggle || moveShiftHeld) }
    // macOS hover highlight — pushes the hovered handle to metal_move so the CGO
    // gizmo emphasizes it. Rebuilds are infrequent (only when the handle changes).
    @Published var hoveredHandle: GizmoHandle? = nil {
        didSet {
            guard interactionMode == .move, oldValue != hoveredHandle else { return }
            runPython("from pymol import metal_move as _mm\n_mm.set_hover('\(hoveredHandle?.pyName ?? "")')")
            // set_hover rebuilt the gizmo CGO with the new handle emphasized, but a
            // static scene's on-demand draw gate can consume the redisplay flag
            // before the next tick and leave the highlight unshown (the "hover does
            // nothing" symptom). Force one repaint so the emphasis actually appears.
            requestViewportRedraw()
        }
    }
    @Published var gizmo: GizmoGeometry? = nil
    // Debug bullseye (PYMOL_BULLSEYE=1): the live cursor position in gizmo NDC,
    // published on each move-mode hover so the on-screen overlay can draw a target
    // at the cursor next to the hit-test's handle markers — the visual twin of the
    // PYMOL_GIZMODEBUG log, for spotting cursor↔target mismatches.
    @Published var bullseyeCursorNDC: CGPoint? = nil
    static let bullseyeEnabled = ProcessInfo.processInfo.environment["PYMOL_BULLSEYE"] != nil
    // Hover pre-selection preview (issue #165, macOS): when true, moving the
    // pointer over the viewport highlights what a click WOULD select (in a
    // distinct light-cyan) without committing to 'sele'. User-toggleable in the
    // Mouse panel AND Scene ▸ Canvas. When false, hoverPreview() is a no-op.
    // Persisted across launches via UserDefaults (didSet); default on.
    @Published var hoverPreviewEnabled: Bool =
        (UserDefaults.standard.object(forKey: PyMOLEngine.hoverDefaultsKey) as? Bool ?? true) {
        didSet { UserDefaults.standard.set(hoverPreviewEnabled, forKey: PyMOLEngine.hoverDefaultsKey) }
    }
    static let hoverDefaultsKey = "raymol.hoverPreviewEnabled"
    // Hover READOUT (issue #359): a chip in the viewport's top-trailing corner
    // naming whatever is under the cursor, at the current selection level. Rides
    // on the SAME hover pick as the preview above but is independently
    // toggleable — some users want the highlight without the text, or the text
    // without the highlight. Persisted across launches; default on.
    @Published var hoverReadoutEnabled: Bool =
        (UserDefaults.standard.object(forKey: PyMOLEngine.hoverReadoutDefaultsKey) as? Bool ?? true) {
        didSet {
            UserDefaults.standard.set(hoverReadoutEnabled, forKey: PyMOLEngine.hoverReadoutDefaultsKey)
            if !hoverReadoutEnabled { hoverReadout = nil }
        }
    }
    static let hoverReadoutDefaultsKey = "raymol.hoverReadoutEnabled"
    // The formatted chip text, or nil when the pointer is over empty space (or
    // the readout is off) — so the chip never lingers with a stale identity.
    @Published var hoverReadout: String? = nil
    // Full settings catalog for the searchable Settings panel (loaded on demand).
    @Published var settingsCatalog: [SettingItem] = []
    // The single detail view that is currently open (accordion: at most one).
    // nil = none, `sceneDetailKey` = the SCENE card, otherwise an object name.
    // Drives which object the detail poll queries (collapsed = cheap).
    // Poll the just-expanded object's rep detail IMMEDIATELY here (at the source)
    // rather than waiting up to ~500ms for the next pollObjects tick — a heavy
    // surface build can starve that timer and the card lingers on "No
    // representations shown" / renders empty (#107). Doing it in didSet (instead
    // of a per-layout view .onChange) guarantees EVERY expand path fires the
    // refresh: iOS, macOS (whose layout had no such observer — the empty-panel
    // bug), session restore, and the PYMOL_AUTOEXPAND test hook.
    @Published var expandedDetail: String? = nil {
        didSet {
            guard expandedDetail != oldValue, expandedDetail != nil else { return }
            refreshExpandedDetail()
        }
    }
    // Sentinel for "the SCENE card is the open detail view" — a control char so
    // it can never collide with a real object name.
    static let sceneDetailKey = "\u{1}scene"

    // Reps the user toggled invisible but wants kept as listed "layers" (per
    // object) so they stay in the inspector and can be toggled back on, instead
    // of vanishing the moment they're hidden. Modified ONLY by explicit user
    // actions (hide keeps, show/delete removes) — never by the detail poll — so
    // there's no re-add race with the ~500ms poll.
    @Published var keptHidden: [String: Set<String>] = [:]

    // The .pse session file the user currently has open (Finder open / drag-drop /
    // Open… of a .pse, or the destination of a Save As). nil = never-saved session
    // (or a non-.pse structure was opened). Drives ⌘S overwrite vs Save As, and the
    // macOS window title. Cleared by Clear Session.
    @Published var currentSessionURL: URL? = nil

    // MARK: Timeline / playback (states · trajectories · movies)
    // In PyMOL these are ONE concept: a 1-based movie frame index that maps
    // (via mset) to a coordinate state. The CORE drives frame advance
    // (cmd.mplay → SceneIdle, ticked every Metal frame); Swift only scrubs
    // (cmd.frame) and mirrors core state.
    //
    // The per-frame state lives in a SEPARATE ObservableObject so the ≈10/s
    // frame ticks during playback re-render ONLY the TransportBar (which
    // observes `playback`) and NOT the inspector/menus (which observe `engine`).
    // Re-rendering the inspector on every tick was resetting open menus to the
    // top and dropping in-flight button touches during playback.
    let playback = PlaybackState()
    // Lightweight gate the rest of the UI observes to show/hide the transport
    // bar. Flips only when a multi-state object appears/disappears, so it does
    // NOT cause per-frame re-renders of views that observe `engine`.
    @Published var hasTimeline: Bool = false
    // Timeline authoring ("movie studio") mode. UI-level state, mirroring the
    // pattern of sequenceVisible/measureMode: entering it docks the multi-track
    // TimelinePanel + always-visible transport so a movie can be authored from a
    // cold start (before any frames exist). Toggled from the toolbar / menu.
    @Published var timelineMode: Bool = false
    // Camera keyframe frames the user has captured this session (1-based, sorted),
    // used to draw the Timeline's camera track. Manual keyframing only — template
    // builders (buildMovie) author their own mview keyframes and clear this list.
    // Session-scoped: not reconstructed from a reloaded .pse (a Phase-2 concern).
    @Published var cameraKeyframes: [Int] = []
    // Scenes placed AS time-positioned markers on the timeline (drag-and-drop),
    // as opposed to the recall palette. Each is an mview keyframe tagged with a
    // scene (camera flies between scenes, reps cut). One keyframe per frame, so
    // sceneMarkers frames are disjoint from cameraKeyframes. Session-scoped too.
    struct SceneMarker: Identifiable, Equatable {
        let frame: Int
        let name: String
        var id: Int { frame }   // one keyframe per frame → frame is a stable id
    }
    @Published var sceneMarkers: [SceneMarker] = []

    // MARK: Unified timeline track
    //
    // The docked TimelinePanel edits ONE ordered lane of "objects" — camera
    // keyframes and scene markers — joined by transitions (duration + easing).
    // Swift is the source of truth for the ORDER, TIMING and EASING (the things
    // the UI edits); the heavy camera view matrices live in Python
    // (appkit_movie._views) keyed by each camera item's UUID. Every edit
    // recomputes frames from the transition durations and rebuilds the whole
    // core movie via appkit_movie.rebuild. Every change is also staged in
    // appkit_movie, so the lane and its views ride in the .pse; loading one
    // hands the lane back on a TIMELINE: feedback line (#901).
    struct Transition: Equatable {
        var seconds: Double = 2.0    // gap from the previous item to this one
        var linear: Bool = false     // false = smooth (eased) default
    }
    enum StatesMode: String, Equatable { case sweep, loop, lockstep }
    // A "Play models" clip: sweep a model range of one/all multi-state objects.
    struct StatesSpec: Equatable {
        var objects: [String]? = nil          // nil = all multi-state objects
        var mode: StatesMode = .sweep
        var firstModel: Int = 1               // play models firstModel..lastModel
        var lastModel: Int = 0                // 0 = through the object's last model
        var durationSeconds: Double = 4.0
        // When non-nil this clip was authored for a morph object. firstModel/lastModel
        // are logical model indices (1-based); they are converted to absolute PyMOL
        // states at rebuild time using the morph's CURRENT framesPerModel stride so
        // a re-morph with a different stride keeps the clip covering the same models.
        // A regenerate also writes its stride here (adoptingMorphStrides), so the
        // value a session save carries is the one the movie was built with.
        var morphStride: Int? = nil
    }
    struct TimelineItem: Identifiable, Equatable {
        enum Kind: Equatable { case camera; case scene(name: String); case states(StatesSpec) }
        let id: UUID
        var kind: Kind
        var transition: Transition   // transition INTO this item (item[0]'s ignored)
        var pinnedState: Int? = nil  // camera/scene: hold this model (opt out of auto-sweep)
        // Explicit timeline frame. When set, the item sits at this absolute frame
        // (may overlap a states clip) instead of the sequential transition layout —
        // used for camera keyframes dropped at the playhead during a clip.
        var atFrame: Int? = nil
        init(id: UUID = UUID(), kind: Kind, transition: Transition = Transition(),
             pinnedState: Int? = nil, atFrame: Int? = nil) {
            self.id = id; self.kind = kind; self.transition = transition
            self.pinnedState = pinnedState; self.atFrame = atFrame
        }
    }
    @Published var timelineItems: [TimelineItem] = [] {
        didSet { if timelineItems != oldValue { stageTimeline() } }
    }
    // The open session carries a movie no lane describes (an older .pse, or one
    // authored outside the Timeline). The lane shows empty, and the first add
    // would rebuild the movie from that one item, so it waits on
    // `pendingTimelineAdd` until the user agrees to replace the movie (#901).
    @Published var untrackedMovie = false
    @Published var pendingTimelineAdd: (() -> Void)? = nil

    // While the user drags the scrubber, the poll must NOT overwrite
    // currentFrame (classic two-way-binding fight). Set on drag start, cleared
    // shortly after release so the next poll can re-sync.
    var isScrubbing: Bool = false
    private var scrubReleaseWork: DispatchWorkItem?
    private var lastScrubFrame: Int = -1

    // The opaque PyMOL instance pointer
    private(set) var instance: PyMOLHandle?

    private var feedbackTimer: Timer?

    // # of heavy ops queued-but-not-finished; isBusy stays true until it hits 0
    // (so back-to-back heavy ops keep the overlay up instead of flickering).
    private var busyDepth = 0
    // After a heavy rep op flags a deferred build, hold the overlay this many
    // completed render frames (the build happens during them), then clear.
    private var pendingHeavyClearFrames = 0
    // Backstop that clears a stuck overlay if the render loop ever stalls.
    private var busyBackstop: DispatchWorkItem?

    #if os(iOS)
    // iOS session auto-save / resume. iOS purges backgrounded apps to reclaim
    // memory (jetsam), and the whole session lives only in the in-memory core,
    // so without this the user loses their work on the next cold launch. We
    // snapshot a full .pse on background and silently reload it on cold launch.
    // One-shot per process so a warm foreground (memory intact) never re-restores.
    private var didRestoreAutosave = false
    // Set by .onOpenURL: the app was launched to open a specific file, which
    // takes precedence over the autosaved scene (don't merge the old session
    // underneath the opened document).
    var launchOpenRequested = false {
        // A launch-to-open arriving before the engine is up must also drop the
        // snapshot preloaded in init(), or the old scene shows over the new file.
        // It also retires a pending #385 "Start with an empty session?" prompt:
        // the opened file wins, exactly as it does over a normal restore, so
        // "Try Again" can't load the old session underneath it.
        didSet {
            if launchOpenRequested {
                clearRestoreSnapshot(animated: false)
                interruptedRestorePrompt = false
            }
        }
    }
    // A snapshot of the viewport captured alongside the autosave, shown over the
    // viewport while the session reloads on cold launch so the user sees their
    // last scene instead of the empty "open a file" state flashing. Preloaded in
    // init() so it is in place for the very FIRST SwiftUI frame (#480), cleared
    // once the restored scene has actually presented (restoreRenderTick).
    @Published var restoreSnapshot: UIImage?
    // #385: the previous cold-launch restore never finished (killed or crashed
    // mid-restore). ContentView asks "Start with an empty session?" while true.
    @Published var interruptedRestorePrompt = false
    // Frames the restored scene still has to present before the snapshot hands
    // off. nil = no handoff armed (nothing restored yet, or already done).
    private var restoreFramesToPresent: Int?
    // #385: the restore-in-progress flag is set and this process's restore
    // isn't confirmed yet. The heavy rep geometry (surfaces, cartoons) is built
    // on the first rendered frame, not inside `load`, so the flag clears only
    // once a frame has rendered AND the object list has landed
    // (finishRestoreFlagIfReady). Independent of whether a snapshot is shown.
    private var restoreFlagPending = false
    private var restoreFrameRendered = false
    // Backstop that drops a stuck snapshot if the render loop never presents.
    private var restoreBackstop: DispatchWorkItem?
    // The memory-warning observer (cancelMorphsForMemoryWarning).
    private var memoryWarningObserver: NSObjectProtocol?
    #endif

    private init() {
        #if os(iOS)
        preloadRestoreSnapshot()
        // Out-of-memory is uncatchable on iOS: a memory warning cancels the morphs
        // being built (spec §5.6). The engine is the app-lifetime singleton, so
        // the observer is never removed.
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { [weak self] _ in
                self?.cancelMorphsForMemoryWarning()
            }
        #endif
    }

    // MARK: - Lifecycle

    func initialize(resourcePath: String) {
        guard instance == nil else { return }

        instance = PyMOLBridge_New()
        guard let inst = instance else { return }

        // Point the embedded Python's TLS at the bundled CA bundle BEFORE init,
        // so `fetch` (HTTPS to RCSB/PDB) can verify certificates — iOS has no
        // system cert file reachable from the sandbox. Must precede Py init.
        if let ca = Bundle.main.path(forResource: "cacert", ofType: "pem", inDirectory: "data") {
            setenv("SSL_CERT_FILE", ca, 1)
        }

        PyMOLBridge_InitPython(inst, resourcePath)
        PyMOLBridge_Start(inst)

        isReady = true

        // Build banner — lets anyone confirm which binary a device is running (not
        // a cached/stale install). Generated from the bundle's version + build
        // number, never hand-maintained (issue #377). Shows at the top of the log.
        DispatchQueue.main.async { [weak self] in
            self?.feedbackLog.append(AppBuildInfo.consoleBanner)
        }

        // `fetch` downloads into fetch_path. Use the temp directory: it's always
        // writable, is the app's own (container) tmp under the sandbox, and is NOT
        // TCC-protected — so fetching never triggers the macOS "access your
        // Documents folder" prompt. Fetched structures are transient cache, not
        // user documents, so a temp location is the right home for them.
        let tmp = NSTemporaryDirectory()
        runPython("from pymol import cmd as _c; _c.set('fetch_path', '\(tmp)')")

        // A scripted launch (#671) skips the launch theme's render toggles and
        // its forced outline-off (ContentView.applyPersistedTheme), so the
        // script owns that state. Force the outline default here instead,
        // BEFORE the script runs, so a script that sets metal_outline (directly
        // or through run / @file) wins and one that does not still starts off.
        if isScriptedLaunch {
            runCommand("set metal_outline, 0")
        }

        // Test affordance (no-op unless env var set): auto-load a bundled
        // structure so a screenshot has content without UI typing.
        if let f = ProcessInfo.processInfo.environment["PYMOL_AUTOLOAD"] {
            let name = (f as NSString).deletingPathExtension
            let ext = (f as NSString).pathExtension
            if let path = Bundle.main.path(forResource: name, ofType: ext) {
                runCommand("load \(path), mol")
                runCommand("hide everything")
                runCommand("show cartoon")
                runCommand("orient")
            }
        }

        // Test affordance: run arbitrary ;-separated PyMOL commands (parity testing).
        if let c = ProcessInfo.processInfo.environment["PYMOL_AUTOCMD"] {
            for one in c.split(separator: ";") {
                runCommand(one.trimmingCharacters(in: .whitespaces))
            }
        }

        // Blank-on-launch guard: the on-demand draw gate can leave the very first
        // frame — where deferred rep geometry (cartoon/surface) is still being
        // built — unshown, so the scene stays blank until the user interacts
        // (loading a second object or orbiting "fixed" it). One forced frame builds
        // the geometry; the follow-up forced frames actually paint it. Cheap
        // (a handful of extra frames at startup) and harmless once rendered.
        for delay in [0.15, 0.35, 0.6, 1.0, 1.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.requestViewportRedraw()
            }
        }

        // Test affordance: open the sequence viewer panel at launch so its layout
        // (incl. alignment gap columns) can be screenshotted. PYMOL_AUTOSEQ=1.
        if ProcessInfo.processInfo.environment["PYMOL_AUTOSEQ"] != nil {
            DispatchQueue.main.async { [weak self] in
                self?.sequenceVisible = true
                self?.fetchSequences()
            }
        }

        // Test affordance: enter Timeline mode at launch so the docked movie-studio
        // layout can be screenshotted (the mode toggle is otherwise UI-only).
        // PYMOL_AUTOTIMELINE=1.
        if ProcessInfo.processInfo.environment["PYMOL_AUTOTIMELINE"] != nil {
            DispatchQueue.main.async { [weak self] in self?.timelineMode = true }
        }

        // Test affordance: build the unified lane at launch so it can be
        // screenshotted. PYMOL_AUTOAPPEND is a comma list of:
        //   roll | rock  → appendCameraTemplate (4 camera items)
        //   scenes       → appendScenesTemplate (a scene item per saved scene)
        //   cam          → captureCameraItem (one camera keyframe of the view)
        // (waits for AUTOCMD scenes to load first).
        if let seq = ProcessInfo.processInfo.environment["PYMOL_AUTOAPPEND"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self = self else { return }
                self.timelineMode = true
                for raw in seq.split(separator: ",") {
                    switch String(raw).trimmingCharacters(in: .whitespaces) {
                    case "roll":   self.appendCameraTemplate(kind: "roll", duration: 8, axis: "y", angle: 30)
                    case "rock":   self.appendCameraTemplate(kind: "rock", duration: 8, axis: "y", angle: 30)
                    case "scenes": self.appendScenesTemplate(secondsPerScene: 3)
                    case "cam":    self.captureCameraItem()
                    case "states": self.appendStatesClip(objects: nil, mode: .sweep, seconds: 8)
                    default: break
                    }
                }
            }
        }

        // Test affordance: after the app is idle/rendering (3s), simulate a long
        // heavy op so the "Calculating…" overlay can be screenshotted in a
        // real-usage-like state (init-time AUTOCMD can't — its asyncAfter hop
        // elapses before the first render). Just blocks the main thread; no core.
        if ProcessInfo.processInfo.environment["PYMOL_AUTOHEAVY"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.runHeavy("Calculating surface…") { Thread.sleep(forTimeInterval: 5.0) }
            }
        }
        // Test affordance: after the app is interactive (3s), issue a REAL
        // `show surface, <arg>` through the normal heavy path so the deferred
        // build + overlay can be verified end-to-end. PYMOL_AUTOSURF=<selection>.
        if let sel = ProcessInfo.processInfo.environment["PYMOL_AUTOSURF"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.runCommand("show surface, \(sel)")
            }
        }

        // Test affordance: pick at an NDC point ("x,y") using the real viewport
        // aspect, and record the selection size for verification.
        if let s = ProcessInfo.processInfo.environment["PYMOL_AUTOPICK"] {
            let parts = s.split(separator: ",").compactMap { Float($0) }
            if parts.count == 2 {
                // Delay so the AUTOCMD load/orient has actually been applied and
                // a frame has rendered (the view must be live for projection).
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    self?.runPython(
                        "from pymol import cmd as _c\n"
                        + "from pymol.metal_pick import pick_at as _pa\n"
                        + "_vp = _c.get_viewport()\n"
                        + "_asp = (_vp[0] / float(_vp[1])) if (_vp and _vp[1]) else 1.0\n"
                        + "_pa(\(parts[0]), \(parts[1]), _asp)"
                    )
                }
            }
        }

        // Test affordance: rotate the camera (confirms view changes render).
        if let t = ProcessInfo.processInfo.environment["PYMOL_AUTOTURN"], let deg = Float(t) {
            runCommand("turn y, \(deg)")
        }

        // Test affordance: simulate a left-drag through PyMOL_Button/Drag to
        // verify the C input path drives rotation (isolates GUI event wiring
        // from the button/drag camera path). Format: "cx,cy" backing px.
        if let d = ProcessInfo.processInfo.environment["PYMOL_AUTODRAG"] {
            let parts = d.split(separator: ",").compactMap { Int32($0) }
            if parts.count == 2 {
                let cx = parts[0], cy = parts[1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self = self else { return }
                    self.button(PYMOL_BUTTON_LEFT, state: PYMOL_BUTTON_DOWN, x: cx, y: cy, modifiers: 0)
                    for i in 1...30 {
                        self.drag(x: cx + Int32(i) * 6, y: cy, modifiers: 0)
                    }
                    self.button(PYMOL_BUTTON_LEFT, state: PYMOL_BUTTON_UP, x: cx + 180, y: cy, modifiers: 0)
                    NSLog("PYMOL_AUTODRAG: simulated left-drag from (\(cx),\(cy)) +180px")
                }
            }
        }

        // Test affordance: simulate a MIDDLE-drag through PyMOL_Button/Drag —
        // the exact button/drag calls the trackpad two-finger pan gesture makes
        // — to verify middle-drag maps to in-plane TRANSLATE. Format: "cx,cy".
        if let d = ProcessInfo.processInfo.environment["PYMOL_AUTOPAN"] {
            let parts = d.split(separator: ",").compactMap { Int32($0) }
            if parts.count == 2 {
                let cx = parts[0], cy = parts[1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self = self else { return }
                    self.button(PYMOL_BUTTON_MIDDLE, state: PYMOL_BUTTON_DOWN, x: cx, y: cy, modifiers: 0)
                    for i in 1...30 {
                        self.drag(x: cx + Int32(i) * 6, y: cy, modifiers: 0)
                    }
                    self.button(PYMOL_BUTTON_MIDDLE, state: PYMOL_BUTTON_UP, x: cx + 180, y: cy, modifiers: 0)
                    NSLog("PYMOL_AUTOPAN: simulated middle-drag from (\(cx),\(cy)) +180px")
                }
            }
        }

        // Test affordance: simulate a Shift+RIGHT vertical drag — the exact calls
        // the Shift+two-finger trackpad gesture makes — to verify it CLIPS (moves
        // the slab through the scene). Format: "cx,cy". Fires at t+4s (after
        // config_mouse settles, so Right+Shift maps to 'clip').
        if let d = ProcessInfo.processInfo.environment["PYMOL_AUTOCLIP"] {
            let parts = d.split(separator: ",").compactMap { Int32($0) }
            if parts.count == 2 {
                let cx = parts[0], cy = parts[1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                    guard let self = self else { return }
                    let s = PYMOL_MOD_SHIFT
                    self.button(PYMOL_BUTTON_RIGHT, state: PYMOL_BUTTON_DOWN, x: cx, y: cy, modifiers: s)
                    for i in 1...30 {
                        self.drag(x: cx, y: cy + Int32(i) * 6, modifiers: s)
                    }
                    self.button(PYMOL_BUTTON_RIGHT, state: PYMOL_BUTTON_UP, x: cx, y: cy + 180, modifiers: s)
                    NSLog("PYMOL_AUTOCLIP: simulated Shift+right-drag from (\(cx),\(cy)) +180px up")
                }
            }
        }

        // Test affordance: exercise the pinch zoom path (engine.zoomBy) — the
        // exact call the pinch gesture makes — to verify it ZOOMS (not slabs).
        // Format: "frac[,reps]" (frac>0 zooms in). Fires at t+4s so PyMOL's
        // config_mouse has settled (irrelevant to zoomBy, but keeps it stable).
        if let z = ProcessInfo.processInfo.environment["PYMOL_AUTOZOOM"] {
            let parts = z.split(separator: ",")
            let frac = Float(parts.first ?? "0.1") ?? 0.1
            let reps = parts.count >= 2 ? (Int(parts[1]) ?? 8) : 8
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                guard let self = self else { return }
                for _ in 0..<reps { self.zoomBy(frac) }
                NSLog("PYMOL_AUTOZOOM: zoomBy(\(frac)) x\(reps)")
            }
        }

        // Material table for the Inspector dropdowns (#490). The table is
        // static in layer1/Material.cpp, so this is a one-shot rather than a
        // poll, and compiling a copy into Swift would let the two drift and
        // offer looks this build cannot draw.
        //
        // Issued synchronously, not on a timer. The Python layer is
        // demonstrably up by here -- initialize() already made a synchronous
        // runPython call above -- so a deferral was a guess with nothing behind
        // it, and if the guess were ever wrong the single shot would be lost
        // and every Material row would sit dead and reading "default" for the
        // whole session. requestMaterialsIfNeeded() also re-asks from the
        // object poll while the table is still empty, so a lost line costs one
        // tick rather than the session.
        requestMaterialsIfNeeded()

        // Test affordance: seed the inspector's expanded object cards so the
        // expanded representation grid can be screenshotted without a click.
        // Format: comma-separated object names.
        if let ex = ProcessInfo.processInfo.environment["PYMOL_AUTOEXPAND"] {
            let names = ex.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.expandedDetail = names.first(where: { !$0.isEmpty })
            }
        }

        // Test affordance: after a few frames render, capture the Metal
        // framebuffer to a PNG (ray=0 => the rendered image, not CPU raytrace).
        if let p = ProcessInfo.processInfo.environment["PYMOL_AUTOPNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.runCommand("png \(p), ray=0")
            }
        }

        // Test affordance: exercise the Export menu's GPU hi-res render path with
        // an explicit ray-traced flag — the exact call Save Image / Copy make.
        // Format: "path,W,H[,rt]" (rt: -1 WYSIWYG default, 0 off, 1 force on).
        //
        // Determinism (GitHub issue #19): the exported background must reflect the
        // caller's requested bg_rgb on every run. Three things set the background
        // at launch — PYMOL_AUTOCMD (synchronous, at init), the persisted theme
        // (applied from ContentView.onAppear), and PYMOL_AUTOTHEME (at +2.5s) —
        // so a fixed-delay export raced them and captured navy/cream/peach
        // depending on ordering. We therefore (1) fire AFTER the theme paths have
        // settled and (2) re-assert PYMOL_AUTOCMD synchronously on the same
        // main-thread turn as the (synchronous) render, so the caller's explicit
        // settings — bg_color included — are authoritative at scene-clear time.
        if let e = ProcessInfo.processInfo.environment["PYMOL_AUTOEXPORT"] {
            let parts = e.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count >= 3, let w = Int(parts[1]), let h = Int(parts[2]) {
                let rt = parts.count >= 4 ? (Int(parts[3]) ?? -1) : -1
                let autoCmd = ProcessInfo.processInfo.environment["PYMOL_AUTOCMD"]
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                    guard let self = self else { return }
                    // Re-assert the caller's explicit state last, so neither the
                    // persisted theme nor PYMOL_AUTOTHEME can clobber the requested
                    // background between init and this render. Use runCommandCore
                    // (NOT runCommand): runCommand routes heavy ops like `show
                    // surface` to runHeavy, which defers them ~50ms off this turn,
                    // so the synchronous render below would race the surface build
                    // and export with the surface rep still unflagged/unbuilt — the
                    // exported PNG then drops the surface (issue #22). runCommandCore
                    // flags the reps synchronously here, so the offscreen render's
                    // SceneUpdate builds them before the capture.
                    if let c = autoCmd {
                        for one in c.split(separator: ";") {
                            self.runCommandCore(one.trimmingCharacters(in: .whitespaces))
                        }
                    }
                    self.renderHiResPNG(parts[0], width: w, height: h, rayTraced: rt)
                    NSLog("PYMOL_AUTOEXPORT: \(parts[0]) \(w)x\(h) rt=\(rt)")
                }
            }
        }

        #if os(iOS)
        // Cold-launch resume: reload the session iOS purged when the app was
        // backgrounded. Skipped when a test affordance scripts the scene
        // (PYMOL_AUTOLOAD/PYMOL_AUTOCMD imply deterministic screenshot content)
        // and when launched to open a specific file (handled by .onOpenURL) —
        // both checked inside (autosaveRestoreAction).
        restoreAutosaveIfAvailable()
        #endif

        // Poll feedback every 100ms
        feedbackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.pollFeedback()
            self.drainMCPMainQueue()
            self.pollObjects()
            #if os(iOS)
            // The restore handoff may be waiting only on the object list, which
            // pollFeedback just parsed.
            self.finishRestoreHandoffIfReady()
            self.finishRestoreFlagIfReady()
            #endif
            // While the core is advancing frames, mirror the frame counter at
            // the full 100ms tick so the scrubber tracks playback smoothly.
            // When idle, the cheaper 500ms pollObjects() discovery suffices.
            if self.playback.isPlaying { self.pollPlayback() }
        }
    }

    // Ask the core for the current frame / length / play state. Cheap (a few
    // cmd gets); the PLAYBACK: line is read on the next pollFeedback tick.
    private func pollPlayback() {
        runPythonQuiet("from pymol import appkit_movie as _am\n_am.poll()")
    }

    func shutdown() {
        feedbackTimer?.invalidate()
        feedbackTimer = nil
        if let inst = instance {
            PyMOLBridge_Free(inst)
        }
        instance = nil
        isReady = false
    }

    #if os(iOS)
    // MARK: - Session auto-save / resume (iOS)

    private static let autosaveDefaultsKey = "raymol.autosave.present"

    // Persistent home for the rolling autosave. A subfolder of Library survives
    // across launches (unlike tmp, which iOS may purge) and isn't surfaced in
    // the Files app. The directory name is intentionally space-free: the path is
    // passed through PyMOL's `load`/`save` command parser, and the conventional
    // "Application Support" location's space risks argument-splitting ambiguity.
    // Created on first access.
    private var autosaveURL: URL? {
        guard let dir = FileManager.default.urls(
            for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let appDir = dir.appendingPathComponent("RayMolState", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: appDir, withIntermediateDirectories: true)
        return appDir.appendingPathComponent("autosave.pse")
    }

    // Viewport snapshot saved next to the .pse, shown during the cold-launch
    // reload so the empty state never flashes.
    private var autosaveImageURL: URL? {
        autosaveURL?.deletingLastPathComponent().appendingPathComponent("autosave.png")
    }

    private func clearAutosave() {
        if let url = autosaveURL { try? FileManager.default.removeItem(at: url) }
        if let img = autosaveImageURL { try? FileManager.default.removeItem(at: img) }
        UserDefaults.standard.set(false, forKey: Self.autosaveDefaultsKey)
        Self.clearRestoreInProgress(in: .standard)
    }

    /// Full reset for the iOS "Clear session" action. clearSession() wipes the
    /// scene + selections + camera and resets every setting to defaults (then
    /// re-applies the theme); we ALSO delete the autosave here so a force-quit
    /// immediately after the reset can't restore the cleared (or bad) state on
    /// the next launch — the autosave otherwise only clears on a later
    /// background-with-empty-scene cycle. This is the iOS escape hatch from a
    /// persisted bad state (e.g. a stuck filmic tone-map).
    func clearSessionAndAutosave() {
        clearSession()
        clearAutosave()
    }

    /// Snapshot the full session to the autosave .pse. Called when the app is
    /// backgrounded (scenePhase → .background), the point at which iOS may
    /// subsequently terminate the process. An empty scene clears any prior
    /// autosave so the user isn't resurrected into a scene they deliberately
    /// cleared. The save runs synchronously on the main thread because the
    /// embedded core's GIL model is not safe off-main (see runHeavy), and is
    /// wrapped in a background-task assertion so a large session finishes
    /// writing within iOS's background grace window.
    /// - Parameter keepingNotes: pass true when the Analysis Notes store holds
    ///   content. An object-less scene is normally cleared, but notes live only
    ///   inside the .pse on iOS (the store's own recovery file is per-process),
    ///   so clearing here would silently destroy a note written before any
    ///   structure was loaded.
    func autosaveSession(keepingNotes: Bool = false) {
        guard isReady, let url = autosaveURL else { return }
        // #385: while the prompt is up and nothing new was loaded, there is
        // nothing to save; the autosave on disk is the session awaiting an answer.
        if interruptedRestorePrompt && objects.isEmpty { return }
        guard !objects.isEmpty || keepingNotes else {
            // #385: never delete an autosave whose restore is unresolved. The
            // scene can be empty only because that restore is held back behind
            // the prompt, still loading, or was replaced by a file open that
            // failed. The flag is cleared by Start Empty, a confirmed restore,
            // or a fresh save below.
            if !Self.restoreWasInterrupted(in: .standard) { clearAutosave() }
            return
        }

        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "RayMolAutosave")
        defer { if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) } }

        let modifiedBefore = Self.modificationDate(of: url)
        runPython("from pymol import cmd as _c; _c.save(r'''\(url.path)''')")
        let saved = FileManager.default.fileExists(atPath: url.path)
        UserDefaults.standard.set(saved, forKey: Self.autosaveDefaultsKey)
        // #385: only a save that actually rewrote the file replaces the session
        // whose restore was interrupted. A failed save leaves the old (possibly
        // oversized) file in place, so its flag must stay set.
        if saved, Self.modificationDate(of: url) != modifiedBefore {
            Self.clearRestoreInProgress(in: .standard)
            interruptedRestorePrompt = false
        }
        // The viewport snapshot is captured separately on `.inactive` (see
        // captureRestoreSnapshot) — iOS forbids GPU/Metal work once the app is
        // already in `.background`, so it must be grabbed while still foreground.
    }

    /// Capture a snapshot of the current viewport for the cold-launch restore
    /// overlay. Must run while the app is still foreground (scenePhase
    /// `.inactive`, just before `.background`): iOS blocks Metal command-buffer
    /// submission in the background, so capturing there yields nothing. Cheap
    /// and idempotent; skipped for an empty scene.
    func captureRestoreSnapshot() {
        guard isReady, !objects.isEmpty, let img = autosaveImageURL else { return }
        // Offscreen render (NOT capturePNG): the live drawable is already gone by
        // the time scenePhase hits .inactive, so reading it yields nothing.
        // renderHiResPNG builds its own offscreen target — and .inactive is still
        // foreground, so the GPU submit is permitted (it isn't in .background).
        // Rendered at the VIEWPORT's aspect (half its drawable size), not the
        // screen's: the placeholder stands in for the viewport, and a
        // screen-aspect render of a letterboxed viewport is a ~2× crop of the
        // scene once scaled to fill it (#480). Half resolution keeps the one-off
        // render cheap. Falls back to the screen only before the first reshape.
        var sz = viewportPixelSize
        if sz.width < 2 || sz.height < 2 {
            let scale = UIScreen.main.scale
            sz = CGSize(width: UIScreen.main.bounds.width * scale,
                        height: UIScreen.main.bounds.height * scale)
        }
        let w = max(Int(sz.width / 2), 1)
        let h = max(Int(sz.height / 2), 1)
        renderHiResPNG(img.path, width: w, height: h, rayTraced: 0)
    }

    /// What this launch will do with the autosaved session (#385): resume it,
    /// ask whether to start empty (after an interrupted restore), or skip it.
    private var autosaveRestoreAction: AutosaveRestoreAction {
        let present = UserDefaults.standard.bool(forKey: Self.autosaveDefaultsKey)
            && autosaveURL.map { FileManager.default.fileExists(atPath: $0.path) } == true
        return Self.autosaveRestoreAction(
            scripted: isScriptedLaunch, openRequested: launchOpenRequested,
            autosavePresent: present,
            previousRestoreInterrupted: Self.restoreWasInterrupted(in: .standard))
    }

    /// Put the last-scene snapshot in place BEFORE the first SwiftUI body
    /// evaluation (#480). The engine is the App's @StateObject, so it exists
    /// before ContentView renders: with the snapshot already set, the very first
    /// frame shows the previous scene instead of the empty "open a file" CTA —
    /// which the synchronous restore in initialize() would otherwise freeze on
    /// screen, half laid out, for the whole .pse load. Cheap (one PNG decode).
    private func preloadRestoreSnapshot() {
        guard autosaveRestoreAction == .restore else { return }
        loadRestoreSnapshotImage()
    }

    /// Show the saved viewport snapshot (no-op if already shown or missing).
    private func loadRestoreSnapshotImage() {
        guard restoreSnapshot == nil, let img = autosaveImageURL,
              let data = try? Data(contentsOf: img),
              let snap = UIImage(data: data) else { return }
        restoreSnapshot = snap
    }

    /// Reload the autosaved session on cold launch. One-shot per process, and
    /// suppressed when the launch is opening a specific file. Routing through
    /// runCommand("load …pse") reuses handleSessionViewport, which restores the
    /// saved camera and letterbox aspect; refreshAfterRestore republishes the
    /// panels. The .pse carries its own scene settings (bg_color, metal_*), so
    /// we deliberately do NOT re-assert the active theme here — that would
    /// override the saved scene and the goal is to resume it exactly. Loading
    /// into the empty cold-launch scene reproduces the prior session exactly.
    /// If the previous restore was interrupted (watchdog kill / crash), #385
    /// prompts the user rather than retrying blindly.
    func restoreAutosaveIfAvailable() {
        guard isReady, !didRestoreAutosave else { return }
        switch autosaveRestoreAction {
        case .skip:
            // Nothing to resume (or a file open / scripted launch won): drop any
            // preloaded snapshot so the empty state / opened document shows.
            clearRestoreSnapshot(animated: false)
        case .askStartEmpty:
            // #385: the last restore never finished. Don't retry it blindly
            // (that bricked the app); let the user choose.
            clearRestoreSnapshot(animated: false)
            interruptedRestorePrompt = true
        case .restore:
            performAutosaveRestore()
        }
    }

    /// #385 "Start Empty": discard the autosave that failed to restore (this also
    /// clears the in-progress flag), leaving the empty cold-launch scene.
    func startEmptyAfterInterruptedRestore() {
        interruptedRestorePrompt = false
        clearAutosave()
    }

    /// #385 "Try Again": run the restore once more. Its in-progress flag is set
    /// again, so another kill brings the prompt back. Deferred one short hop so
    /// the alert dismissal and the snapshot commit before the blocking load.
    func retryInterruptedRestore() {
        interruptedRestorePrompt = false
        guard !didRestoreAutosave, !launchOpenRequested else { return }
        loadRestoreSnapshotImage()
        // runHeavy paints the busy overlay before the blocking load and holds
        // it through the geometry-build frames, so a large session doesn't
        // look hung. Re-check at run time: a file open (onOpenURL) may have
        // landed during the hop, and the old session must not load under it.
        runHeavy("Restoring session…") { [weak self] in
            guard let self, !self.didRestoreAutosave, !self.launchOpenRequested else { return }
            self.performAutosaveRestore()
        }
    }

    private func performAutosaveRestore() {
        guard let url = autosaveURL else { return }
        didRestoreAutosave = true
        loadRestoreSnapshotImage()
        // #385: set before the blocking load; cleared only once the restored
        // scene has presented its first frames (restoreRenderTick), since the
        // rep geometry is built there. A kill anywhere in between leaves the
        // flag set, and the next launch asks instead of retrying blindly.
        Self.markRestoreInProgress(in: .standard)
        runCommand("load \(url.path)")
        refreshAfterRestore()
        restoreFrameRendered = false
        restoreFlagPending = true
        // Hand the snapshot off once the restored scene has actually presented
        // (restoreRenderTick) AND the object list has landed (so the empty-state
        // CTA can't flash in between) — not after a fixed delay, which either
        // cut the snapshot before the first frame or held it over a live scene.
        if restoreSnapshot != nil {
            restoreFramesToPresent = 2   // the first frame builds the rep geometry
            let bs = DispatchWorkItem { [weak self] in self?.clearRestoreSnapshot(animated: true) }
            restoreBackstop = bs
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: bs)
        }
    }

    /// Called once per PRESENTED Metal frame (from heavyRenderTick). Counts the
    /// restored scene's presented frames down; the handoff itself waits for the
    /// object list too (finishRestoreHandoffIfReady, also polled by the timer).
    private func restoreRenderTick() {
        guard let left = restoreFramesToPresent, left > 0 else { return }
        restoreFramesToPresent = left - 1
        finishRestoreHandoffIfReady()
    }

    /// #385: clear the restore-in-progress flag once the restored scene has
    /// rendered a frame (the geometry build survived) and its objects landed.
    /// Called per rendered frame and from the 100 ms feedback timer.
    private func finishRestoreFlagIfReady() {
        guard restoreFlagPending,
              Self.restoreConfirmed(frameRendered: restoreFrameRendered,
                                    hasObjects: !objects.isEmpty) else { return }
        restoreFlagPending = false
        Self.clearRestoreInProgress(in: .standard)
    }

    private func finishRestoreHandoffIfReady() {
        guard restoreFramesToPresent == 0, !objects.isEmpty else { return }
        clearRestoreSnapshot(animated: true)
    }

    /// Drop the restore snapshot; ContentView's `.transition(.opacity)` fades it
    /// when the change is animated.
    private func clearRestoreSnapshot(animated: Bool) {
        restoreBackstop?.cancel(); restoreBackstop = nil
        restoreFramesToPresent = nil
        guard restoreSnapshot != nil else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.35)) { restoreSnapshot = nil }
        } else {
            restoreSnapshot = nil
        }
    }
    #endif

    // MARK: - Commands

    /// Toggle an object/selection's enabled state with an OPTIMISTIC UI update.
    /// Flips the matching `objects[idx].isEnabled` immediately on the main thread
    /// (ObjectEntry.isEnabled is a var → the checkbox re-renders this frame, no
    /// waiting on the ~500ms pollObjects round-trip), THEN issues the actual
    /// enable/disable command. The pollObjects/parseObjectPanelFeedback equality
    /// guard reconciles the array later; since we already set the value the poll
    /// will report, the reconcile is a no-op and there is no flicker.
    func setObjectEnabled(_ name: String, _ enabled: Bool) {
        // UI mutation must happen on the main thread (drives @Published).
        if Thread.isMainThread {
            applyEnabledOptimistically(name, enabled)
        } else {
            DispatchQueue.main.async { self.applyEnabledOptimistically(name, enabled) }
        }
        // Guarded like the Inspector's builders (#531): the visibility
        // checkbox is the most-used of them.
        runCommand(enabled ? "enable \(name)" : "disable \(name)", naming: name)
        // The sequence panel only lists ENABLED objects (issue #380), so a toggle
        // changes its rows. SequencePanel does re-fetch on `objects` change, but
        // that fires from SwiftUI's next update pass — after the optimistic flip
        // above and with no guarantee it lands after the enable/disable reaches
        // the core. Republish here, right after the command, so the strip is
        // built from the new visibility instead of racing it.
        if sequenceVisible { fetchSequences() }
    }

    /// Flip `name` and, when it is a group, its whole subtree.
    ///
    /// PyMOL cascades enable/disable down a group already, but the panel would not
    /// see that for up to a poll interval (~500ms), so a group tap would leave its
    /// members' checkboxes visibly stale and any tri-state parent wrong. Mirroring
    /// the cascade locally keeps the tree self-consistent until the poll confirms.
    private func applyEnabledOptimistically(_ name: String, _ enabled: Bool) {
        var targets: Set<String> = [name]
        // Walk down by parent links; cheap (the list is tens of entries) and the
        // seen-set makes a corrupt parent map terminate rather than spin.
        var frontier: Set<String> = [name]
        while !frontier.isEmpty {
            let children = objects.filter { $0.parent.map { frontier.contains($0) } ?? false }
                                  .map { $0.name }
                                  .filter { !targets.contains($0) }
            if children.isEmpty { break }
            targets.formUnion(children)
            frontier = Set(children)
        }
        for idx in objects.indices where targets.contains(objects[idx].name) {
            objects[idx].isEnabled = enabled
        }
    }

#if DEBUG
    /// Test seam: observes every console command `runCommand` is asked to run
    /// (the Lights bar's buttons go through it). Placed before the isReady guard,
    /// like ``pythonTap``. Compiled out of Release.
    var commandTap: ((String) -> Void)? = nil
#endif

    func runCommand(_ command: String) {
#if DEBUG
        commandTap?(command)
#endif
        guard isReady else { return }
        // A plain `png <file>` (ray=0) wants the RENDERED frame, but PyMOL's
        // ScenePNG reads a GL framebuffer we don't have → it writes nothing.
        // Capture the Metal render ourselves instead. `ray=1` still uses the
        // (working) core CPU ray-trace path.
        if maybeCaptureRenderedPNG(command) { return }
        // Known long ops (surface build, in-place ray-trace, quality bumps) run
        // off-main so the "Calculating…" overlay can render + animate. The
        // overlay's blocking scrim prevents the user from issuing an interleaved
        // command mid-op, so selectively backgrounding these stays correctly
        // ordered. Light/interactive commands stay synchronous (snappy).
        if let label = heavyLabel(for: command) {
            runHeavy(label) { [weak self] in self?.runCommandCore(command) }
        } else {
            runCommandCore(command)
        }
    }

    /// Snapshot the complete PyMOL camera state for a note bookmark.
    func captureView() -> [Float]? {
        guard isReady, let instance else { return nil }
        var view = [Float](repeating: 0, count: 25)
        let captured = view.withUnsafeMutableBufferPointer { buffer in
            PyMOLBridge_GetView(instance, buffer.baseAddress, Int32(buffer.count))
        }
        return captured == 1 ? view : nil
    }

    /// Fly back to a camera state previously captured by `captureView()`.
    func restoreView(_ view: [Float], animate: Float = 0.45) {
        guard isReady, let instance, view.count == 25 else { return }
        let restored = view.withUnsafeBufferPointer { buffer in
            PyMOLBridge_SetView(instance, buffer.baseAddress, Int32(buffer.count), animate)
        }
        if restored == 1 { requestViewportRedraw() }
    }

    /// Roll the camera `degrees` about the view's z axis, exactly as
    /// `cmd.turn('z', degrees)` (same API lock, same modal-draw refusal) but
    /// with no Python source run (#719): the two-finger twist calls this on
    /// every tick. The core marks the scene dirty, so the display link
    /// redraws without a request.
    func turnZ(_ degrees: Float) {
        // A zero tick (fingers moving without twisting) changes nothing, so
        // it takes no lock and leaves no redraw.
        guard isReady, degrees.isFinite, degrees != 0, let instance else { return }
        _ = PyMOLBridge_TurnZ(instance, degrees)
    }

    // Synchronous command body, always on the main thread (light commands
    // directly, heavy ones from runHeavy's main-queue hop): it calls only direct
    // bridge/runPython helpers, never runCommand, so it can't re-enter the
    // heavy-dispatch path.
    private func runCommandCore(_ command: String) {
        // A command that replaces the whole session (a full .pse load from File >
        // Open, drag-drop, Open With or the console, or reinitialize: the commands
        // Lights mode ends on) stops every per-object player BEFORE it runs. A
        // timer tick after it would send `set state` to the restored object of the
        // same name and pin it there (blank past its last state). Loads that never
        // pass through here (MCP, Python `cmd.load`) are caught at TIMELINE:ready.
        if !playingObjects.isEmpty, Self.endsLightsMode(command: command) {
            stopAllObjectStates()
        }
        PyMOLBridge_RunCommand(command)
        noteCommandForLightsMode(command)
        handleSessionViewport(for: command)
        maybeWidenClipForSurface(for: command)
        // A per-object `set state, N, obj` (and the related all_states / unset
        // controls) changes which model renders, but once a movie exists the
        // redisplay flag can be consumed before the viewport's on-demand gate
        // checks it — leaving the viewer frozen while the state counter advances
        // (issue #132). Force one repaint so the new state shows.
        let l = command.lowercased()
        if l.hasPrefix("set state") || l.hasPrefix("set_state")
            || l.hasPrefix("set all_states") || l.hasPrefix("unset state")
            || l.hasPrefix("unset all_states") {
            requestViewportRedraw()
        }
    }

    // Classify a command as a known long (>~2s) operation that deserves the
    // "Calculating…" overlay. Only fire-and-forget ops (no synchronous return
    // value the caller reads) are listed — export/PNG paths drive the busy flag
    // through their own runHeavy completion. nil = light/interactive.
    private func heavyLabel(for command: String) -> String? {
        let l = command.lowercased()
        if l.hasPrefix("ray ") || l == "ray" { return "Ray tracing…" }
        if l.contains("show surface") || l.contains("as surface") { return "Calculating surface…" }
        if l.contains("show mesh") || l.contains("as mesh") { return "Calculating mesh…" }
        if l.contains("show dots") || l.contains("as dots") { return "Calculating dots…" }
        if l.contains("set surface_quality") || l.contains("set solvent_radius")
            || l.contains("set surface_carve") { return "Recomputing surface…" }
        return nil
    }

    // MARK: - Busy overlay (heavy-op dispatch)

    // Run a heavy op while showing the "Calculating…" overlay. The embedded
    // core's GIL model (PAutoBlock) is NOT safe to call off the main thread —
    // an unregistered background thread corrupts the interpreter state — so the
    // op stays on the main thread. We paint the overlay first (set isBusy, then
    // defer the op one runloop hop so SwiftUI commits the overlay before the
    // op blocks), so the card is visible for the duration of the operation.
    func runHeavy(_ label: String, _ work: @escaping () -> Void) {
        busyLabel = label
        busyDepth += 1
        isBusy = true
        // 50ms hop guarantees SwiftUI commits the overlay frame BEFORE the
        // (main-thread-blocking) op starts — a bare async can run before the
        // render commit, leaving the overlay unpainted until after the block.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            work()
            guard let self else { return }
            self.busyDepth = max(0, self.busyDepth - 1)
            if self.busyDepth == 0 {
                // `show surface`/`mesh`/`dots` (and surface-quality changes) only
                // FLAG the rep here — PyMOL builds the actual mesh lazily on the
                // next Metal frame, which is the slow part. So don't clear the
                // overlay now (it would only flash); hold it until the build
                // frame(s) complete (heavyRenderTick, called after each render).
                // Synchronous ops (ray/export) already finished inside work(), so
                // the 2 frames just clear promptly. Backstop guards a stuck overlay
                // if the render loop ever stalls.
                self.pendingHeavyClearFrames = 2
                self.busyBackstop?.cancel()
                let bs = DispatchWorkItem { [weak self] in
                    self?.pendingHeavyClearFrames = 0
                    self?.isBusy = false
                }
                self.busyBackstop = bs
                DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: bs)
            }
        }
    }

    // Called once per completed Metal frame (from MetalViewport.draw, main thread).
    // Clears the "Calculating…" overlay after the render frame that actually built
    // the deferred rep geometry, so the overlay spans the real build work.
    // `presented` is false when the frame rendered but no drawable was
    // available, so nothing reached the screen; the restore handoff must not
    // count those (the snapshot would clear over a still-blank viewport).
    func heavyRenderTick(presented: Bool = true) {
        #if os(iOS)
        if presented { restoreRenderTick() }
        // #385: any rendered frame (presented or not) has built the restored
        // scene's geometry. The first tick after the load always renders: the
        // load leaves the scene dirty, so it can't be a RenderGate .skip.
        if restoreFlagPending {
            restoreFrameRendered = true
            finishRestoreFlagIfReady()
        }
        #endif
        guard pendingHeavyClearFrames > 0 else { return }
        pendingHeavyClearFrames -= 1
        if pendingHeavyClearFrames == 0 {
            busyBackstop?.cancel(); busyBackstop = nil
            isBusy = false
        }
    }

    // Whole-structure view fits (orient/reset, load/fetch auto_zoom) + showing a
    // surface/mesh/dots set an atom-fit slab; those reps add a ~solvent_radius
    // shell beyond the atoms, so the near plane slices the surface front (exposing
    // the interior). After such a command, re-fit the view with a buffer so the
    // whole surface stays visible (runs synchronously after the command — cmd.do
    // is blocking). .pse loads restore their own exact view → excluded. Bare zoom
    // / center are user-directed framing → not overridden.
    private func maybeWidenClipForSurface(for command: String) {
        let l = command.lowercased()
        if l.contains(".pse") { return }
        let triggers = ["orient", "reset", "load ", "fetch ",
                        "show surface", "show mesh", "show dots"]
        guard triggers.contains(where: { l.contains($0) }) else { return }
        runPython("from pymol import appkit_inspector as _ai\n_ai.widen_clip_for_surface()")
    }

    private func maybeCaptureRenderedPNG(_ command: String) -> Bool {
        let t = command.trimmingCharacters(in: .whitespaces)
        let lower = t.lowercased()
        guard lower == "png" || lower.hasPrefix("png ") else { return false }
        // Ray-traced export → let the core handle it (that path works).
        if lower.replacingOccurrences(of: " ", with: "").contains("ray=1") { return false }

        // Parse `png file[, width[, height[, ...]]]` — both positional and
        // keyword (width=, height=) forms. Filename is the first arg.
        let argStr = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        let args = argStr.split(separator: ",").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        }
        guard let first = args.first, !first.isEmpty else { return false }
        let path = (first as NSString).expandingTildeInPath

        // Resolve explicit width/height: positional args 2 & 3, or width=/height=.
        var w = 0, h = 0
        for (i, a) in args.enumerated() {
            let kv = a.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 {
                let key = kv[0].lowercased().trimmingCharacters(in: .whitespaces)
                let val = Int(Double(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0)
                if key == "width" { w = val }
                if key == "height" { h = val }
            } else if i == 1 { w = Int(Double(a) ?? 0)
            } else if i == 2 { h = Int(Double(a) ?? 0) }
        }

        // Explicit resolution → GPU hi-res offscreen render. Otherwise capture
        // the live Metal frame at window resolution.
        if w > 0 && h > 0 {
            renderHiResPNG(path, width: w, height: h)
        } else {
            capturePNG(path)
        }
        return true
    }

    // Save the next rendered Metal frame to a PNG (captures at window resolution).
    func capturePNG(_ path: String) {
        guard let inst = instance else { return }
        PyMOLBridge_CapturePNG(inst, path)
    }

    // Render the full Metal pipeline offscreen at an arbitrary resolution and
    // write a PNG (Metal-accelerated export — all reps + hardware-RT AO/shadows).
    // Synchronous; runs on the main thread. rayTraced: -1 = use the current
    // metal_raytrace setting (WYSIWYG); 0 = force off; 1 = force on for this
    // export only (live view unchanged).
    func renderHiResPNG(_ path: String, width: Int, height: Int, rayTraced: Int = -1) {
        guard let inst = instance else { return }
        PyMOLBridge_RenderHiResPNG(inst, path, Int32(width), Int32(height), Int32(rayTraced))
    }

    // Check whether the Metal renderer is initialized and ready for hi-res
    // renders (#654). Injectable so tests can simulate cold launch where no
    // live frame has drawn yet.
    lazy var metalRendererReady: () -> Bool = { [weak self] in
        guard let inst = self?.instance else { return false }
        return PyMOLBridge_GetRenderer(inst) != nil
    }

    // Bounded wait for the renderer during scripted movie_export (#654).
    var scriptedExportRendererWait: TimeInterval = 10
    private static let scriptedExportPollInterval: TimeInterval = 0.1

    // Exporter for cmd.movie_export requests (#581). Owned here, not by a sheet,
    // so a scripted export outlives any UI and has no save panel: it writes
    // straight to the requested path and reports in the log.
    // Readable (not settable) outside the class so tests can check it (#654).
    private(set) lazy var scriptedMovieExporter = MovieExporter()

    // Append a line to the console log from the main thread.
    func logLine(_ line: String) {
        feedbackLog.append(line)
        if feedbackLog.count > 400 { feedbackLog.removeFirst(feedbackLog.count - 400) }
    }

    // Log a line to both the in-app feedback log and system log (NSLog)
    // so outcomes are visible to headless callers (#654).
    private func exportLog(_ line: String) {
        logLine(line)
        NSLog("%@", line)
    }

    // Handle a `MOVIEEXPORT:<json>` request emitted by cmd.movie_export.
    // MUST be called on the main thread.
    func startScriptedMovieExport(_ json: String) {
        let req: MovieExportRequest
        switch MovieExportRequest.decode(json) {
        case .failure(let e): exportLog(" movie_export: \(e.message)"); return
        case .success(let r): req = r
        }
        let exporter = scriptedMovieExporter
        guard !exporter.isExporting && !exportRenderActive else {
            exportLog(" movie_export: another movie export is already running"); return
        }
        // From the request, not the playback mirror (which lags by a poll).
        let frames = max(req.frames, 1)
        guard frames > 1 else {
            exportLog(" movie_export: there is no movie to export (build one in the Movie tab)"); return
        }
        let first = max(req.first, 1)
        let last = req.last > 0 ? min(req.last, frames) : frames
        guard first <= last else {
            exportLog(" movie_export: first frame \(first) is past the last frame \(last)"); return
        }
        let fps = max(req.options.fpsOverride, 1)
        let dest = URL(fileURLWithPath: req.path)
        let isFrames = req.options.format == .png
        // Check the destination BEFORE rendering, and never delete anything we
        // didn't make: a PNG sequence needs a new or empty folder; a movie file
        // may replace a file but never a folder.
        if let problem = Self.movieDestinationProblem(dest, frames: isFrames) {
            exportLog(" movie_export: \(problem)"); return
        }

        let startExport = { [weak self] in
            guard let self else { return }
            let exporter = self.scriptedMovieExporter
            exporter.onFinish = { [weak self] url, error in
                guard let self = self else { return }
                guard let url = url else {
                    self.exportLog(" movie_export: failed: \(error ?? "unknown error")"); return
                }
                do {
                    let fm = FileManager.default
                    try fm.createDirectory(at: dest.deletingLastPathComponent(),
                                           withIntermediateDirectories: true)
                    // Re-check: the destination may have changed during the render.
                    if let problem = Self.movieDestinationProblem(dest, frames: isFrames) {
                        try? fm.removeItem(at: url)
                        self.exportLog(" movie_export: \(problem)"); return
                    }
                    if fm.fileExists(atPath: dest.path) {
                        // Only an empty folder (frames) or a file (movie) gets here.
                        try fm.removeItem(at: dest)
                    }
                    try fm.moveItem(at: url, to: dest)
                    self.exportLog(" movie_export: wrote \(dest.path)")
                } catch {
                    self.exportLog(" movie_export: could not write \(dest.path): \(error.localizedDescription)")
                }
            }
            self.exportLog(" movie_export: rendering \(last - first + 1) frames at "
                    + "\(req.options.width)×\(req.options.height)…")
            exporter.start(engine: self, options: req.options,
                           first: first, last: last, fps: fps)
        }

        if metalRendererReady() {
            startExport()
            return
        }

        exportLog(" movie_export: waiting for the renderer (no live frame yet)…")
        Self.pollUntilReady(
            ready: { [weak self] in self?.metalRendererReady() ?? false },
            busy: { [weak self] in
                guard let self else { return true }
                return self.scriptedMovieExporter.isExporting || self.exportRenderActive
            },
            deadline: .now() + scriptedExportRendererWait,
            interval: Self.scriptedExportPollInterval,
            onReady: startExport,
            onBusy: { [weak self] in
                self?.exportLog(" movie_export: another movie export is already running")
            },
            onTimeout: { [weak self] in
                self?.exportLog(" movie_export: failed: the renderer is not ready "
                                + "(no live frame was drawn; is the window visible?)")
            })
    }

    // The scripted export's bounded wait (#654): poll `ready` on the main
    // queue every `interval` until it is true, then run `onReady` once, or
    // `onBusy` instead if another export began meanwhile; at or past `deadline`
    // (checked first, and monotonic, so a wall-clock change cannot shorten or
    // stretch it) run
    // `onTimeout` once. Exactly one of the three runs. Static, for tests.
    static func pollUntilReady(ready: @escaping () -> Bool, busy: @escaping () -> Bool,
                               deadline: DispatchTime, interval: TimeInterval,
                               onReady: @escaping () -> Void, onBusy: @escaping () -> Void,
                               onTimeout: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
            // The deadline first: a poll that runs late (a stalled main queue)
            // times out rather than starting past the bounded wait.
            if DispatchTime.now() >= deadline {
                onTimeout()
            } else if ready() {
                if busy() { onBusy() } else { onReady() }
            } else {
                pollUntilReady(ready: ready, busy: busy, deadline: deadline, interval: interval,
                               onReady: onReady, onBusy: onBusy, onTimeout: onTimeout)
            }
        }
    }

    // Why `dest` can't receive this export, or nil if it can.
    static func movieDestinationProblem(_ dest: URL, frames: Bool) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dest.path, isDirectory: &isDir) else { return nil }
        if frames {
            guard isDir.boolValue else {
                return "\(dest.path) is a file; a PNG sequence needs a new or empty folder"
            }
            let contents = (try? fm.contentsOfDirectory(atPath: dest.path)) ?? ["?"]
            return contents.isEmpty ? nil
                : "\(dest.path) is not empty; choose a new or empty folder for the frames"
        }
        return isDir.boolValue ? "\(dest.path) is a folder; give a movie file name" : nil
    }

    // Rebuild dirty object representations for the current frame on the MAIN
    // thread. Movie export calls this before its off-main renderHiResPNG so the
    // rep rebuild — which reaches the Python C-API via the busy-status callback —
    // runs where the embedded interpreter's GIL is held, not on the render queue.
    // MUST be called on the main thread.
    func updateScene() {
        guard let inst = instance else { return }
        PyMOLBridge_UpdateScene(inst)
    }

    // Whether the active GPU supports hardware ray tracing. The UI gates the
    // metal_raytrace toggle on this so it isn't offered where it has no effect
    // (iOS Simulator, A-series iPads). Defaults to true when unknown (renderer
    // not yet created) so the control isn't hidden before the engine is ready.
    var rayTracingSupported: Bool {
        guard let inst = instance else { return true }
        return PyMOLBridge_SupportsRayTracing(inst) != 0
    }

    // Apply a Metal-renderer letterbox so a loaded .pse reproduces its saved
    // viewport aspect. Loading non-session content (or reinitialize) clears it.
    private func handleSessionViewport(for command: String) {
        let lower = command.lowercased()
        if lower.contains(".pse"), let path = sessionPath(from: command) {
            // grid_mode (objects laid out in side-by-side cells) is now rendered
            // natively by the Metal renderer (per-slot viewport loop in
            // SceneRenderMetal), so the session keeps whatever grid_mode it saved
            // — no reset needed. See GitHub issue: grid-mode Metal support.
            // Read the session's 'main' [W,H] (→ letterbox via SESSIONVP) AND fix
            // the camera: modern .pse files store a 25-float SceneViewType, but
            // our embedded core is 18-float and mis-restores it (front/back
            // flip). Convert the stored col-major 4x4 rotation into the 18-float
            // set_view's 9-float rotation, which is ALSO column-major (same as
            // get_view — do NOT transpose, or the restored camera orientation
            // differs from the saved one). Take the 4x4's upper-left 3x3 in the
            // same column-major order. (18-float sessions restore natively.)
            runPython(
                "import pickle, os\n"
                + "from pymol import cmd as _sc\n"
                + "try:\n"
                + "    _d = pickle.load(open(os.path.expanduser(r'''\(path)'''), 'rb'))\n"
                + "    _m = _d.get('main')\n"
                + "    if _m and _m[0] and _m[1]: print('SESSIONVP:%d,%d' % (int(_m[0]), int(_m[1])))\n"
                + "    _v = _d.get('view')\n"
                + "    if _v and len(_v) >= 25:\n"
                + "        _R = [0.0]*9\n"
                + "        for _i in range(3):\n"
                + "            for _j in range(3):\n"
                + "                _R[_i*3+_j] = _v[_i*4+_j]\n"
                + "        _sc.set_view(_R + list(_v[16:19]) + list(_v[19:22]) + list(_v[22:24]) + [_v[24]])\n"
                + "except Exception:\n"
                + "    pass")
            // A .pse saved while in Move mode bakes in the transient move gizmo
            // (the "_move_gizmo" CGO). interactionMode is NOT persisted, so on
            // cold-launch restore / manual open we'd otherwise show a stray gizmo
            // with no active mode (and its "_"-prefixed name hides it from the
            // object panel, so it can't be removed). Strip it unless we're
            // currently in Move mode — the guard avoids deleting a live gizmo
            // when a file is opened mid-move. cleanup() is idempotent.
            if interactionMode != .move {
                runPython("from pymol import metal_move as _mm\n_mm.cleanup()")
            }
        } else if lower.hasPrefix("load ") || lower.hasPrefix("fetch ")
                    || lower.hasPrefix("reinitialize") {
            setLetterboxAspect(0)   // new non-session content → fill the window
        }
    }

    // Tab autocomplete: run PyMOL's own CLI completion on the partial input and
    // return the completed string (extended to the unambiguous prefix). The
    // candidate list (when ambiguous) is printed to the feedback log by the core.
    // Returns nil if there's no completion.
    func complete(_ text: String) -> String? {
        guard isReady, let c = PyMOLBridge_Complete(text) else { return nil }
        defer { PyMOLBridge_FreeFeedback(c) }
        let s = String(cString: c)
        return s.isEmpty ? nil : s
    }

    // Extract the file path from a `load <path>[, ...]` command (best effort).
    private func sessionPath(from command: String) -> String? {
        let t = command.trimmingCharacters(in: .whitespaces)
        guard let r = t.range(of: "load ", options: [.caseInsensitive]) else { return nil }
        var rest = String(t[r.upperBound...])
        if let comma = rest.firstIndex(of: ",") { rest = String(rest[..<comma]) }
        rest = rest.trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    func setLetterboxAspect(_ aspect: Float) {
        guard let inst = instance else { return }
        PyMOLBridge_SetLetterboxAspect(inst, aspect)
    }

    // Debug: run raw Python in the embedded interpreter.
#if DEBUG
    /// Test seam: observes every Python string this engine emits. Placed BEFORE
    /// the isReady guard so it reports what the engine *intended* to run,
    /// independent of whether the core is initialized — that keeps tests of
    /// teardown behaviour (metal_move.cleanup / appkit_measure.reset, which
    /// leave no Swift-side trace) working under any host configuration.
    /// Compiled out of Release; cost in Debug is one optional-closure call.
    var pythonTap: ((String) -> Void)? = nil
#endif

    func runPython(_ code: String) {
#if DEBUG
        pythonTap?(code)
#endif
        guard isReady else { return }
        PyMOLBridge_RunPython(code)
    }

    /// Read-only Python for the periodic UI polls: runs like `runPython` but
    /// does not leave a redisplay behind. The polls' temporary selections
    /// (count_atoms / count_states) make the core mark the scene changed, which
    /// re-rendered a full frame on every poll — 2-3 frames/s on a static view,
    /// 20-30 ms of GPU each with ray tracing on. Use ONLY for code that changes
    /// nothing visible.
    func runPythonQuiet(_ code: String) {
#if DEBUG
        pythonTap?(code)
#endif
        guard isReady, let inst = instance else { return }
        PyMOLBridge_RunPythonQuiet(inst, code)
    }

    /// Two-stage "clear selection" used by both the selection-chip X and the Esc
    /// key (issues #163 + #166). Stage 1: if any public selection is enabled
    /// (its pink markers are showing), `deselect` — hide the highlight but keep
    /// the named selection so a follow-up refinement is still possible. Stage 2:
    /// if nothing is enabled but a `sele` named selection still exists, `delete`
    /// it outright so the object list is clean. The logic runs INLINE in Python
    /// (one runPython round-trip) rather than in Swift so it reads the CURRENT
    /// core state directly — the Swift `objects` mirror is only refreshed by the
    /// ~500ms feedback poll, so a Swift-side branch would race the poll lag.
    func escapeClearSelection() {
        guard isReady else { return }
        var py = "from pymol import cmd as _c\n"
        py += "if _c.get_names('public_selections', enabled_only=1):\n"
        py += "    _c.deselect()\n"
        py += "elif 'sele' in (_c.get_names('public_selections') or []):\n"
        py += "    _c.delete('sele')\n"
        runPython(py)
    }

    /// Write the whole session to `url` (a .pse) via cmd.save (the only path to the
    /// C++ saver is runPython — there's no Swift cmd.save wrapper) and track it as
    /// the open document so a subsequent ⌘S overwrites it with no panel. Raw triple
    /// quotes tolerate spaces/quotes in the path.
    /// NOTE: writes a plain URL — works for the Developer-ID build and for any
    /// Save-As-chosen URL (auto write-granted). A sandboxed/MAS build that silently
    /// overwrites a Finder-opened file would additionally need a security-scoped
    /// bookmark resolved here.
    /// TODO: security-scoped bookmark for sandboxed overwrite.
    func saveSession(to url: URL) {
        runPython("from pymol import cmd as _c\n_c.save(r'''\(url.path)''')")
        currentSessionURL = url
    }

    /// Stage/export Analysis Notes through the Python session extension. Paths
    /// are base64 encoded so quotes and non-ASCII filenames never become Python.
    func stageAnalysisNotes(documentURL: URL, assetsDirectory: URL) -> Bool {
        guard isReady, FileManager.default.fileExists(atPath: documentURL.path) else { return false }
        let document = Data(documentURL.path.utf8).base64EncodedString()
        let assets = Data(assetsDirectory.path.utf8).base64EncodedString()
        runPython("""
        import base64 as _b64
        from pymol import raymol_notes as _rn
        _rn.stage(_b64.b64decode('\(document)').decode('utf-8'),
                  _b64.b64decode('\(assets)').decode('utf-8'))
        """)
        return true
    }

    func exportAnalysisNotes(documentURL: URL, assetsDirectory: URL) -> Bool {
        guard isReady else { return false }
        try? FileManager.default.removeItem(at: documentURL)
        try? FileManager.default.removeItem(at: assetsDirectory)
        let document = Data(documentURL.path.utf8).base64EncodedString()
        let assets = Data(assetsDirectory.path.utf8).base64EncodedString()
        runPython("""
        import base64 as _b64
        from pymol import raymol_notes as _rn
        _rn.export(_b64.b64decode('\(document)').decode('utf-8'),
                   _b64.b64decode('\(assets)').decode('utf-8'))
        """)
        return FileManager.default.fileExists(atPath: documentURL.path)
    }

    // MARK: - Scripted launch (#671)

    /// Pure helper returning true when the environment contains test/scripting
    /// affordances (PYMOL_AUTOCMD or PYMOL_AUTOLOAD) that set up the scene at launch.
    static func isScriptedLaunch(environment: [String: String]) -> Bool {
        environment["PYMOL_AUTOCMD"] != nil || environment["PYMOL_AUTOLOAD"] != nil
    }

    /// True when this process was launched with PYMOL_AUTOCMD or PYMOL_AUTOLOAD (#671).
    var isScriptedLaunch: Bool {
        Self.isScriptedLaunch(environment: ProcessInfo.processInfo.environment)
    }

    // MARK: - Autosave restore escape hatch (#385)

    /// What the iOS cold launch does with the rolling autosave.
    enum AutosaveRestoreAction: Equatable {
        /// Nothing to restore, or this launch must not restore (scripted / opening a file).
        case skip
        /// Restore the autosave.
        case restore
        /// The previous restore never finished (the app was killed or crashed
        /// mid-restore): ask the user whether to start empty or try again.
        case askStartEmpty
    }

    /// The rule (#385). A scripted launch (#671) or a launch-to-open never restores
    /// and never asks, and neither does a launch with no autosave on disk. Otherwise
    /// an interrupted previous restore asks instead of retrying blindly.
    static func autosaveRestoreAction(scripted: Bool, openRequested: Bool,
                                      autosavePresent: Bool,
                                      previousRestoreInterrupted: Bool) -> AutosaveRestoreAction {
        if scripted || openRequested || !autosavePresent { return .skip }
        return previousRestoreInterrupted ? .askStartEmpty : .restore
    }

    /// UserDefaults key set while an autosave restore is running. Still set at
    /// the next launch means that restore never finished.
    static let restoreInProgressDefaultsKey = "raymol.autosave.restoreInProgress"

    static func restoreWasInterrupted(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: restoreInProgressDefaultsKey)
    }

    static func clearRestoreInProgress(in defaults: UserDefaults) {
        defaults.removeObject(forKey: restoreInProgressDefaultsKey)
        defaults.synchronize()
    }

    /// Set the in-progress flag before a restore. Both this and the clear are
    /// flushed with synchronize() so the flag's state on disk tracks the
    /// restore even if a watchdog/jetsam SIGKILL follows (the main thread
    /// blocks in the load right after this). Belt and braces: cfprefsd usually
    /// persists the write without it.
    static func markRestoreInProgress(in defaults: UserDefaults) {
        defaults.set(true, forKey: restoreInProgressDefaultsKey)
        defaults.synchronize()
    }

    /// A restore is confirmed (its in-progress flag may clear) once the restored
    /// scene has rendered a frame, which builds the rep geometry, and its object
    /// list has landed. Either one alone is not enough.
    static func restoreConfirmed(frameRendered: Bool, hasObjects: Bool) -> Bool {
        frameRendered && hasObjects
    }

    static func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    // MARK: - Theme

    /// What the passive launch-time theme re-assertion
    /// (ContentView.applyPersistedTheme) does: whether it applies the theme's
    /// render toggles (metal_outline / metal_raytrace / metal_shadows), and
    /// whether it then forces metal_outline off. Pure, so a test pins the rule.
    struct LaunchThemePlan: Equatable {
        var applyRenderToggles: Bool
        var forceOutlineOff: Bool
    }

    /// The rule (#671): a scripted launch (PYMOL_AUTOCMD / PYMOL_AUTOLOAD)
    /// owns its render state on both platforms, so it gets neither the toggles
    /// nor the forced outline-off (the engine forced the outline default
    /// before the script ran). A restored or opened session owns the toggles
    /// too (the .pse restored them) but still gets the outline default. A
    /// fresh launch gets both, so the theme establishes them.
    static func launchThemePlan(scripted: Bool, sessionOwnsRenderState: Bool) -> LaunchThemePlan {
        LaunchThemePlan(applyRenderToggles: !(scripted || sessionOwnsRenderState),
                        forceOutlineOff: !scripted)
    }

    var launchThemePlan: LaunchThemePlan {
        #if os(iOS)
        let sessionOwns = didRestoreAutosave || launchOpenRequested
        #else
        let sessionOwns = false   // macOS launch-open loads the .pse AFTER the theme, so the session wins
        #endif
        return Self.launchThemePlan(scripted: isScriptedLaunch, sessionOwnsRenderState: sessionOwns)
    }

    /// Push a theme's molecular/viewport defaults into PyMOL. Chrome is handled
    /// in SwiftUI; this covers bg_color + render toggles + the default palette
    /// that NEW objects pick up via raymol_theme.apply_to. Does NOT restyle or
    /// recolor existing objects. `applyRenderToggles` gates the three render-state
    /// settings (outline/raytrace/shadows) so the launch-time re-assertion won't
    /// clobber a restored session (see launchThemePlan).
    func applyTheme(_ theme: Theme, applyRenderToggles: Bool = true) {
        guard isReady else { return }
        // 3D selection-indicator color follows the theme's selection color.
        if let inst = instance {
            let s = theme.selectionName
            PyMOLBridge_SetSelectionColor(inst, Float(s.r), Float(s.g), Float(s.b))
            // Hover pre-selection preview color (issue #165): fixed light-cyan,
            // NOT theme-derived, so it reads as distinct from the committed
            // selection color under every theme.
            PyMOLBridge_SetPreselectionColor(inst, 0.40, 0.85, 1.0)
        }
        let chains = theme.chainCycle.map { "(\($0.pymolTriplet))" }.joined(separator: ", ")
        let elems = theme.elementColors
            .map { "'\($0.key)': (\($0.value.pymolTriplet))" }
            .joined(separator: ", ")
        let bgHex = String(format: "0x%02x%02x%02x",
                           Int(theme.viewportBackground.r * 255),
                           Int(theme.viewportBackground.g * 255),
                           Int(theme.viewportBackground.b * 255))
        // Prefer the rich raymol_theme palette; fall back to the immediate
        // scene-wide bits so chrome (bg/outline) still themes if the module is
        // somehow unavailable.
        let renderToggles = applyRenderToggles ? "True" : "False"
        var py = "try:\n"
        py += "    from pymol import raymol_theme as _rt\n"
        py += "    _rt.set_palette(bg=(\(theme.viewportBackground.pymolTriplet)),"
        py += " outline=\(theme.outline ? "True" : "False"),"
        py += " flat_sheets=\(theme.flatSheets ? "True" : "False"),"
        py += " fancy_helices=\(theme.fancyHelices ? "True" : "False"),"
        py += " ray_trace=\(theme.rayTrace ? "True" : "False"),"
        py += " shadows=\(theme.shadows ? "True" : "False"),"
        py += " default_style='\(theme.defaultStyle.rawValue)',"
        py += " chain_cycle=[\(chains)], element_colors={\(elems)},"
        py += " apply_render_toggles=\(renderToggles))\n"
        py += "except Exception as _e:\n"
        py += "    from pymol import cmd as _c\n"
        py += "    _c.bg_color('\(bgHex)')\n"
        if applyRenderToggles {
            // Outline is off in every theme (RayMol 1.6.1) — force off regardless
            // of theme.outline, matching raymol_theme.set_palette.
            py += "    _c.set('metal_outline', 0)\n"
            py += "    _c.set('metal_raytrace', \(theme.rayTrace ? 1 : 0)); _c.set('metal_shadows', \(theme.shadows ? 1 : 0))\n"
        }
        runPython(py)
    }

    /// True when `path` is a session file (.pse/.psw). A session restores its own
    /// object names, colors, representations and settings, so the coordinate-file
    /// load contract (object name + theming) does not apply to it.
    static func isSessionFile(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "pse" || ext == "psw"
    }

    /// The exact command pair `loadStructure` runs — factored pure for tests.
    /// Sessions load bare: passing an object name to `load foo.pse` is meaningless
    /// (nothing by that name is created, and the selector logs `Invalid selection
    /// name` straight to the console — issue #272), and theming would clobber the
    /// very colors/representations the .pse was saved to keep.
    static func loadInvocation(path: String, name: String)
        -> (command: String, theme: String?) {
        if isSessionFile(path) { return ("load \(path)", nil) }
        return ("load \(path), \(name)",
                "from pymol import raymol_theme as _rt; _rt.apply_to('\(name)')")
    }

    /// Load a structure then theme it (default style + chain/element colors) for
    /// the NEW object only — or restore a session untouched. Routes all UI/agent/
    /// open-with load paths.
    func loadStructure(path: String, name: String) {
        guard isReady else { return }
        let (command, theme) = Self.loadInvocation(path: path, name: name)
        runCommand(command)
        if let theme { runPython(theme) }
    }

    /// Fetch a PDB id then theme the NEW object.
    func fetchStructure(id: String) {
        guard isReady else { return }
        let clean = id.replacingOccurrences(of: "'", with: "")
        runCommand("fetch \(clean), async=0, type=pdb")
        runPython("from pymol import raymol_theme as _rt; _rt.apply_to('\(clean)')")
    }

    /// Clear the whole session (File ▸ Clear Session): wipe all objects, selections,
    /// and camera via `reinitialize`, then re-apply RayMol's theme defaults
    /// (bg/palette/render toggles) so the empty viewport keeps the app's look
    /// instead of PyMOL's bare defaults. The objects panel refreshes on the next
    /// poll tick.
    func clearSession() {
        guard isReady else { return }
        // No document is open after a clear — the next ⌘S becomes a Save As.
        currentSessionURL = nil
        // reinitialize wipes the core movie (mset/mview); drop the camera track's
        // keyframes so the Timeline doesn't show diamonds for frames that no
        // longer exist.
        cameraKeyframes.removeAll()
        sceneMarkers.removeAll()
        // ...and the lane with its stored views (#901), or the next save would
        // write the cleared session's Timeline into the new one.
        timelineItems.removeAll()
        untrackedMovie = false
        pendingTimelineAdd = nil
        runPython("from pymol import appkit_movie as _am\n_am.forget_all_views()")
        // A morph still building is cancelled and dismissed before its source
        // goes, so no card is left in the tray for an object the user just
        // wiped ("source deleted"); reinitialize resets the registry too. The
        // per-object players go with the objects they play.
        runPython("from pymol import morph_jobs as _mj\n_mj.reset(dismiss=True)")
        stopAllObjectStates()
        runCommand("reinitialize")
        // reinitialize also resets engine settings to defaults — restore the
        // fetch_path that initialize() set (the writable temp dir) so a post-clear
        // `fetch` doesn't fall back to cwd (which can fail or prompt for file
        // access), then re-apply the RayMol theme.
        runPython("from pymol import cmd as _c; _c.set('fetch_path', '\(NSTemporaryDirectory())')")
        applyTheme(ThemeManager.shared.active)
    }

    /// Reset the Effects-group post-processing/stylization settings to their
    /// SettingInfo.h defaults. Shared by the Inspector's "Reset effects" button
    /// and the iOS toolbar reset menu. Non-destructive — keeps loaded structures.
    func resetEffects() {
        let defaults: [(String, String)] = [
            ("metal_outline", "0"),
            ("metal_outline_width", "1.4"),
            ("metal_outline_color", "0x000000"),
            ("metal_tonemap", "0"),
            ("metal_exposure", "1.0"),
            ("depth_cue", "1"),
        ]
        for (k, v) in defaults { runCommand("set \(k), \(v)") }
    }

    // MARK: - Theme studio live preview
    //
    // While the Theme studio is open we snapshot the full session in memory and
    // momentarily replace the scene with a small bundled example (cartoon +
    // sidechain sticks) so the user sees the theme's impact on a real molecule.
    // Closing the studio restores the exact prior scene + camera. Driven by
    // ContentView's `.onChange(of: showThemeStudio)` so rotation doesn't trigger
    // a spurious restore/re-snapshot.

    /// Snapshot current session, then show only the themed example molecule.
    func beginThemePreview() {
        guard isReady else { return }
        // data/demo/pept.pdb is bundled on both platforms (project.yml ditto data/).
        let path = Bundle.main.path(forResource: "pept", ofType: "pdb", inDirectory: "data/demo")
            ?? Bundle.main.path(forResource: "pept", ofType: "pdb") ?? ""
        themePreviewActive = true
        runPython("from pymol import appkit_theme_preview as _tp\n_tp.begin(r'''\(path)''')")
        if sequenceVisible { fetchSequences() }
    }

    /// Re-apply the themed cartoon+sticks rep to the example after a live edit.
    func refreshThemePreview() {
        guard isReady else { return }
        runPython("from pymol import appkit_theme_preview as _tp\n_tp.style()")
        // Re-publish the example's sequence so chain/element color edits recolor
        // the sequence strip live, keeping it in sync with the previewed structure.
        if sequenceVisible { fetchSequences() }
    }

    /// Delete the example and restore the captured session, then refresh panels.
    /// The snapshot captured the pre-studio bg_color/metal_outline; if the user
    /// changed the theme while previewing, re-assert the now-active theme's
    /// global scene settings after the restore so they don't revert. (Object
    /// reps/colors restored by set_session are intentionally left as-is — theme
    /// changes never restyle existing objects.)
    func endThemePreview() {
        guard isReady else { return }
        themePreviewActive = false
        themeRestorePending = true
        runPython("from pymol import appkit_theme_preview as _tp\n_tp.restore()")
        applyTheme(ThemeManager.shared.active)
        refreshAfterRestore()
    }

    /// One-shot, non-throttled object/detail/sequence refresh (pollObjects is
    /// throttled ~500ms and equality-guards, so force an immediate republish so
    /// the panels reflect the restored scene without lag).
    func refreshAfterRestore() {
        guard isReady else { return }
        runPython("from pymol import appkit_inspector as _ai\n_ai.poll_panel()")
        refreshExpandedDetail()
        if sequenceVisible { fetchSequences() }
    }

    // MARK: - Timeline / playback controls
    //
    // All routed through runPython (raw PyRun, no log echo) so high-rate scrub
    // calls don't flood the feedback log. Play/pause uses cmd.mplay/mstop and
    // lets the core's SceneIdle advance frames (the Metal draw loop ticks idle()
    // every frame); we never run a Swift frame-advance timer, which would race
    // the core and double-advance.

    private func movieCmd(_ call: String) {
        runPython("from pymol import cmd as _m\n_m.\(call)")
    }

    func play() { movieCmd("mplay()"); playback.isPlaying = true }
    func pause() { movieCmd("mstop()"); playback.isPlaying = false }
    func togglePlay() { playback.isPlaying ? pause() : play() }

    // These set the movie frame while paused; force one repaint so the viewport
    // leaves the on-demand gate and shows the new frame (issue #132) — mirrors
    // the per-object `set state` case in runCommandCore.
    func rewindMovie() { movieCmd("rewind()"); requestViewportRedraw() }
    func endingMovie() { movieCmd("ending()"); requestViewportRedraw() }
    func stepForward() { movieCmd("forward()"); requestViewportRedraw() }
    func stepBackward() { movieCmd("backward()"); requestViewportRedraw() }

    // MARK: - Per-object model (state) playback — NMR/MD inspection, independent
    // of the movie. Each object animates its OWN coordinate state at its OWN fps
    // via a Swift timer (`set state, k, obj`), so ensembles can play at different
    // rates without touching the global movie frame. The state-row slider follows
    // via the object poll. Opening the Movie tab stops all of these.
    @Published var playingObjects: Set<String> = []
    @Published var objectFPS: [String: Double] = [:]
    private var objectStateTimers: [String: Timer] = [:]

    func objectPlaybackFPS(_ name: String) -> Double { objectFPS[name] ?? 15 }

    func setObjectFPS(_ name: String, _ fps: Double) {
        objectFPS[name] = fps
        if playingObjects.contains(name) { startObjectStates(name) }   // re-time
    }

    func toggleObjectStates(_ name: String) {
        playingObjects.contains(name) ? stopObjectStates(name) : startObjectStates(name)
    }

    func startObjectStates(_ name: String) {
        stopObjectStates(name)
        guard let total = objects.first(where: { $0.name == name })?.stateCount, total > 1 else { return }
        let fps = objectPlaybackFPS(name)
        var k = min(max(objectMeta[name]?.state ?? 1, 1), total)
        playingObjects.insert(name)
        notePlayerRegistry(name, playing: true)
        let t = Timer(timeInterval: 1.0 / max(fps, 0.1), repeats: true) { [weak self] _ in
            guard let self else { return }
            k = k >= total ? 1 : k + 1
            self.runCommand("set state, \(k), \(name)", naming: name)   // #531
        }
        RunLoop.main.add(t, forMode: .common)   // keeps ticking during scroll/interaction
        objectStateTimers[name] = t
    }

    func stopObjectStates(_ name: String) {
        objectStateTimers[name]?.invalidate(); objectStateTimers[name] = nil
        if playingObjects.remove(name) != nil { notePlayerRegistry(name, playing: false) }
    }

    /// Stop every per-object player. `releasing` (entering the Movie tab or the
    /// timeline): also hand each object back to the movie, since its timer pinned
    /// it with `set state` ticks and a pinned object ignores the movie's frames.
    func stopAllObjectStates(releasing: Bool = false) {
        if releasing {
            for name in playingObjects.sorted() {
                runCommand("unset state, \(name)", naming: name)
            }
        }
        objectStateTimers.values.forEach { $0.invalidate() }
        objectStateTimers.removeAll()
        if !playingObjects.isEmpty {
            playingObjects.removeAll()
            runPython("from pymol import appkit_movie as _am\n_am.clear_playing_objects()")
        }
    }

    /// Tell appkit_movie which objects the timers play: a session saved while
    /// one plays leaves out the pin its `set state` ticks set, so the reopened
    /// object follows the movie (Lockstep, mplay, export) instead of freezing
    /// on the saved frame. One call per start or stop, never per tick. Names
    /// follow `playingObjects`: the Objects panel's rename stops the player
    /// (`renameObject`), and any other rename or a delete stops it at the next
    /// panel poll (`timersToStop`), which takes its old name out. The renamed
    /// object does not keep the timer's last pin: `cmd.set_name` drops it on
    /// every rename path (`appkit_movie.object_renamed`). A playing group's
    /// ticks pin its members, and the save strips theirs.
    private func notePlayerRegistry(_ name: String, playing: Bool) {
        runPython("from pymol import appkit_movie as _am\n"
                  + "_am.note_object_playing(\(InferenceJob.pythonLiteral(name)), \(playing ? "True" : "False"))")
    }

    /// Playing objects that are no longer loaded. Their timers must stop: an object
    /// can go by many paths (the A menu, a `delete` typed or scripted, cancelling or
    /// failing a re-morph in the tray, reinitialize), and a timer left behind sends
    /// `set state` to the missing name ~30 times a second, each tick logging
    /// "Invalid selection". The object-panel poll applies this to every published
    /// object list, so one place covers every path.
    static func timersToStop(playing: Set<String>, objects: Set<String>) -> Set<String> {
        playing.subtracting(objects)
    }

    func stepObjectState(_ name: String, by delta: Int) {
        guard let total = objects.first(where: { $0.name == name })?.stateCount, total > 1 else { return }
        let cur = min(max(objectMeta[name]?.state ?? 1, 1), total)
        var n = cur + delta
        if n < 1 { n = total } else if n > total { n = 1 }
        runCommand("set state, \(n), \(name)", naming: name)
    }

    // MARK: - Morph (#morph)

    /// Submit a morph job and remember whether to auto-play on completion.
    ///
    /// Validates `source` (and `name` when given) with the panel's legal-name check
    /// before sending, and refuses silently like `runCommand(_:naming:)` does for
    /// illegal names — the Python side would surface its own error in that case, but a
    /// silent refusal here avoids building a broken Python call.
    /// `target` is the object the job is expected to write when `name` is nil
    /// (Python picks; see MorphSettings.morphTarget): auto-play and the playback
    /// stop key on it. Defaults to `name`, else `<source>_morph`.
    func morph(source: String, settings: MorphSettings,
               autoPlay: Bool, reuse: Bool = false, name: String? = nil,
               target expected: String? = nil) {
        guard isLegalObjectName(source) else { return }
        if let n = name, !isLegalObjectName(n) { return }
        let target = expected ?? name ?? MorphSettings.morphName(for: source)
        // A request left by an earlier morph of this target that never completed
        // must not make this one play.
        if autoPlay { morphAutoPlay.insert(target) } else { morphAutoPlay.remove(target) }
        // The rebuild replaces the target's states; a timer still playing it would
        // step through the partial object, then miss it if the job is cancelled.
        // Completion restarts playback when auto-play is on.
        stopObjectStates(target)
        runPython(settings.pythonCall(source: source, name: name, reuse: reuse))
    }

    /// Cancel a running morph job via the Python morph_cancel command.
    func cancelMorph(_ name: String) {
        runPython("from pymol import cmd as _c\n_c.morph_cancel(\(InferenceJob.pythonLiteral(name)))")
    }

    /// The system is short of memory (iOS `didReceiveMemoryWarningNotification`;
    /// out-of-memory is uncatchable there, spec §5.6): cancel every morph still
    /// being built, which deletes its partial object and drops the worker's leg,
    /// and stop per-object playback, which builds each state it shows. One
    /// console line says why, when a morph was cancelled.
    func cancelMorphsForMemoryWarning() {
        let building = morphJobs.filter { !$0.isError }.map { $0.id }
        for name in building { cancelMorph(name) }
        stopAllObjectStates()
        if !building.isEmpty { logLine("morph: cancelled on memory warning") }
    }

    /// Called by the parse path when a morph name transitions from running to
    /// present in the completed-morph dict. Expands the inspector detail,
    /// configures playback FPS, and starts playback when auto-play was requested
    /// and Timeline mode is not active. Also triggers a timeline rebuild when the
    /// morph object is referenced by a states clip.
    func morphDidComplete(_ name: String) {
        // Expand the inspector to show this object's detail panel.
        expandedDetail = name
        // Align the per-object FPS with the timeline's movie FPS so the object
        // plays at the same rate when it is later added to the timeline.
        setObjectFPS(name, playback.movieFPS)
        // Auto-play: start per-object state playback, but only when not in Timeline
        // mode (the Timeline drives its own playback and the two would fight).
        if MorphCompletion.shouldAutoPlay(requested: morphAutoPlay.remove(name) != nil,
                                          timelineMode: timelineMode) {
            startObjectStates(name)
        }
        // If a states clip already references this morph (e.g. the user dropped it
        // into the timeline before the job finished), rebuild so the clip's frame
        // count reflects the object's now-final state count.
        if timelineItems.contains(where: {
            if case .states(let spec) = $0.kind {
                return spec.objects?.contains(name) ?? false
            }
            return false
        }) {
            rebuildMovie()
        }
    }

    /// The morph part of a panel poll, on the main queue.
    ///
    /// The registry's sources and specs are recorded BEFORE completions are
    /// reported: a completion rebuilds the movie, and a regenerated morph's
    /// clips must be mapped with the stride it was just built with, which only
    /// the new specs carry (while it built, the registry listed no finished
    /// morph by that name). Those clips also adopt the new stride, so the lane
    /// a session save writes matches the movie.
    ///
    /// `builds` is each finished morph's build number. A number no poll has
    /// reported is a completion even when no poll saw the morph building: a
    /// small morph starts and finishes inside the one pump the poll runs before
    /// it gathers, and the movie the Add rebuilt while the morph had one state
    /// has no track for it until the completion rebuilds it.
    func applyMorphPoll(jobs: [PredictionJobState], running: Set<String>,
                        sources: [String: String], specs: [String: MorphSettings],
                        builds: [String: Int]) {
        // Morph completion: names that were running, disappeared from running,
        // AND now appear in the completed-morph dict, plus finished morphs whose
        // build number is new. Names that disappeared but are NOT in the morph
        // dict ended with an error or cancellation — they do not trigger
        // auto-play or the expand animation.
        let completed = Set(Self.completedMorphs(previouslyRunning: runningMorphs,
                                                 nowRunning: running, known: sources))
            .union(Self.newlyBuiltMorphs(builds: builds, seen: seenMorphBuilds))
        morphAutoPlay = Self.autoPlayAfterPoll(
            autoPlay: morphAutoPlay, previouslyRunning: runningMorphs, nowRunning: running,
            sources: sources, failed: Set(jobs.filter { $0.isError }.map { $0.id }),
            completed: completed)
        runningMorphs = running
        seenMorphBuilds.formUnion(builds.values)
        let previousSpecs = morphSpecs

        if morphJobs != jobs { morphJobs = jobs }
        if morphSources != sources { morphSources = sources }
        if morphSpecs != specs { morphSpecs = specs }

        if let items = Self.adoptingMorphStrides(timelineItems, previous: previousSpecs,
                                                 current: specs) {
            timelineItems = items           // didSet restages the lane for the next save
            // A completion below rebuilds for its own clips. A stride that changed
            // without one (the registry listing again, with no new build, a morph
            // it had stopped vouching for) needs a rebuild here.
            let changed = Set(specs.keys.filter {
                specs[$0]?.framesPerModel != previousSpecs[$0]?.framesPerModel
            })
            if !changed.isSubset(of: completed) { rebuildMovie() }
        }
        for name in completed.sorted() { morphDidComplete(name) }
    }

    /// The lane after the registry's morph specs went from `previous` to
    /// `current`, or nil when nothing changes. A single-object morph clip whose
    /// object's frames per model CHANGED (a regenerate completing, or the first
    /// spec of a morph the clip already named) takes that stride and keeps its
    /// model indices: the remap of spec §5.7, made on the clip itself so a
    /// session save writes the stride the movie is built with, and a reload
    /// (which has no registry spec) plays the same states.
    ///
    /// A spec that disappears changes nothing (the morph was deleted, or a
    /// session load restored another one: the clip's saved stride stands), nor
    /// does an unchanged one: a poll gathered before a session load may still
    /// carry the old session's specs, and must not rewrite the restored lane.
    static func adoptingMorphStrides(_ items: [TimelineItem],
                                     previous: [String: MorphSettings],
                                     current: [String: MorphSettings]) -> [TimelineItem]? {
        var changed = false
        let adopted = items.map { item -> TimelineItem in
            guard case .states(var spec) = item.kind, let stride = spec.morphStride,
                  let objs = spec.objects, objs.count == 1,
                  let now = current[objs[0]]?.framesPerModel, now > 0, now != stride,
                  now != previous[objs[0]]?.framesPerModel
            else { return item }
            spec.morphStride = now
            var copy = item
            copy.kind = .states(spec)
            changed = true
            return copy
        }
        return changed ? adopted : nil
    }

    /// Finished morphs (name → build number, from the registry) whose build no
    /// poll has reported yet (`seen`), sorted. Each morph job has its own number,
    /// so this catches a morph no poll saw building, and a rebuild with the same
    /// settings, which publishes the same source and spec.
    static func newlyBuiltMorphs(builds: [String: Int], seen: Set<Int>) -> [String] {
        builds.filter { !seen.contains($0.value) }.keys.sorted()
    }

    /// The auto-play requests a poll leaves: those that may still complete.
    /// Kept: a name a build of which is running (`nowRunning`) or finished in this
    /// poll (`completed`, for `morphDidComplete` to consume), whatever older card
    /// is still in the tray, and one no poll has listed yet. Otherwise dropped: a
    /// target whose job record is terminal (`failed`: error, cancelled, or
    /// refused, which Python files as `<name> (refused)` when a finished morph
    /// holds the name, so that card outlives a later build of the name), and a
    /// name that left the running set without a finished record (dismissed, or
    /// deleted with its record). Without this a later build of that name that
    /// never asked for auto-play (a Movie-tab smooth Add, a command-line morph)
    /// would start playing.
    static func autoPlayAfterPoll(autoPlay: Set<String>, previouslyRunning: Set<String>,
                                  nowRunning: Set<String>, sources: [String: String],
                                  failed: Set<String>, completed: Set<String>) -> Set<String> {
        autoPlay.filter { name in
            if nowRunning.contains(name) || completed.contains(name) { return true }
            if failed.contains(name) || failed.contains(name + " (refused)") { return false }
            return !previouslyRunning.contains(name) || sources[name] != nil
        }
    }

    /// Names in `previouslyRunning` that have disappeared from `nowRunning`
    /// AND appear in `known` (the completed-morph dict). Names that dropped out
    /// of running but are NOT in `known` ended with an error or cancellation.
    ///
    /// Pure static so it is unit-testable without an engine instance.
    static func completedMorphs(previouslyRunning: Set<String>,
                                nowRunning: Set<String>,
                                known: [String: String]) -> [String] {
        previouslyRunning
            .filter { !nowRunning.contains($0) && known[$0] != nil }
            .sorted()
    }

    // Live scrub: clamp, set immediately for snappy UI, throttle the core call.
    func scrub(to frame: Int) {
        let f = max(1, min(frame, max(playback.frameCount, 1)))
        isScrubbing = true
        playback.currentFrame = f
        scrubReleaseWork?.cancel()
        guard f != lastScrubFrame else { return }
        lastScrubFrame = f
        movieCmd("frame(\(f))")
        // Paused-scrub redraw: without an active mplay the on-demand gate can
        // swallow the frame change once a movie exists, so nudge one repaint
        // (issue #132). Harmless while playing (already redrawing every tick).
        requestViewportRedraw()
    }

    // Drag ended: commit the final frame and release the scrub lock after a
    // beat so the ~poll can resume mirroring core state without yanking.
    func endScrub() {
        let work = DispatchWorkItem { [weak self] in
            self?.isScrubbing = false
            self?.lastScrubFrame = -1
        }
        scrubReleaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func setMovieFPS(_ fps: Double) {
        let f = max(0.1, fps)
        playback.movieFPS = f
        movieCmd("set('movie_fps', \(f))")
    }

    func setMovieLoop(_ on: Bool) {
        playback.movieLoop = on
        movieCmd("set('movie_loop', \(on ? 1 : 0))")
    }

    func setShowFrameRate(_ on: Bool) {
        movieCmd("set('show_frame_rate', \(on ? 1 : 0))")
    }

    // Reset the whole movie timeline (clear mset/mview) and rewind.
    func clearMovie() {
        runPython("from pymol import appkit_movie as _am\n_am.reset_movie()")
        cameraKeyframes.removeAll()
        sceneMarkers.removeAll()
    }

    // Create a blank movie canvas of `seconds` (at the current fps) so camera
    // keyframes have a timeline to sit on. mset defines the frame count; every
    // frame shows state 1 (a camera-only movie). Rewinds and clears any manual
    // keyframes from a previous composition.
    func newTimeline(seconds: Double) {
        let frames = max(2, Int((seconds * max(playback.movieFPS, 1)).rounded()))
        runPython("from pymol import appkit_movie as _am\n_am.new_timeline(\(frames))")
        cameraKeyframes.removeAll()
        sceneMarkers.removeAll()
        // Reflect the new canvas immediately — the ~10/s playback poll would
        // otherwise lag a beat, leaving the ruler/scrubber (and a following
        // captureKeyframe, which reads currentFrame) on the old length.
        playback.frameCount = frames
        playback.currentFrame = 1
    }

    // Author a movie via the high-level builders (appkit_movie.make_movie).
    // kind: roll | rock | nutate | state_loop | state_sweep | scenes.
    func buildMovie(kind: String, duration: Double = 12, angle: Double = 30,
                    axis: String = "y", loop: Bool = true, factor: Int = 1, pause: Double = 2,
                    scenes: [String]? = nil) {
        var args = "kind='\(kind)', duration=\(duration), angle=\(angle), axis='\(axis)', "
            + "loop=\(loop ? 1 : 0), factor=\(factor), pause=\(pause)"
        if let s = scenes {
            let list = s.map { "'\($0.replacingOccurrences(of: "'", with: ""))'" }
                .joined(separator: ", ")
            args += ", scenes=[\(list)]"
        }
        runPython("from pymol import appkit_movie as _am\n_am.make_movie(\(args))")
        // The template owns the whole timeline (its own mview keyframes); drop any
        // manual camera keyframes / scene markers so the tracks don't show stale ones.
        cameraKeyframes.removeAll()
        sceneMarkers.removeAll()
    }

    // Append a template to the END of the timeline (compose by stacking). Mirrors
    // appkit_movie.append_template's DETERMINISTIC frame placement so the tracks
    // reflect the appended camera keyframes / scene markers immediately — keep the
    // two frame formulas in sync. kind: roll | rock | scenes | state_loop | state_sweep.
    func appendTemplate(kind: String, duration: Double = 8, axis: String = "y",
                        angle: Double = 30, secondsPerScene: Double = 4,
                        scenes: [String]? = nil, factor: Int = 1) {
        let fps = max(playback.movieFPS, 1)
        let start = playback.frameCount <= 1 ? 0 : playback.frameCount
        let names = scenes ?? sceneNames
        var args = "kind='\(kind)', duration=\(duration), axis='\(axis)', angle=\(angle), "
            + "seconds_per_scene=\(secondsPerScene), factor=\(factor)"
        if kind == "scenes" {
            let list = names.map { "'\($0.replacingOccurrences(of: "'", with: ""))'" }
                .joined(separator: ", ")
            args += ", scenes=[\(list)]"
        }
        runPython("from pymol import appkit_movie as _am\n_am.append_template(\(args))")

        switch kind {
        case "roll", "rock":
            let n = max(2, Int((duration * fps).rounded()))
            let fr = kind == "roll"
                ? [start + 1, start + 1 + n / 3, start + 1 + 2 * n / 3, start + n]
                : [start + 1, start + 1 + n / 4, start + 1 + 3 * n / 4, start + n]
            for f in fr where !cameraKeyframes.contains(f) { cameraKeyframes.append(f) }
            cameraKeyframes.sort()
            playback.frameCount = start + n
        case "scenes":
            let per = max(2, Int((secondsPerScene * fps).rounded()))
            for (i, nm) in names.enumerated() {
                let f = start + 1 + i * per
                sceneMarkers.removeAll { $0.frame == f }
                sceneMarkers.append(SceneMarker(frame: f, name: nm))
            }
            sceneMarkers.sort { $0.frame < $1.frame }
            playback.frameCount = start + per * max(names.count, 1)
        default:
            break   // state_loop / state_sweep: no markers; the poll syncs frameCount
        }
        playback.currentFrame = 1
    }

    // Store a camera keyframe at the current frame + interpolate (mview).
    // `linear` picks linear interpolation between keyframes instead of the default
    // eased (smooth) motion. Tracks the frame in cameraKeyframes for the timeline.
    func captureKeyframe(linear: Bool = false) {
        runPython("from pymol import appkit_movie as _am\n_am.capture_keyframe(linear=\(linear ? 1 : 0))")
        let f = playback.currentFrame
        if !cameraKeyframes.contains(f) {
            cameraKeyframes.append(f)
            cameraKeyframes.sort()
        }
    }

    // Remove the camera keyframe stored at `frame` and re-interpolate the rest.
    func deleteKeyframe(at frame: Int, linear: Bool = false) {
        runPython("from pymol import appkit_movie as _am\n"
            + "_am.clear_keyframe(\(frame), linear=\(linear ? 1 : 0))")
        cameraKeyframes.removeAll { $0 == frame }
    }

    // Recall a saved scene (camera + reps + visibility). Injection-safe (base64).
    func recallScene(_ name: String) {
        guard !name.isEmpty else { return }
        let b64 = Data(name.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import cmd as _c\n"
            + "_c.scene(_b64.b64decode('\(b64)').decode('utf-8'), 'recall')")
    }

    // Per-scene management for the scene chips' long-press menu. Injection-safe.
    // updateScene overwrites the named scene with the CURRENT view/reps.
    func updateScene(_ name: String) { sceneAction(name, "update") }
    func deleteScene(_ name: String) { sceneAction(name, "delete") }

    private func sceneAction(_ name: String, _ action: String) {
        guard !name.isEmpty else { return }
        let b64 = Data(name.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import cmd as _c\n"
            + "_c.scene(_b64.b64decode('\(b64)').decode('utf-8'), '\(action)')")
    }

    // The (old, new) names of a `SCENERENAME:<b64 old>:<b64 new>` feedback
    // line (raymol_scenes._emit_rename, #655), or nil for any other line.
    static func sceneRenameEvent(_ line: String) -> (String, String)? {
        guard line.hasPrefix("SCENERENAME:") else { return nil }
        let parts = line.dropFirst("SCENERENAME:".count).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let a = Data(base64Encoded: String(parts[0])), let b = Data(base64Encoded: String(parts[1])),
              let old = String(data: a, encoding: .utf8), let new = String(data: b, encoding: .utf8),
              !old.isEmpty, !new.isEmpty else { return nil }
        return (old, new)
    }

    // MARK: Timeline in the session (#901)
    //
    // The lane as plain JSON items, the shape appkit_movie stages and writes
    // under `raymol_timeline`. Views stay in Python, keyed by the camera ids.
    struct TimelineRecord: Codable, Equatable {
        struct States: Codable, Equatable {
            var objects: [String]?
            var mode: String
            var first: Int
            var last: Int
            var seconds: Double
            // A morph clip's stride (StatesSpec.morphStride): first/last are then
            // model indices. Absent for a plain clip (nil is not encoded) and in
            // sessions saved before morph clips; a value below 1 reads as absent.
            var morphStride: Int?
        }
        var id: String
        var kind: String              // camera | scene | states
        var scene: String?
        var states: States?
        var seconds: Double
        var linear: Bool
        var pinnedState: Int?
        var atFrame: Int?
    }

    static func timelineRecords(_ items: [TimelineItem]) -> [TimelineRecord] {
        items.map { it in
            var r = TimelineRecord(id: it.id.uuidString, kind: "camera",
                                   seconds: it.transition.seconds, linear: it.transition.linear,
                                   pinnedState: it.pinnedState, atFrame: it.atFrame)
            switch it.kind {
            case .camera: break
            case .scene(let name):
                r.kind = "scene"; r.scene = name
            case .states(let spec):
                r.kind = "states"
                r.states = .init(objects: spec.objects, mode: spec.mode.rawValue,
                                 first: spec.firstModel, last: spec.lastModel,
                                 seconds: spec.durationSeconds,
                                 morphStride: Self.positiveStride(spec.morphStride))
            }
            return r
        }
    }

    // A morph stride that can map models to states, else nil (a plain clip).
    private static func positiveStride(_ stride: Int?) -> Int? {
        guard let s = stride, s > 0 else { return nil }
        return s
    }

    // The lane a session's records describe. A record this build cannot read
    // (bad id, unknown kind) is dropped rather than failing the whole lane.
    static func timelineItems(from records: [TimelineRecord]) -> [TimelineItem] {
        records.compactMap { r in
            guard let id = UUID(uuidString: r.id) else { return nil }
            let kind: TimelineItem.Kind
            switch r.kind {
            case "camera": kind = .camera
            case "scene":
                guard let name = r.scene, !name.isEmpty else { return nil }
                kind = .scene(name: name)
            case "states":
                guard let st = r.states else { return nil }
                kind = .states(StatesSpec(objects: st.objects,
                                          mode: StatesMode(rawValue: st.mode) ?? .sweep,
                                          firstModel: st.first, lastModel: st.last,
                                          durationSeconds: st.seconds,
                                          morphStride: Self.positiveStride(st.morphStride)))
            default: return nil
            }
            return TimelineItem(id: id, kind: kind,
                                transition: Transition(seconds: r.seconds, linear: r.linear),
                                pinnedState: r.pinnedState, atFrame: r.atFrame)
        }
    }

    // The lane and untracked-movie flag appkit_movie._emit_timeline writes to
    // the `pymol_timeline` channel (announced by `TIMELINE:ready`: the payload
    // would overflow PyMOL's ~1 KB feedback line). nil when it does not decode.
    static func timelineRestorePayload(_ data: Data) -> (items: [TimelineItem], untrackedMovie: Bool)? {
        struct Payload: Decodable { var items: [TimelineRecord]; var untrackedMovie: Bool }
        guard let p = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        return (timelineItems(from: p.items), p.untrackedMovie)
    }

    // Hand the lane to appkit_movie for the next session save.
    private func stageTimeline() {
        guard isReady, let data = try? JSONEncoder().encode(Self.timelineRecords(timelineItems)) else { return }
        runPython("import base64 as _b64\nfrom pymol import appkit_movie as _am\n"
            + "_am.stage_timeline(_b64.b64decode('\(data.base64EncodedString())').decode('utf-8'))")
    }

    // A session load replaced the lane. The core movie it describes came with
    // the .pse, so nothing is rebuilt here.
    private func applyRestoredTimeline(_ items: [TimelineItem], untrackedMovie: Bool) {
        pendingTimelineAdd = nil
        self.untrackedMovie = untrackedMovie && items.isEmpty
        timelineItems = items
    }

    // True when `add` must wait for the user to agree to replace an untracked
    // movie; the Timeline add actions return early then and run again from
    // confirmMovieReplace.
    private func holdForUntrackedMovie(_ add: @escaping () -> Void) -> Bool {
        guard untrackedMovie, timelineItems.isEmpty else { return false }
        pendingTimelineAdd = add
        return true
    }

    func confirmMovieReplace() {
        let add = pendingTimelineAdd
        pendingTimelineAdd = nil
        untrackedMovie = false
        add?()
    }

    // The Timeline after renaming scene `old` to `new` (#655): every scene item
    // naming `old` now names `new`; everything else (ids, transitions, other
    // kinds) is unchanged. renameScene applies it so the next rebuildMovie does
    // not reference a scene that no longer exists. Pure, for tests.
    static func renamingScene(in items: [TimelineItem], from old: String, to new: String) -> [TimelineItem] {
        items.map { item in
            guard case .scene(let name) = item.kind, name == old else { return item }
            var updated = item
            updated.kind = .scene(name: new)
            return updated
        }
    }

    func renameScene(_ name: String, to newName: String) {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !n.isEmpty, n != name else { return }
        let b = Data(name.utf8).base64EncodedString()
        let nb = Data(n.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import cmd as _c\n"
            + "_c.scene(_b64.b64decode('\(b)').decode('utf-8'), 'rename', "
            + "new_key=_b64.b64decode('\(nb)').decode('utf-8'))")
        // The core re-keyed the authored movie (raymol_scene_anim.rename_scene),
        // so only the Timeline's own copy of the name changes here: no rebuild.
        let updated = Self.renamingScene(in: timelineItems, from: name, to: n)
        if updated != timelineItems {
            timelineItems = updated
        }
    }

    // Move the playhead to `frame` and commit (for tapping a keyframe/ruler in
    // the timeline). Wraps the scrub + release pair used by the transport.
    func seek(to frame: Int) {
        scrub(to: frame)
        endScrub()
    }

    // Re-ease the stored camera keyframes when the timeline's Smooth/Linear
    // control changes. Uses 'reinterpolate' (redoes every segment) — plain
    // 'interpolate' only fills un-interpolated gaps, so it wouldn't change the
    // easing of keyframes already interpolated. power/linear = 1.0 gives
    // constant-speed straight motion; 0.0 gives eased, curved motion.
    func setInterpolation(linear: Bool) {
        let v = linear ? "1.0" : "0.0"
        movieCmd("mview('reinterpolate', power=\(v), linear=\(v))")
    }

    // MARK: - Timeline drag-and-drop (re-time keyframes, place/move scenes)

    // Nearest frame to `target` (clamped to the movie) not already holding a
    // keyframe — enforces one keyframe per frame across BOTH tracks. `excluding`
    // is the frame being moved, so a marker doesn't collide with itself.
    private func freeFrame(near target: Int, excluding: Int? = nil) -> Int {
        let count = max(playback.frameCount, 1)
        let clamped = min(max(target, 1), count)
        var occupied = Set(cameraKeyframes)
        occupied.formUnion(sceneMarkers.map { $0.frame })
        if let e = excluding { occupied.remove(e) }
        if !occupied.contains(clamped) { return clamped }
        var lo = clamped - 1, hi = clamped + 1      // search outward for a gap
        while lo >= 1 || hi <= count {
            if hi <= count && !occupied.contains(hi) { return hi }
            if lo >= 1 && !occupied.contains(lo) { return lo }
            lo -= 1; hi += 1
        }
        return clamped                               // movie full — give up
    }

    // Place a saved scene as a time-positioned marker at `frame` (drag from the
    // palette / tap-to-drop). The marker doubles as a camera keyframe, so the
    // view flies between scenes while reps cut. Injection-safe (base64 name).
    func placeScene(_ name: String, at frame: Int, linear: Bool = false) {
        guard !name.isEmpty, playback.frameCount > 1 else { return }
        let f = freeFrame(near: frame)
        let b64 = Data(name.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import appkit_movie as _am\n"
            + "_am.place_scene(\(f), _b64.b64decode('\(b64)').decode('utf-8'), linear=\(linear ? 1 : 0))")
        sceneMarkers.removeAll { $0.frame == f }
        sceneMarkers.append(SceneMarker(frame: f, name: name))
        sceneMarkers.sort { $0.frame < $1.frame }
    }

    // Re-time a plain camera keyframe (drag a diamond) from `old` to `new`.
    func moveKeyframe(from old: Int, to new: Int, linear: Bool = false) {
        let n = freeFrame(near: new, excluding: old)
        guard n != old else { return }
        runPython("from pymol import appkit_movie as _am\n_am.move_keyframe(\(old), \(n), linear=\(linear ? 1 : 0))")
        cameraKeyframes.removeAll { $0 == old }
        if !cameraKeyframes.contains(n) { cameraKeyframes.append(n) }
        cameraKeyframes.sort()
    }

    // Re-time a scene marker (drag a scene chip along the lane) from `old` to `new`.
    func moveSceneMarker(_ name: String, from old: Int, to new: Int, linear: Bool = false) {
        let n = freeFrame(near: new, excluding: old)
        guard n != old else { return }
        let b64 = Data(name.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import appkit_movie as _am\n"
            + "_am.move_scene_marker(\(old), _b64.b64decode('\(b64)').decode('utf-8'), \(n), linear=\(linear ? 1 : 0))")
        sceneMarkers.removeAll { $0.frame == old || $0.frame == n }
        sceneMarkers.append(SceneMarker(frame: n, name: name))
        sceneMarkers.sort { $0.frame < $1.frame }
    }

    // Delete a scene marker (long-press). Clears its mview keyframe.
    func deleteSceneMarker(at frame: Int, linear: Bool = false) {
        runPython("from pymol import appkit_movie as _am\n"
            + "_am.clear_keyframe(\(frame), linear=\(linear ? 1 : 0))")
        sceneMarkers.removeAll { $0.frame == frame }
    }

    // MARK: - Unified timeline track ops
    //
    // The docked TimelinePanel's single lane. Every mutation ends in
    // rebuildMovie(), which recomputes frames from the transition durations and
    // rebuilds the entire core movie from `timelineItems` (Swift is the source
    // of truth). Camera views live in appkit_movie._views, keyed by item UUID.

    // Cumulative 1-based frame of each item, derived from the transition
    // durations: item[0] sits at frame 1 (its inbound transition is ignored);
    // each later item is `transition.seconds` (× fps) past the previous, forced
    // strictly increasing so mview keyframes never collide. [] when empty.
    // Each item's (startFrame, endFrame). Camera/scene are zero-width points
    // (end == start); a states clip occupies its own span (end = start + its
    // duration × fps), so later items begin after it.
    func itemSpans() -> [(start: Int, end: Int)] {
        guard !timelineItems.isEmpty else { return [] }
        let fps = max(playback.movieFPS, 1)
        var out = [(start: Int, end: Int)](repeating: (1, 1), count: timelineItems.count)
        var acc = 0.0
        var lastSeqEnd = 0
        var seenSeq = false
        for (i, it) in timelineItems.enumerated() {
            // Positioned items (a camera dropped at the playhead) sit at their
            // absolute frame and don't participate in the sequential layout.
            if let af = it.atFrame {
                out[i] = (max(1, af), max(1, af)); continue
            }
            let start: Int
            if !seenSeq {
                start = 1; seenSeq = true
            } else {
                acc += max(it.transition.seconds, 0.1)
                start = max(lastSeqEnd + 1, 1 + Int((acc * fps).rounded()))
            }
            var end = start
            if case .states(let spec) = it.kind {
                end = start + max(1, Int((spec.durationSeconds * fps).rounded()))
            }
            out[i] = (start, end); lastSeqEnd = end
        }
        return out
    }

    func itemFrames() -> [Int] { itemSpans().map { $0.start } }

    var timelineTotalFrames: Int { itemSpans().map { $0.end }.max() ?? 1 }

    // Rebuild the whole core movie from `timelineItems`. Serializes an ordered
    // spec (camera → UUID into _views; scene → base64 name) with each item's
    // inbound-transition easing, base64-wrapped so scene names / JSON can't break
    // the Python literal. Mirrors playback.frameCount immediately (the ~10/s poll
    // would otherwise lag the ruler a beat).
    func rebuildMovie() {
        guard isReady else { return }
        if timelineItems.isEmpty {
            // "[]" → clears the movie (see appkit_movie.rebuild).
            runPython("from pymol import appkit_movie as _am\n_am.rebuild('W10=')")
            playback.frameCount = 1
            playback.currentFrame = 1
            return
        }
        let spans = itemSpans()
        var parts: [String] = []
        for (i, it) in timelineItems.enumerated() {
            let (start, end) = spans[i]
            let ease = it.transition.linear
                ? "\"power\":1.0,\"linear\":1"
                : "\"power\":0.0,\"linear\":0"
            switch it.kind {
            case .camera:
                var s = "{\"frame\":\(start),\"cam\":\"\(it.id.uuidString)\",\(ease)"
                if let ps = it.pinnedState { s += ",\"state\":\(ps)" }
                parts.append(s + "}")
            case .scene(let name):
                let b64 = Data(name.utf8).base64EncodedString()
                var s = "{\"frame\":\(start),\"scene\":\"\(b64)\",\(ease)"
                if let ps = it.pinnedState { s += ",\"state\":\(ps)" }
                parts.append(s + "}")
            case .states(let spec):
                let objs = spec.objects.map {
                    "[" + $0.map { "\"\($0)\"" }.joined(separator: ",") + "]"
                } ?? "null"
                // Morph clips (morphStride != nil, single named object): remap
                // model indices to absolute states using the current stride so a
                // re-morph with different framesPerModel keeps the same models.
                var first = spec.firstModel, last = spec.lastModel
                if spec.morphStride != nil,
                   let name = spec.objects?.first,
                   spec.objects?.count == 1 {
                    let r = Self.statesClipRange(spec: spec, models: statesClipModels(spec),
                                                 currentStride: morphSpecs[name]?.framesPerModel)
                    first = r.first; last = r.last
                }
                parts.append("{\"frame\":\(start),\"end\":\(end),\"states\":1,"
                    + "\"objects\":\(objs),\"mode\":\"\(spec.mode.rawValue)\","
                    + "\"first\":\(first),\"last\":\(last)}")
            }
        }
        let json = "[" + parts.joined(separator: ",") + "]"
        let jb64 = Data(json.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import appkit_movie as _am\n"
            + "_am.rebuild(_b64.b64decode('\(jb64)').decode('utf-8'))")
        playback.frameCount = timelineTotalFrames
        playback.currentFrame = 1
    }

    // Multi-state objects currently loaded (name, state count), and the max — used
    // by the timeline to represent a bare ensemble and to target "Play models".
    func multiStateObjects() -> [(name: String, count: Int)] {
        objects.filter { $0.stateCount > 1 }.map { ($0.name, $0.stateCount) }
    }
    var maxStateCount: Int { objects.map { $0.stateCount }.max() ?? 1 }

    /// Models a states clip counts over (its lane label's range suffix and, for a
    /// morph clip, the model → state mapping): a morph clip's source models, a
    /// single object's states, otherwise the most states of any object.
    func statesClipModels(_ spec: StatesSpec) -> Int {
        guard let objs = spec.objects, objs.count == 1 else { return maxStateCount }
        let name = objs[0]
        let counts = Dictionary(objects.map { ($0.name, $0.stateCount) },
                                uniquingKeysWith: { a, _ in a })
        if let stride = spec.morphStride {
            return Self.morphClipModels(name: name,
                                        stride: morphSpecs[name]?.framesPerModel ?? stride,
                                        morphSources: morphSources, stateCounts: counts)
        }
        return counts[name] ?? maxStateCount
    }

    /// Models in a morph clip's object: its source's states when this session built
    /// it (`morphSources`), else its own states ÷ `stride` (a morph restored from a
    /// session, or one still building), at least 1.
    static func morphClipModels(name: String, stride: Int, morphSources: [String: String],
                                stateCounts: [String: Int]) -> Int {
        if let src = morphSources[name], let n = stateCounts[src] { return n }
        let s = max(stride, 1)
        return max(1, (stateCounts[name] ?? s) / s)
    }

    /// A states clip's lane label and glyph: its object ("N objects", or "N models"
    /// for all), a "3–7" suffix only when it plays a subset of its `models`, and the
    /// `repeat` glyph for a Loop or a morph clip (spec §5.7), `film.stack` otherwise.
    static func statesClipLabel(_ spec: StatesSpec, models: Int) -> (text: String, glyph: String) {
        let who = spec.objects.map { $0.count == 1 ? $0[0] : "\($0.count) objects" }
            ?? "\(models) models"
        let subset = spec.firstModel > 1 || (spec.lastModel > 0 && spec.lastModel < models)
        let suffix = subset
            ? " \(spec.firstModel)–\(spec.lastModel > 0 ? spec.lastModel : models)" : ""
        let glyph = spec.mode == .loop || spec.morphStride != nil ? "repeat" : "film.stack"
        return (who + suffix, glyph)
    }

    /// The objects the lane's states clips name that a poll found not loaded
    /// (`absent`), and those that count as missing: absent in this poll AND the
    /// previous one (`previouslyAbsent`). One poll's payload can be older than the
    /// lane it is applied to, since a clip added (or a session restored) between
    /// the poll's gathering and its arrival is checked against the old object
    /// list; a smooth Add's morph, created with its clip, must not flash as missing.
    static func clipObjectsPoll(items: [TimelineItem], loaded: Set<String>,
                                previouslyAbsent: Set<String>)
        -> (absent: Set<String>, missing: Set<String>) {
        var named = Set<String>()
        for item in items {
            if case .states(let spec) = item.kind, let objs = spec.objects {
                named.formUnion(objs)
            }
        }
        let absent = named.subtracting(loaded)
        return (absent, absent.intersection(previouslyAbsent))
    }

    /// The panel poll's half of `missingClipObjects` (main queue): `loaded` is the
    /// poll's object list.
    func applyClipObjectPoll(loaded: Set<String>) {
        let poll = Self.clipObjectsPoll(items: timelineItems, loaded: loaded,
                                        previouslyAbsent: absentClipObjects)
        absentClipObjects = poll.absent
        if missingClipObjects != poll.missing { missingClipObjects = poll.missing }
    }

    /// The objects `spec` names that are missing, in its order: not loaded by the
    /// last two polls, and not in the object list now.
    func statesClipMissing(_ spec: StatesSpec) -> [String] {
        guard let objs = spec.objects, !missingClipObjects.isEmpty else { return [] }
        let loaded = Set(objects.map(\.name))
        return objs.filter { missingClipObjects.contains($0) && !loaded.contains($0) }
    }

    /// A morph clip's source object, when its name follows `<source>_morph[N]`
    /// and that source is loaded (`MorphSettings.conventionalSource`): the clip's
    /// own record carries no source, and a morph a session saved unfinished comes
    /// back without its registry entry.
    static func morphClipSource(_ spec: StatesSpec, loaded: [String]) -> String? {
        guard spec.morphStride != nil, let objs = spec.objects, objs.count == 1 else { return nil }
        return MorphSettings.conventionalSource(of: objs[0], existing: loaded)
    }

    /// The lane caption of a states clip that plays nothing because objects it
    /// names (`missing`, in its order) are not loaded, or nil when none is. A
    /// morph clip was not built (saved while its morph was being built, or the
    /// morph was cancelled or deleted): morphing its source fills it.
    static func statesClipMissingNote(_ spec: StatesSpec, missing: [String],
                                      loaded: [String]) -> String? {
        guard !missing.isEmpty else { return nil }
        if spec.morphStride != nil, let objs = spec.objects, objs.count == 1 {
            let source = morphClipSource(spec, loaded: loaded) ?? "its source"
            return "not built · morph \(source) to fill"
        }
        if let objs = spec.objects, objs.count == 1 { return "not loaded" }
        return missing.joined(separator: ", ") + " not loaded"
    }

    /// The forms a states clip's caption takes in the lane, widest first; the
    /// lane draws the first that fits the part of the clip on screen (a
    /// ViewThatFits in `StatesClipCaption`), else the last, truncated. A clip
    /// that plays nothing: "label — note", then "label — reason" (the note up to
    /// its " · ", "not built" for a morph clip), then the reason alone (the lane
    /// draws the ⚠ glyph before it), so the reason is what stays readable. The
    /// remedy ("morph 2kpo to fill") stays in the tooltip and in the context
    /// menu, which also offers the Build action. A clip that plays: its label.
    static func statesClipCaptions(label: String, note: String?) -> [String] {
        guard let note else { return [label] }
        let reason = note.components(separatedBy: " · ").first ?? note
        var forms = ["\(label) — \(note)"]
        if reason != note { forms.append("\(label) — \(reason)") }
        forms.append(reason)
        return forms
    }

    /// The least of a states clip on screen its caption lays out in: the
    /// caption's leading padding, the ⚠ glyph and an ellipsis. Less is a sliver.
    static let statesClipCaptionMinWidth: CGFloat = 26

    /// The part of a states clip's block the lane shows, as `x` from the block's
    /// leading edge and `width`: where its caption is laid out, leading-aligned
    /// (the lane adds its padding), so a clip longer than the lane, or one
    /// scrolled past its start, still shows its ⚠ and the start of its text.
    /// All in lane (content) coordinates: the block spans `blockX` +
    /// `blockWidth`, the lane shows `visibleX` + `visibleWidth`. A block with
    /// nothing on screen, or less than `minWidth` of it, gets its whole width,
    /// as before: a caption laid out in a sliver of the block's tail would run
    /// past the block's end, over the next item.
    static func statesClipVisibleSpan(blockX: CGFloat, blockWidth: CGFloat,
                                      visibleX: CGFloat, visibleWidth: CGFloat,
                                      minWidth: CGFloat = statesClipCaptionMinWidth)
        -> (x: CGFloat, width: CGFloat) {
        let lo = max(blockX, visibleX)
        let hi = min(blockX + blockWidth, visibleX + visibleWidth)
        guard hi > lo, hi - lo >= minWidth else { return (0, blockWidth) }
        return (lo - blockX, hi - lo)
    }

    /// Fill a morph clip whose object is not loaded: morph its source into the
    /// clip's object at the clip's own stride, so its model indices play the
    /// states they were saved for. The other settings are the Morph sheet's last
    /// ones, with loop on (a Play-models morph is always a loop). The completion
    /// rebuilds the movie, as for any morph a clip names. No-op without a loaded
    /// source.
    func fillMorphClip(_ spec: StatesSpec) {
        guard let stride = spec.morphStride, let name = spec.objects?.first,
              let source = Self.morphClipSource(spec, loaded: objects.map(\.name))
        else { return }
        var settings = MorphSettings.load()
        settings.framesPerModel = stride
        settings.loop = true
        morph(source: source, settings: settings, autoPlay: false, name: name)
    }

    // Convert a StatesSpec's model window to absolute PyMOL state numbers.
    //
    // When `spec.morphStride` is nil the clip is a plain states clip and the
    // spec's firstModel/lastModel values are returned unchanged (byte-identical
    // JSON). When morphStride is set the clip was authored for a morph object;
    // model indices are mapped to absolute states using the CURRENT stride
    // (currentStride) — or the recorded stride (morphStride) when the morph is
    // no longer loaded — so a re-morph with different framesPerModel still plays
    // the intended models.
    static func statesClipRange(
        spec: StatesSpec,
        models: Int,
        currentStride: Int?
    ) -> (first: Int, last: Int) {
        guard let morphStride = spec.morphStride else {
            return (spec.firstModel, spec.lastModel)
        }
        let stride = currentStride ?? morphStride
        return MorphClipMapping.absoluteRange(
            firstModel: spec.firstModel,
            lastModel: spec.lastModel,
            models: models,
            stride: stride
        )
    }

    // Append a "Play models" states clip (sweeps a model range over `seconds`).
    // morphStride: when non-nil, firstModel/lastModel are logical model indices
    // for the named morph object; they are remapped to absolute states at each
    // rebuild using the morph's current framesPerModel.
    func appendStatesClip(objects: [String]? = nil, mode: StatesMode = .sweep,
                          firstModel: Int = 1, lastModel: Int = 0, seconds: Double = 4.0,
                          morphStride: Int? = nil) {
        guard isReady else { return }
        if holdForUntrackedMovie({ [weak self] in
            self?.appendStatesClip(objects: objects, mode: mode, firstModel: firstModel,
                                   lastModel: lastModel, seconds: seconds,
                                   morphStride: morphStride)
        }) { return }
        var spec = StatesSpec(objects: objects, mode: mode,
                              firstModel: firstModel, lastModel: lastModel, durationSeconds: seconds)
        spec.morphStride = morphStride
        timelineItems.append(TimelineItem(kind: .states(spec)))
        rebuildMovie()
    }

    // The Play-models sheet's Add (morph spec §5.7): submit the morph the plan
    // names (Python reuses a matching one), append its clip, remember the sheet's
    // settings. Over an untracked movie the three wait together for the replace
    // prompt (#901), so Cancel there starts no morph and stores nothing.
    func addPlayModelsClip(_ plan: MorphMovie.AddPlan, mode: StatesMode,
                           firstModel: Int, lastModel: Int, seconds: Double) {
        guard isReady else { return }
        if holdForUntrackedMovie({ [weak self] in
            self?.addPlayModelsClip(plan, mode: mode, firstModel: firstModel,
                                    lastModel: lastModel, seconds: seconds)
        }) { return }
        if let m = plan.morph {
            morph(source: m.source, settings: m.settings, autoPlay: false,
                  reuse: true, name: m.name, target: m.target)
        }
        appendStatesClip(objects: plan.objects, mode: mode, firstModel: firstModel,
                         lastModel: lastModel, seconds: seconds, morphStride: plan.morphStride)
        plan.save?.save()
    }

    // Re-position a frame-anchored camera item (dragged along the lane).
    func setItemAtFrame(_ id: UUID, _ frame: Int) {
        guard let i = timelineItems.firstIndex(where: { $0.id == id }),
              timelineItems[i].atFrame != nil else { return }
        timelineItems[i].atFrame = max(1, frame)
        rebuildMovie()
    }

    // True when the lane has a "Play models" clip (camera keyframes then anchor to
    // the playhead so they can be placed within the clip's span).
    var hasStatesClip: Bool {
        timelineItems.contains { if case .states = $0.kind { return true } else { return false } }
    }

    // Pin (or clear) the coordinate state a camera/scene item holds.
    func setItemPinnedState(_ id: UUID, _ state: Int?) {
        guard let i = timelineItems.firstIndex(where: { $0.id == id }) else { return }
        timelineItems[i].pinnedState = state
        rebuildMovie()
    }

    // Update a states clip's spec (mode / duration / objects) in place.
    func updateStatesClip(_ id: UUID, _ spec: StatesSpec) {
        guard let i = timelineItems.firstIndex(where: { $0.id == id }) else { return }
        timelineItems[i].kind = .states(spec)
        rebuildMovie()
    }

    // Drop all movie authoring so a multi-state object plays its raw models again.
    func resetToPlainEnsemble() {
        guard isReady else { return }
        timelineItems.removeAll()
        untrackedMovie = false
        runPython("from pymol import appkit_movie as _am\n_am.reset_ensemble()")
        playback.frameCount = max(maxStateCount, 1)
        playback.currentFrame = 1
    }

    // Append a camera keyframe of the CURRENT view to the end of the lane.
    func captureCameraItem() {
        guard isReady else { return }
        if holdForUntrackedMovie({ [weak self] in self?.captureCameraItem() }) { return }
        // With a "Play models" clip present, anchor the keyframe at the current
        // playhead so it can be dropped WITHIN the clip's span (camera moves while
        // the models cycle). Otherwise append sequentially as before.
        let at = hasStatesClip ? max(1, playback.currentFrame) : nil
        let item = TimelineItem(kind: .camera, atFrame: at)
        runPython("from pymol import appkit_movie as _am\n_am.capture_view('\(item.id.uuidString)')")
        timelineItems.append(item)
        rebuildMovie()
        seekToItem(item.id)
    }

    // Append a scene marker (from the palette) to the end of the lane. The
    // camera flies into the scene and its reps cut in at playback.
    func appendSceneItem(_ name: String) {
        guard isReady, !name.isEmpty else { return }
        if holdForUntrackedMovie({ [weak self] in self?.appendSceneItem(name) }) { return }
        let item = TimelineItem(kind: .scene(name: name))
        timelineItems.append(item)
        rebuildMovie()
        seekToItem(item.id)
    }

    // Reorder: move the item at `from` to final index `to` (drag past a
    // neighbor). Ripples all frames + one rebuild.
    func moveItem(from: Int, to: Int) {
        guard timelineItems.indices.contains(from) else { return }
        let clamped = min(max(to, 0), timelineItems.count - 1)
        guard from != clamped else { return }
        let it = timelineItems.remove(at: from)
        timelineItems.insert(it, at: clamped)
        rebuildMovie()
    }

    func deleteItem(_ id: UUID) {
        guard let idx = timelineItems.firstIndex(where: { $0.id == id }) else { return }
        let it = timelineItems.remove(at: idx)
        if case .camera = it.kind {
            runPython("from pymol import appkit_movie as _am\n_am.forget_view('\(id.uuidString)')")
        }
        rebuildMovie()
    }

    // Edit the transition INTO `id` (duration + easing) — the long-press config.
    func setTransition(_ id: UUID, seconds: Double, linear: Bool) {
        guard let idx = timelineItems.firstIndex(where: { $0.id == id }) else { return }
        timelineItems[idx].transition = Transition(seconds: seconds, linear: linear)
        rebuildMovie()
    }

    func frameForItem(_ id: UUID) -> Int? {
        guard let idx = timelineItems.firstIndex(where: { $0.id == id }) else { return nil }
        let frames = itemFrames()
        return frames.indices.contains(idx) ? frames[idx] : nil
    }

    func seekToItem(_ id: UUID) {
        if let f = frameForItem(id) { seek(to: f) }
    }

    // Append a camera Roll/Rock as a run of 4 camera items joined by equal
    // transitions that sum to `duration`. Python computes the waypoint views
    // (spin/rock around the current view) under Swift-generated UUIDs.
    func appendCameraTemplate(kind: String, duration: Double, axis: String, angle: Double) {
        guard isReady else { return }
        if holdForUntrackedMovie({ [weak self] in
            self?.appendCameraTemplate(kind: kind, duration: duration, axis: axis, angle: angle)
        }) { return }
        let count = 4
        let ids = (0..<count).map { _ in UUID() }
        let idsJSON = "[" + ids.map { "\"\($0.uuidString)\"" }.joined(separator: ",") + "]"
        let idsB64 = Data(idsJSON.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import appkit_movie as _am\n"
            + "_am.capture_template_views(_b64.b64decode('\(idsB64)').decode('utf-8'), "
            + "'\(kind)', axis='\(axis)', angle=\(angle))")
        let per = max(duration / Double(count - 1), 0.2)   // 3 gaps span the duration
        // A roll is one continuous spin: easing each 120° gap would slow the camera
        // to a near-stop at every waypoint (a 6x speed pulse). Rock keeps the ease,
        // since its waypoints are where the motion reverses.
        let linear = kind == "roll"
        for id in ids {
            timelineItems.append(TimelineItem(id: id, kind: .camera,
                                              transition: Transition(seconds: per, linear: linear)))
        }
        rebuildMovie()
    }

    // Append a scene marker per saved scene, each `secondsPerScene` apart.
    func appendScenesTemplate(secondsPerScene: Double, scenes: [String]? = nil) {
        guard isReady else { return }
        let names = scenes ?? sceneNames
        guard !names.isEmpty else { return }
        if holdForUntrackedMovie({ [weak self] in
            self?.appendScenesTemplate(secondsPerScene: secondsPerScene, scenes: scenes)
        }) { return }
        for nm in names {
            timelineItems.append(TimelineItem(kind: .scene(name: nm),
                                              transition: Transition(seconds: secondsPerScene, linear: false)))
        }
        rebuildMovie()
    }

    // Empty the unified lane and clear the core movie + stored views.
    func clearMovieItems() {
        guard isReady else { return }
        timelineItems.removeAll()
        untrackedMovie = false
        runPython("from pymol import appkit_movie as _am\n_am.forget_all_views()\n_am.reset_movie()")
        playback.frameCount = 1
        playback.currentFrame = 1
    }

    // MARK: - Selection builder support

    // Preview how many atoms a selection expression would match, without
    // creating a lasting selection. Emits SELPREVIEW:<n> (or :err). The caller
    // debounces. Uses a throwaway '_pv' selection.
    func previewSelection(_ expr: String) {
        // Pass the expression as base64 and decode in Python, so a selection
        // string containing quotes / ''' / backslashes can neither break the
        // literal nor inject code (the old strip-backslashes + r'''…''' was both
        // lossy and injectable via an embedded ''').
        let b64 = Data(expr.utf8).base64EncodedString()
        runPython(
            "import base64 as _b64\n"
            + "from pymol import cmd as _c\n"
            + "_e = _b64.b64decode('\(b64)').decode('utf-8')\n"
            + "try:\n"
            + "    _n = _c.select('_pv', _e)\n"
            + "    print('SELPREVIEW:%d' % int(_n))\n"
            + "    _c.delete('_pv')\n"
            + "except Exception:\n"
            + "    print('SELPREVIEW:err')")
    }

    // Create/overwrite a named selection and enable it.
    func createSelection(name: String, expr: String) {
        // base64 the name + expression (see previewSelection): injection-safe.
        let nb = Data(name.utf8).base64EncodedString()
        let eb = Data(expr.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import cmd as _c\n"
            + "_c.select(_b64.b64decode('\(nb)').decode('utf-8'), "
            + "_b64.b64decode('\(eb)').decode('utf-8'), enable=1)")
    }

    // Rename an object/selection.
    func renameObject(_ old: String, to newName: String) {
        guard !newName.isEmpty else { return }
        // base64 both names (see previewSelection): injection-safe. The C core
        // sanitizes the decoded name via ObjectMakeValidName.
        let ob = Data(old.utf8).base64EncodedString()
        let nb = Data(newName.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import cmd as _c\n"
            + "_c.set_name(_b64.b64decode('\(ob)').decode('utf-8'), "
            + "_b64.b64decode('\(nb)').decode('utf-8'))")
        // A player of `old` stops now, not at the next panel poll: its ticks
        // (`set state, k, old`) would still reach the renamed object when the
        // new name extends the old one (PyMOL matches an unambiguous name
        // prefix) and pin it again. AFTER set_name, which drops the pin the
        // ticks left while `old` is still in appkit_movie's registry.
        stopObjectStates(old)
    }

    // MARK: - Interactive measurement

    func setMeasureMode(_ k: MeasureKind?) {
        #if RAYMOL_MPNN
        if MainActor.assumeIsolated({ designController.isCalculating }) { return }
        #endif
        measureMode = k
        if let k = k {
            leaveViewportTool()                                             // mutually exclusive
            setDesignMode(false)                                            // mutually exclusive
            setPredictMode(false)                                            // mutually exclusive
            clearBinderDesignMode()                                          // mutually exclusive
            runPython("from pymol import appkit_measure as _am\n_am.set_mode('\(k.rawValue)')")
        } else {
            runPython("from pymol import appkit_measure as _am\n_am.reset()")
        }
    }

    // A tap while in measure mode: accumulate an atom pick (NDC in [-1,1]).
    func measurePick(ndcX: Float, ndcY: Float, aspect: Float) {
        runPython("from pymol import appkit_measure as _am\n_am.pick(\(ndcX), \(ndcY), \(aspect))")
    }

    func clearMeasurements() {
        runPython("from pymol import appkit_measure as _am\n_am.clear_all()")
    }

    /// Structured residue rows for Analysis Notes. `contacts` returns residues
    /// outside the current `sele` selection with an atom within the cutoff.
    func noteResidues(contacts: Bool, cutoff: Double = 4.0) -> [[String: String]] {
        guard isReady else { return [] }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("raymol-note-residues-\(UUID().uuidString).json")
        let encodedPath = Data(url.path.utf8).base64EncodedString()
        let selection = contacts
            ? "byres (((sele) around \(cutoff)) and not (sele))"
            : "sele"
        runPython("""
        import base64 as _b64, json as _json
        from pymol import cmd as _c
        _rows, _seen = [], set()
        if 'sele' in (_c.get_names('selections') or []):
            for _a in _c.get_model(r'''\(selection)''').atom:
                _key = (_a.model, _a.chain, _a.resi, _a.resn)
                if _key not in _seen:
                    _seen.add(_key)
                    _rows.append({'object': _a.model, 'chain': _a.chain,
                                  'resi': _a.resi, 'resn': _a.resn})
        with open(_b64.b64decode('\(encodedPath)').decode('utf-8'), 'w') as _f:
            _json.dump(_rows, _f)
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { return [] }
        return rows
    }

    func noteMeasurements() -> [[String: Any]] {
        guard isReady else { return [] }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("raymol-note-measurements-\(UUID().uuidString).json")
        let encodedPath = Data(url.path.utf8).base64EncodedString()
        runPython("""
        import base64 as _b64, json as _json
        from pymol import appkit_measure as _am
        with open(_b64.b64decode('\(encodedPath)').decode('utf-8'), 'w') as _f:
            _json.dump(_am.history(), _f)
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows
    }

    /// Bond-derived glycan topology and advisory geometry assessments for the
    /// native topology sheet. The temporary-file bridge avoids feedback-size
    /// limits for branched glycans and matches the Analysis Notes data bridge.
    func glycanTopology(selection: String = "all") -> GlycanForestPayload? {
        guard isReady else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("raymol-glycan-tree-\(UUID().uuidString).json")
        let encodedPath = Data(url.path.utf8).base64EncodedString()
        let encodedSelection = Data(selection.utf8).base64EncodedString()
        runPython("""
        import base64 as _b64
        from pymol.glyco.tree import write_glycan_tree as _write_glycan_tree
        _path = _b64.b64decode('\(encodedPath)').decode('utf-8')
        _selection = _b64.b64decode('\(encodedSelection)').decode('utf-8')
        _write_glycan_tree(_path, selection=_selection)
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(GlycanForestPayload.self, from: data)
    }

    /// Safe residue selection used by raymol-residue links in note Preview.
    func selectNoteResidue(object: String, chain: String, resi: String) {
        let values = [object, chain, resi].map { Data($0.utf8).base64EncodedString() }
        runPython("""
        import base64 as _b64
        from pymol import cmd as _c
        _o, _ch, _ri = [_b64.b64decode(_v).decode('utf-8') for _v in \(values)]
        _expr = '(model %s and chain %s and resi %s)' % (_o, _ch, _ri)
        _c.select('sele', _expr); _c.enable('sele'); _c.zoom('sele', buffer=4.0, animate=0.45)
        """)
    }

    // MARK: - Design mode (protein-design overlay)

    /// Enter or exit Design mode. Entering clears Move and Measure (mutually
    /// exclusive) through their canonical setters — NOT bare assignments. Move
    /// and Measure teardown is imperative and lives INSIDE those setters
    /// (metal_move.cleanup() / appkit_measure.reset()), so a bare assignment
    /// silently skips it and strands the "_move_gizmo" CGO in the scene, where
    /// its "_" prefix hides it from the object panel and the user cannot delete
    /// it. designMode is the odd one out: its teardown is observer-driven
    /// (.onChange(of: engine.designMode) in ContentView), so it fires on any
    /// assignment — which is why the reverse direction can stay a plain set.
    ///
    /// The MPNN controller startup/teardown is handled by that UI observer.
    /// Still safe to call in any state: the only Python reached goes through
    /// runPython, which no-ops via `guard isReady` before the core is up, and
    /// otherwise runs exactly the paths the "exit Move" / "exit Measure"
    /// buttons already use.
    func setDesignMode(_ on: Bool) {
        #if RAYMOL_MPNN
        if MainActor.assumeIsolated({ designController.isCalculating }) { return }
        #endif
        if on {
            // Recursion-free: both setters only touch designMode in their
            // ENTERING branch, and the clearing block below is `if on`-guarded.
            leaveViewportTool()
            if measureMode != nil { setMeasureMode(nil) }
            setPredictMode(false)        // mutually exclusive
            clearBinderDesignMode()      // mutually exclusive
        }
        designMode = on
        // Arm/disarm the Design-mode 'sele' digest that poll_panel computes. Off ⇒
        // that 500 ms main-thread poll pays one boolean check (see raymol_design
        // .sele_digest), which is why this must be toggled rather than always on.
        runPython("from pymol import raymol_design as _rd; _rd.set_design_active(\(on ? 1 : 0))")
    }

    /// Enter/leave Predict mode. Exclusive with Move/Measure/Design, matching
    /// setDesignMode's entering-branch clears. On entry, refresh the form (loads the
    /// predictor list); on exit, reset any in-flight search/predict tracking.
    #if os(macOS)
    /// Leave Binder Design if it is on, and report whether that actually happened.
    ///
    /// The teardown half of ``setBinderDesignMode(_:)``, factored out because every other
    /// exclusive setter needs it and none of them can call the setter itself without
    /// recursing back through its clearing block. `setPredictMode` open-coded this;
    /// `setDesignMode`, `setMeasureMode` and `setInteractionMode` simply did not have it,
    /// so entering Design, Measure, Move or Box Select left Binder Design on and two
    /// docked bars fighting for the one strip above the viewport — and
    /// ``exitActiveInteractionMode()`` did not know about it either, so Esc fell through
    /// to clearing the selection instead of closing the bar. That is the symmetry the
    /// 2026-07-25 mode-exclusion plan (#235) exists to hold, and a new mode has to join it.
    ///
    /// Carries the same `isCalculating` gate the setters do, so a mode blocked mid-inference
    /// stays blocked here too and `exitActiveInteractionMode` does not report an exit that
    /// did not happen.
    @discardableResult
    func clearBinderDesignMode() -> Bool {
        #if RAYMOL_MPNN
        if MainActor.assumeIsolated({ designController.isCalculating }) { return false }
        #endif
        guard binderDesignMode else { return false }
        MainActor.assumeIsolated { binderDesignController.cancel() }
        binderDesignMode = false
        return true
    }
    #else
    /// iOS links no design runtime and never turns the mode on, so there is nothing to
    /// leave. Defined rather than omitted so its five call sites can stay unconditional:
    /// an `#if os(macOS)` at each of them, in a file that compiles on both platforms, is
    /// the exact leak shape that has broken the iOS slice three times (#174, #226/#238).
    @discardableResult
    func clearBinderDesignMode() -> Bool { false }
    #endif

    #if os(macOS)
    /// Binder Design (#342) is on. macOS only, like the runtime behind it.
    ///
    /// A MODE with a docked bar rather than a sheet, because that is what every other tool
    /// here is -- Predict takes a selection plus options and a Run button in exactly this
    /// shape. Mutually exclusive with the others for the same reason they are with each
    /// other: two docked bars would fight for the same strip above the viewport.
    func setBinderDesignMode(_ on: Bool) {
        #if RAYMOL_MPNN
        if MainActor.assumeIsolated({ designController.isCalculating }) { return }
        #endif
        if on {
            leaveViewportTool()
            if measureMode != nil { setMeasureMode(nil) }
            setDesignMode(false)
            setPredictMode(false)
            binderDesignMode = true
            MainActor.assumeIsolated {
                // Seed the target with a loaded structure before resolving, so the bar
                // opens describing something real. Only fills an EMPTY field, so it never
                // clobbers a target the user typed and left.
                binderDesignController.prepare(
                    defaultTarget: objects.first { !$0.isSelection }?.name ?? "")
                binderDesignController.refresh()
            }
        } else {
            MainActor.assumeIsolated { binderDesignController.cancel() }
            binderDesignMode = false
        }
    }

    #endif

    func setPredictMode(_ on: Bool) {
        #if RAYMOL_MPNN
        if MainActor.assumeIsolated({ designController.isCalculating }) { return }
        #endif
        if on {
            leaveViewportTool()
            if measureMode != nil { setMeasureMode(nil) }
            setDesignMode(false)
            // Not setBinderDesignMode(false): that would recurse back into this function.
            // `clearBinderDesignMode` is that setter's teardown half, shared with the
            // three other exclusive setters so all four clear it the same way.
            clearBinderDesignMode()
            predictMode = true
            MainActor.assumeIsolated { predictController.refresh() }
        } else {
            MainActor.assumeIsolated { predictController.cancel() }
            predictMode = false
        }
    }

    /// Leave the viewport tool a docked-bar mode cannot share the screen with: Move
    /// (its gizmo takes the drags), Box Select (its box takes the drags, and its
    /// preview highlight would stay lit) and Lights (its bar takes the strip above the
    /// viewport). Used by the Measure, Design, Predict and Binder Design setters on
    /// entry. Leaving goes through `setInteractionMode(.viewing)`, the same path Esc
    /// uses, so Box Select's rectangle and session are torn down too (#648).
    private func leaveViewportTool() {
        if interactionMode != .viewing { setInteractionMode(.viewing) }
    }

    // MARK: - Exclusive interaction modes
    //         (Move / Box Select / Lights / Design / Measure / Predict / Binder Design)

    /// Leave whichever exclusive interaction mode is active, each through that
    /// mode's OWN existing exit path — so the Esc key (see
    /// ContentView.installEscKeyMonitor) and the overlays' ✕ buttons converge on
    /// identical behavior. In particular Design goes through `setDesignMode(false)`,
    /// whose `.onChange` observer in ContentView runs the visual-state restore and
    /// edit-session teardown; Esc must never grow a second, divergent path. (#235)
    ///
    /// The modes are mutually exclusive, so in practice at most one branch runs. They
    /// are checked independently rather than with early returns so a desynchronized
    /// state still unwinds completely instead of leaving one mode stranded.
    ///
    /// EVERY exclusive mode must appear here: Move, Box Select, Lights, Design, Measure,
    /// Predict and Binder Design. A mode that enters but is not listed is one Esc cannot
    /// leave, which is how Binder Design shipped its bar with no keyboard way out (#342).
    /// Lights leaves like its Done button does (edits kept; only Revert discards).
    ///
    /// - Returns: whether any mode was actually exited. Callers use this to fall
    ///   through to their next behavior (Esc clears the selection) when Escape
    ///   found no mode to leave.
    @discardableResult
    func exitActiveInteractionMode() -> Bool {
        var exited = false
        // Each setter may return early when isCalculating is true (Part 2 guard).
        // Check the actual state AFTER the call so `exited` reflects whether an
        // exit ACTUALLY happened — a blocked setter leaves the mode unchanged, so
        // Esc must not be consumed as if the exit succeeded (Part 3 fix).
        if designMode     { setDesignMode(false);       exited = exited || !designMode }
        if interactionMode == .move { setInteractionMode(.viewing); exited = exited || interactionMode != .move }
        if interactionMode == .boxSelect {
            setInteractionMode(.viewing); exited = exited || interactionMode != .boxSelect
        }
        if interactionMode == .lights { setInteractionMode(.viewing); exited = exited || interactionMode != .lights }
        if measureMode != nil { setMeasureMode(nil);    exited = exited || measureMode == nil }
        if predictMode { setPredictMode(false); exited = exited || !predictMode }
        // Binder Design reports its own exit rather than being re-read afterwards: the
        // flag it clears does not exist on iOS, so `clearBinderDesignMode` returning the
        // answer is what keeps this line free of a platform gate. It is a no-op there.
        exited = clearBinderDesignMode() || exited
        return exited
    }

#if RAYMOL_MPNN
    /// True while any MLX inference is in flight (DesignController.isCalculating).
    /// Kept in sync via a Combine subscription so PyMOLEngine.objectWillChange fires
    /// and ContentView (which observes engine via @EnvironmentObject) re-renders to
    /// disable the mode controls during calculations. Read this from views; read
    /// `designController.isCalculating` from engine-layer code that already holds a
    /// reference to the controller.
    @Published private(set) var isDesignCalculating: Bool = false
    /// Retains the Combine subscription that keeps `isDesignCalculating` in sync.
    private var _designCalcCancellable: AnyCancellable?

    // Cached MPNNModel: loaded once on first use (throws → returns nil + logs).
    private var _mpnnModel: MPNNModel?
    private func loadedMPNNModel() throws -> MPNNModel {
        // Must precede any MLX allocation: sets the buffer-cache ceiling and, in a
        // simulator, switches MLX to the CPU backend (GPU there aborts).
        MPNNRuntime.configureOnce()
        if let m = _mpnnModel { return m }
        guard let url = MPNNGate.packURL else {
            throw NSError(domain: "raymol.design", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "MPNN model pack not found in bundle."])
        }
        let m = try MPNNRuntime.withMLXErrorsAsThrows { try MPNNModel(packDirectory: url) }
        _mpnnModel = m
        return m
    }

    /// Real DesignController wired to this engine's Python helpers.
    lazy var designController: DesignController = {
        let dc = DesignController(
        enumerate: { [weak self] obj, state in
            guard let self else { throw NSError(domain: "raymol.design", code: 2,
                                                userInfo: [NSLocalizedDescriptionKey: "Engine deallocated"]) }
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.enumerate_design_residues('\(obj)', \(state))
                """)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("raymol_design_residues.json")
            return try DesignResidueSet.parse(jsonAt: url)
        },
        score: { [weak self] residues, native in
            guard let self else { throw NSError(domain: "raymol.design", code: 2,
                                                userInfo: [NSLocalizedDescriptionKey: "Engine deallocated"]) }
            let model = try self.loadedMPNNModel()
            return try MPNNRuntime.withMLXErrorsAsThrows {
                try model.score(residues, sequence: native, mode: .leaveOneOut, seed: 0)
            }
        },
        applyColoring: { [weak self] obj, values, palette, lo, hi, metric, state in
            guard let self else { return }
            // Masked residues go across with a null value, not dropped: the Python side
            // records the FULL index so an unscored residue is stored as absent rather
            // than as a plausible-looking number (#308).
            let rows = values.map { ["chain": $0.0, "resi": $0.1, "value": $0.2 as Any] }
            if let data = try? JSONSerialization.data(withJSONObject: rows) {
                let p = FileManager.default.temporaryDirectory
                    .appendingPathComponent("raymol_design_vals.json")
                try? data.write(to: p)
                self.runPython("""
                    from pymol import raymol_design as _rd
                    _rd.apply_design_coloring('\(obj)', '\(p.path)', '\(palette)', \(lo), \(hi), \
                    '\(metric)', \(state))
                    """)
            }
        },
        dim: { [weak self] obj in
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.dim_object('\(obj)', 'gray70', 0.7)
                """)
        },
        snapshot: { [weak self] objs in
            let joined = objs.joined(separator: ",")
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.snapshot_visual_state('\(joined)')
                """)
        },
        restore: { [weak self] in
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.restore_visual_state()
                """)
        },
        setSticks: { [weak self] obj, chain, resi, on in
            guard let self else { return false }
            // Residue viz touches the core → must run on the main thread; the
            // controller already invokes this on the @MainActor.
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.set_residue_sticks('\(obj)', '\(chain)', '\(resi)', \(on ? 1 : 0))
                """)
            // On a show, read back whether WE added the sticks (residue had
            // none) so the controller only removes/restores ones we introduced.
            guard on else { return false }
            let path = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("raymol_design_sticks.json")
            guard let data = FileManager.default.contents(atPath: path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return (root["added"] as? Bool) ?? false
        },
        currentState: { [weak self] object in
            self?.objectMeta[object]?.state ?? 1
        },
        makeWorkingCopy: { [weak self] src in
            // I2: Python chooses the unique dst name via cmd.get_unused_name and writes
            // it to a temp JSON file; we read it back so we track the actual name.
            guard let self else { return src + "_design" }
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.make_working_copy('\(src)')
                """)
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("raymol_design_working.json")
            if let data = FileManager.default.contents(atPath: path.path),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let dst = root["dst"] as? String, !dst.isEmpty {
                return dst
            }
            return src + "_design"   // safe fallback
        },
        mutateDisplay: { [weak self] obj, chain, resi, aa in
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.mutate_residue_display('\(obj)', '\(chain)', '\(resi)', \(aa))
                """)
        },
        discard: { [weak self] src, dst in
            // I2: src is now passed explicitly (stored as editSourceObject) instead of
            // being derived by stripping "_design", which breaks for uniquely-named copies.
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.discard_working_copy('\(src)', '\(dst)')
                """)
        },
        enableOriginal: { [weak self] src in
            // Keep path: working copy is preserved; re-enable the original so it is visible.
            self?.runPython("from pymol import cmd as _c; _c.enable('\(src)')")
        },
        compare: { [weak self] on, sideBySide in
            guard let self else { return }
            // editSourceObject is the original (parent); focusObject after beginEditIfNeeded
            // is the working copy — we need the parent for set_compare's color-save/restore.
            // compare is always invoked on the @MainActor (from the @MainActor controller),
            // so MainActor.assumeIsolated is safe here.
            let src = MainActor.assumeIsolated { self.designController.editSourceObject } ?? ""
            guard !src.isEmpty else { return }
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.set_compare('\(src)', \(on ? 1 : 0), side_by_side=\(sideBySide ? 1 : 0))
                """)
        },
        resetCompare: { [weak self] src in
            guard let self, !src.isEmpty else { return }
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.reset_compare('\(src)')
                """)
        },
        repack: { [weak self] residues, seq in
            guard let self else {
                throw NSError(domain: "raymol.design", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Engine deallocated"])
            }
            let model = try self.loadedMPNNModel()
            return try MPNNRuntime.withMLXErrorsAsThrows { try model.repack(residues, sequence: seq).pdb }
        },
        loadRepacked: { [weak self] obj, pdb, src in
            // Write PDB to a temp file; Python reads it back to avoid multi-line
            // escaping in the runPython string (same marshalling as applyColoring).
            let path = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("raymol_repack.pdb")
            try? pdb.write(toFile: path, atomically: true, encoding: .utf8)
            self?.runPython("""
                from pymol import raymol_design as _rd
                with open('\(path)') as _f:
                    _rd.load_repacked('\(obj)', _f.read(), src='\(src ?? "")')
                """)
        },
        showAllSidechains: { [weak self] obj, on in
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.show_all_sidechains('\(obj)', \(on ? 1 : 0))
                """)
        },
        designRegion: { [weak self] residues, fixed, native, omit, temperature in
            guard let self else {
                throw NSError(domain: "raymol.design", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Engine deallocated"])
            }
            let model = try self.loadedMPNNModel()
            var opts = MPNNModel.DesignOptions()
            opts.temperature = temperature   // slider-controlled sampling temperature
            opts.seed = nil                  // nil seed → non-deterministic (fresh each run)
            opts.fixedPositions = fixed
            opts.nativeSequence = native
            opts.omit = omit
            return try MPNNRuntime.withMLXErrorsAsThrows { try model.design(residues, options: opts).indices }
        },
        releaseModel: { [weak self] in
            // Called on DesignController's inference queue, which is the only
            // context that touches _mpnnModel — see loadedMPNNModel().
            self?._mpnnModel = nil
        },
        seleState: { [weak self] obj, src, state in
            guard let self else { return (indices: [], digest: "", off: 0) }
            let srcArg = (src?.isEmpty == false) ? src! : ""
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.sele_design_indices('\(obj)', \(state), src='\(srcArg)')
                """)
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("raymol_design_sele.json")
            guard let data = FileManager.default.contents(atPath: path.path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return (indices: [], digest: "", off: 0) }
            // n_off, never n_total - indices.count: during an edit session one
            // residue is legitimately marked on both the working copy and the
            // original, so any whole-session total counts it twice.
            return (indices: (root["indices"] as? [Int]) ?? [],
                    digest: (root["digest"] as? String) ?? "",
                    off: (root["n_off"] as? Int) ?? 0)
        },
        // `src` is passed through to Python so the WRITE resolves in the same scope
        // the read does — see raymol_design._scoped_residue_sel. Dropping it makes a
        // region member un-removable inside an edit session and lets a repack
        // silently shrink the region.
        toggleSele: { [weak self] obj, chain, resi, src in
            let srcArg = (src?.isEmpty == false) ? src! : ""
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.toggle_sele_residue('\(obj)', '\(chain)', '\(resi)', src='\(srcArg)')
                """)
        },
        setSeleResidue: { [weak self] obj, chain, resi, src in
            let srcArg = (src?.isEmpty == false) ? src! : ""
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.set_sele_residue('\(obj)', '\(chain)', '\(resi)', src='\(srcArg)')
                """)
        },
        clearSele: { [weak self] in
            self?.runPython("from pymol import raymol_design as _rd; _rd.clear_sele()")
        },
        dropObjectFromSele: { [weak self] obj in
            self?.runPython("""
                from pymol import raymol_design as _rd
                _rd.drop_object_from_sele('\(obj)')
                """)
        },
        resolveTarget: { [weak self] expression in
            // #371: the target field takes a selection expression, not just an object
            // name, so which structure it means is a question only the core can
            // answer. Base64 because this is USER text going into a Python literal.
            guard let self else { return nil }
            let b64 = Data(expression.utf8).base64EncodedString()
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("raymol_design_target.json")
            // Drop the previous answer first: runPython is a no-op until the core is
            // ready, and reading a stale file would answer a question nobody asked.
            try? FileManager.default.removeItem(at: path)
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.resolve_target('\(b64)')
                """)
            guard let data = FileManager.default.contents(atPath: path.path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let object = root["object"] as? String, !object.isEmpty else { return nil }
            return object
        },
        selectRegion: { [weak self] expression in
            // #371: writes the typed region THROUGH 'sele', so the click path and the
            // text box stay one pipeline. nil means the selector was rejected — which
            // is a different answer from 0 atoms, and the field reports both.
            guard let self else { return nil }
            let b64 = Data(expression.utf8).base64EncodedString()
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("raymol_design_select.json")
            // Drop the previous answer first: runPython is a no-op until the core is
            // ready, and reading a stale file would answer a question nobody asked.
            try? FileManager.default.removeItem(at: path)
            self.runPython("""
                from pymol import raymol_design as _rd
                _rd.select_region('\(b64)')
                """)
            guard let data = FileManager.default.contents(atPath: path.path),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ok = root["ok"] as? Bool, ok else { return nil }
            return root["count"] as? Int ?? 0
        }
        )
        // Propagate isCalculating into @Published isDesignCalculating so
        // PyMOLEngine.objectWillChange fires and ContentView (which observes engine)
        // re-renders to disable the mode controls during any MLX inference.
        // CombineLatest4 fires with the NEW value — unlike objectWillChange which fires
        // before the change — so no extra run-loop hop is required.
        // `assumeIsolated` is safe here: designController is always first accessed from
        // @MainActor code (UI callbacks, engine methods) and the pattern is already used
        // throughout this file (clearHoverPreview, designPickResidue, etc.).
        _designCalcCancellable = MainActor.assumeIsolated {
            Publishers.CombineLatest4(
                dc.$isScoring, dc.$isRescoring, dc.$isRedesigning, dc.$isRepacking)
                .map { $0 || $1 || $2 || $3 }
                .receive(on: RunLoop.main)
                .sink { [weak self] in self?.isDesignCalculating = $0 }
        }
        return dc
    }()
#endif

    #if os(macOS)
    /// Form state for the Binder Design bar (#342), wired to this engine's seams.
    /// The peer of ``predictController``; same two seams, same reasons.
    @MainActor
    lazy var binderDesignController: BinderDesignController = {
        let dc = BinderDesignController()
        // The COMMAND channel, not runPython: a binder_design lands in the console
        // history like anything typed there, which is what lets a user adapt and re-run
        // it -- and it is how every refusal `pymol.designing` raises gets reported the
        // way every other command's is, instead of duplicated into a second surface.
        dc.runCommandSeam = { [weak self] command in self?.runCommand(command) }
        // Trigger the tempfile-JSON feed; DESIGN_FORM:ready routes back in pollFeedback.
        dc.refreshTrigger = { [weak self] target, hotspots, generator in
            // All three are single-line tokens -- a selection expression, a selection
            // expression, a generator id -- so the newline-deleting `pythonLiteral` is
            // the right one; `pythonMultilineLiteral` is for PDB payloads. #352 folded
            // this file's fourth copy of the escaper onto InferenceJob's.
            let t = InferenceJob.pythonLiteral(target)
            let h = InferenceJob.pythonLiteral(hotspots)
            let g = InferenceJob.pythonLiteral(generator)
            self?.runPython("from pymol import appkit_design as _ad\n"
                            + "_ad.emit(\(t), \(h), \(g))")
        }
        return dc
    }()

    #endif

    lazy var predictController: PredictController = {
        // PredictController is @MainActor; lazy vars run in a nonisolated context.
        // assumeIsolated is safe here: predictController is always first accessed from
        // @MainActor code (UI callbacks, engine methods) — the same pattern as
        // designController's _designCalcCancellable block above.
        MainActor.assumeIsolated {
            let pc = PredictController()
            // Compose work as command strings — the only Python direction available.
            pc.runPythonSeam = { [weak self] code in self?.runPython(code) }
            // Trigger the tempfile-JSON feed; PREDICT_FORM:ready routes back below.
            pc.refreshTrigger = { [weak self] input in
                let lit = InferenceJob.pythonLiteral(input)
                self?.runPython("from pymol import appkit_predict as _ap\n_ap.emit(\(lit))")
            }
            // Drive the search→predict state machine off EVERY object poll, not only off
            // changes to its lists: a failed or refused search changes nothing, and the
            // bar then waited on "Building 1 alignment…" for good (#598).
            self.panelPolled
                .sink { [weak self, weak pc] in
                    guard let self else { return }
                    pc?.onEngineState(alignments: self.alignments,
                                      searches: self.msaSearches,
                                      failures: self.msaFailures)
                }
                .store(in: &self.predictCancellables)
            return pc
        }
    }()

    private var predictCancellables = Set<AnyCancellable>()

    // MARK: - Lights mode (#619)

    /// The one Lights model: the rig mirror, the shared light selection, the
    /// identity colours, the entry snapshot and the bar's actions. Built on first
    /// use, like ``predictController``. Continuous edits go through the bridge
    /// setters only (no Python per drag tick, #610), the Atmosphere card's air
    /// too (index -1, #726); button presses run a `lights` console command (the
    /// card's switch an `atmosphere` one), and Revert or Revert this light one
    /// Python call (pymol.appkit_lights.restore / restore_light).
    lazy var lightsController: LightsController = {
        // LightsController is @MainActor; lazy vars run in a nonisolated context.
        // assumeIsolated is safe: it is first reached from setInteractionMode or a
        // view, both on the main thread (the predictController pattern above).
        MainActor.assumeIsolated {
            let lc = LightsController(seams: LightsSeams(
                rigJSON: { [weak self] in self?.lightRigJSON() },
                setNumber: { [weak self] index, field, value in
                    self?.setLight(index, field, value) ?? .noRig
                },
                setVector: { [weak self] index, field, vector in
                    self?.setLight(index, field, vector) ?? .noRig
                },
                perform: { [weak self] action in self?.performLightsAction(action) },
                loadPresets: { [weak self] in self?.loadLightPresets() ?? [] },
                // Read in the presets' Python call (loadLightTables), so the
                // first entry makes one Python call for both.
                loadAirFields: { [weak self] in self?.loadAirFields() ?? [] },
                isReady: { [weak self] in self?.isReady ?? false },
                // A movie export reads the rig off the main thread; bridge light
                // calls are main-thread only, so the controller keeps off it.
                isBusy: { [weak self] in self?.exportRenderActive ?? false },
                now: { ProcessInfo.processInfo.systemUptime },
                // C++ only (PyMOLBridge_LightsEyeSpace): read per rendered frame
                // only while a light is pinned or a tool asks for every frame.
                eyeSpace: { [weak self] in self?.lightsEyeSpace() },
                // C++ only (PyMOLBridge_GetView, GetLetterboxAspect) plus the
                // polled field_of_view: read with the eye space under
                // .everyFrame, for #622's gizmo.
                projection: { [weak self] in self?.lightCameraProjection() }))
            // Console, MCP and scene-recall edits reach the bar within one object
            // poll (~500 ms). refresh() publishes only when the rig's JSON changed.
            self.panelPolled
                .sink { [weak self, weak lc] in
                    guard let self, self.interactionMode == .lights else { return }
                    self.noteDocumentGenerationForLightsMode()
                    guard self.interactionMode == .lights else { return }
                    lc?.refresh()
                }
                .store(in: &self.lightsCancellables)
            return lc
        }
    }()

    private var lightsCancellables = Set<AnyCancellable>()
    private var lightsEntryDocumentGeneration: UInt32?

    /// Reads the core document-generation counter (#649). Defaults to reading the
    /// bridge for the live instance; tests can replace it.
    lazy var documentGenerationReader: () -> UInt32 = { [weak self] in
        guard let self, self.isReady, let inst = self.instance else { return 0 }
        return PyMOLBridge_DocumentGeneration(inst)
    }

    /// The per-frame hook of the light tools (#620): MetalViewport.draw(in:)
    /// calls it once per rendered frame while in Lights mode, so a pinned
    /// light's orbit, pitch and radius follow the camera frame by frame (and,
    /// later, #622's gizmo gets the rig in eye space). Outside Lights mode it
    /// returns at once. Bridge reads only (no Python); with no pinned light
    /// and no tool asking for every frame it makes no bridge call at all.
    func lightsFrameRendered() {
        guard interactionMode == .lights else { return }
        // draw(in:) runs on the main thread on both platforms (macOS: the
        // view's display link; iOS: MTKView's own loop).
        MainActor.assumeIsolated { lightsController.frameRendered() }
        refreshLightGizmoGridCell()
    }

    /// Grid mode (#697): the gizmo's cell kept in step with the grid each
    /// frame (objects added or removed, grid_max, a resize or rotation): the
    /// same cell while the grid still lays it out, else the cell under its
    /// old centre. Not while a gizmo press owns the pointer (a drag stays in
    /// its cell). One bridge read, only while grid mode is on and a cell is
    /// shown; no Python.
    private func refreshLightGizmoGridCell() {
        guard isReady, let instance, lightGizmoGridMode, !lightGizmoPointer.ownsPress else { return }
        MainActor.assumeIsolated {
            guard let cell = lightGizmoUI.gridCell, let size = lightGizmoUI.viewSize,
                  let camera = lightsController.eye.projection,
                  let rect = LightGizmoProjection(camera: camera, viewSize: size)?.sceneRect else { return }
            lightGizmoUI.gridCell = cell.revalidated(size: Self.gridSize(handle: instance), in: rect)
        }
    }

    /// The live camera as the light gizmo projects it (#622): the 25-float view
    /// (PyMOLBridge_GetView), the live frame's letterbox aspect and, when the
    /// view carries no usable field of view, the polled `field_of_view`
    /// setting (metal_pick.camera's fallback). C++ reads and a dictionary
    /// lookup, no Python: safe per rendered frame. Main thread only; nil
    /// before the core is up.
    func lightCameraProjection() -> LightCameraProjection? {
        guard isReady, let instance, let view = captureView() else { return nil }
        return LightCameraProjection(
            view: view, letterboxAspect: Self.letterboxAspect(handle: instance),
            fieldOfView: sceneState.values["field_of_view"].map { Float($0) })
    }

    /// The surface pick the light gizmo's aim drag and option-click use
    /// (#622, #614): what the last frame drew, with `updateReps: false` on
    /// both calls, so a press and every drag tick stay C++ only (no Python,
    /// #610). Leaving Lights mode releases the grids (`setInteractionMode`).
    var lightGizmoPicker: LightGizmoPicker {
        LightGizmoPicker(
            prepare: { [weak self] in
                _ = self?.prepareSurfacePick(updateReps: false)
            },
            pick: { [weak self] viewNDC, viewAspect in
                self?.pickSurface(viewNDCX: viewNDC.x, viewNDCY: viewNDC.y,
                                  viewAspect: viewAspect, updateReps: false)
            })
    }

    /// `grid_mode` is on, as the scene poll last read it: the gizmo shows in
    /// `lightGizmoUI.gridCell` (the cell under the pointer), or hides when nil
    /// (#697).
    var lightGizmoGridMode: Bool {
        (sceneState.values["grid_mode"] ?? 0) > 0.5
    }

    /// The grid cell under `p` (top-left points) in a view of `viewSize`
    /// points (#697): nil unless grid_mode is on (the scene poll's) and the
    /// camera is known; one 1x1 cell when the scene lays out fewer than two
    /// cells. Bridge reads only, no Python; main thread.
    func lightGizmoGridCell(at p: CGPoint, viewSize: CGSize) -> LightGizmoGridCell? {
        guard isReady, let instance, lightGizmoGridMode else { return nil }
        guard let camera = MainActor.assumeIsolated({ lightsController.eye.projection }),
              let rect = LightGizmoProjection(camera: camera, viewSize: viewSize)?.sceneRect
        else { return nil }
        return LightGizmoGridCell.at(p, size: Self.gridSize(handle: instance), in: rect)
    }

    /// The light gizmo as it is drawn and hit now in a view of `viewSize`
    /// points (#622): the overlay and the viewport both build it here, from
    /// the controller's published eye space and projection, so what is drawn
    /// is what is hit-tested. nil when the gizmo is hidden (not in Lights
    /// mode, a movie export, no lights, grid mode without a cell, no eye data).
    /// No bridge or Python call.
    func lightGizmoLayout(viewSize: CGSize,
                          metrics: LightGizmoMetrics = LightGizmoMetrics()) -> LightGizmoLayout? {
        guard interactionMode == .lights else { return nil }
        return MainActor.assumeIsolated {
            LightGizmoLayout.make(
                LightGizmoInputs(controller: lightsController, viewSize: viewSize,
                                 gridMode: lightGizmoGridMode,
                                 gridCell: lightGizmoUI.gridCell,
                                 sceneShadowsOn: sceneShadowsOn,
                                 chromeInsets: lightGizmoUI.chromeInsets),
                metrics: metrics)
        }
    }

    /// What the viewport's input routing tells the light gizmo's drawing
    /// (hover, the dragged target, the readout) and the overlay's own size
    /// (#622). Observed only by LightGizmoOverlay; reset when Lights mode
    /// ends (setInteractionMode). Built on first use on the main thread (the
    /// lightsController pattern).
    lazy var lightGizmoUI: LightGizmoUIState = {
        MainActor.assumeIsolated { LightGizmoUIState() }
    }()

    /// Who owns the viewport's current press in Lights mode (#622): the
    /// gizmo (a press on one of its targets, until the release), an
    /// option-click candidate, or the camera. MetalViewport drives it; it
    /// lives here so leaving the mode can end its session while the press
    /// itself stays owned (the rest of a drag after Esc is swallowed, never
    /// a camera drag). Not published: nothing observes it.
    var lightGizmoPointer = LightGizmoPointer()

    /// The scene's Shadows switch (metal_shadows) as the scene poll last read
    /// it (~500 ms, in every mode); nil before the first poll. Studio shadows
    /// render only while it is on (#616), so the light inspector hints when a
    /// light casts a shadow and it is off.
    var sceneShadowsOn: Bool? {
        sceneState.values["metal_shadows"].map { $0 > 0.5 }
    }

    /// Turn the scene's Shadows switch on: the inspector hint's Turn On button
    /// (a button press, never a drag tick). A console command, echoed like a
    /// typed one, reflected in sceneState at once as the Tab shortcut does
    /// (the next poll still has the last word).
    func enableSceneShadows() {
        guard isReady else { return }
        runCommand("set metal_shadows, 1")
        sceneState.values["metal_shadows"] = 1
    }

    /// The preset menu, read once per process (empty until a read succeeds).
    private var cachedLightPresets: [LightPreset] = []
    /// The air rows of the rig's field table (the Atmosphere card's ranges and
    /// defaults, #726), read once per process (empty until a read succeeds).
    private var cachedAirFields: [AirField] = []

    /// Run one Lights button press: its `lights` or `atmosphere` console command
    /// (echoed in the console like a typed one, so the bar and the Atmosphere
    /// card teach the command) or, for Revert, one Python call. Never called
    /// per drag tick.
    func performLightsAction(_ action: LightsAction) {
        switch action {
        case .restore, .restoreLight:
            noteDocumentGenerationForLightsMode()
            guard interactionMode == .lights else { return }
        default:
            break
        }
        guard let invocation = action.invocation else {
            // Names come from the core (which enforces the same rule), presets
            // from #612's table and air values from the rig and the field
            // table, so this is defence in depth: run nothing.
            logLine(action.rejectionLine)
            return
        }
        switch invocation {
        case .command(let command): runCommand(command)
        case .python(let code): runPython(code)
        }
        requestViewportRedraw()
    }

    /// The `lights` presets for the bar's menu, in display order, cached for the
    /// process. Read by `loadLightTables()` (one Python call, which also reads
    /// the air fields) only while the cache is empty, so a failed read is
    /// retried at the next entry into the mode.
    func loadLightPresets() -> [LightPreset] {
        if cachedLightPresets.isEmpty { loadLightTables() }
        return cachedLightPresets
    }

    /// The air rows of the rig's field table for the Atmosphere card (#726),
    /// cached for the process. Read by `loadLightTables()` only while the cache
    /// is empty: on a first entry the presets' read has already filled it.
    func loadAirFields() -> [AirField] {
        if cachedAirFields.isEmpty { loadLightTables() }
        return cachedAirFields
    }

    /// Read the preset menu and the air field table in ONE Python call
    /// (pymol.appkit_lights.write_presets and write_air_fields into two temp
    /// files, the noteResidues pattern). Each cache is filled only by a read
    /// that decodes and is not empty; a failed one stays empty (the helper
    /// prints one console line).
    private func loadLightTables() {
        guard isReady else { return }
        let directory = FileManager.default.temporaryDirectory
        let token = UUID().uuidString
        let presetsURL = directory.appendingPathComponent("raymol-light-presets-\(token).json")
        let airURL = directory.appendingPathComponent("raymol-light-air-\(token).json")
        defer {
            try? FileManager.default.removeItem(at: presetsURL)
            try? FileManager.default.removeItem(at: airURL)
        }
        let presetsPath = Data(presetsURL.path.utf8).base64EncodedString()
        let airPath = Data(airURL.path.utf8).base64EncodedString()
        runPython("from pymol import appkit_lights as _al\n"
                  + "_al.write_presets('\(presetsPath)')\n"
                  + "_al.write_air_fields('\(airPath)')")
        if let data = try? Data(contentsOf: presetsURL),
           let presets = try? LightPreset.decodeList(data), !presets.isEmpty {
            cachedLightPresets = presets
        }
        if let data = try? Data(contentsOf: airURL),
           let fields = try? AirField.decodeList(data), !fields.isEmpty {
            cachedAirFields = fields
        }
    }

    /// Document replacement check for Lights mode (#649): if a replacement
    /// ran without going through `runCommandCore` (Python or MCP `cmd.load('x.pse')`,
    /// `cmd.reinitialize()`, etc.), the core document generation differs from its
    /// value when Lights mode began. End the mode the way Done does so Revert
    /// cannot write the old document's rig into the new document.
    func noteDocumentGenerationForLightsMode() {
        guard interactionMode == .lights,
              let entry = lightsEntryDocumentGeneration,
              documentGenerationReader() != entry else { return }
        setInteractionMode(.viewing)
    }

    /// A command that replaces the whole document ends Lights mode the way Done
    /// does (edits kept), so Revert does not put the previous document's rig into
    /// the new one. Called by runCommandCore after the command ran, so it sees the
    /// command forms this app and the console type (`load`, `reinitialize` and its
    /// abbreviations); replacements that never go through runCommandCore (MCP,
    /// Python `cmd.load(...)`, scripts) are caught by the document-generation check
    /// (`noteDocumentGenerationForLightsMode`). Internal so a test can drive it
    /// without running the command in the shared host.
    func noteCommandForLightsMode(_ command: String) {
        guard interactionMode == .lights, Self.endsLightsMode(command: command) else { return }
        setInteractionMode(.viewing)
    }

    /// Whether `command` replaces the whole document (and with it the rig): a
    /// full session load (.pse / .psw, or their gzipped .pze / .pzw, or an explicit
    /// `format=pse|psw`) without a true `partial`, or `reinitialize` /
    /// `reinitialize everything` with no object named. A partial session load
    /// skips the rig (spec §6) and `reinitialize settings` and the other settings
    /// codes leave it alone (spec §4.4), so those return false, as does anything
    /// that does not replace the document (`save x.pse`, `load x.pdb`, `fetch`).
    /// Several commands joined with `;` end the mode when any of them would.
    static func endsLightsMode(command: String) -> Bool {
        command.split(separator: ";").contains { endsLightsModeOne(String($0)) }
    }

    private static func endsLightsModeOne(_ command: String) -> Bool {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let verbEnd = text.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "," })
            ?? text.endIndex
        let verb = text[..<verbEnd]
        let args = String(text[verbEnd...])
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // PyMOL's own argument rules: positional first, then `key=value`.
        func argument(_ name: String, at position: Int) -> String? {
            for arg in args {
                if let eq = arg.firstIndex(of: "="),
                   arg[..<eq].trimmingCharacters(in: .whitespaces) == name {
                    return arg[arg.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                }
            }
            guard args.indices.contains(position), !args[position].contains("=") else { return nil }
            return args[position]
        }
        func unquoted(_ value: String) -> String {
            var v = value
            if v.count >= 2, let first = v.first, first == v.last, first == "\"" || first == "'" {
                v = String(v.dropFirst().dropLast())
            }
            return v
        }
        // PyMOL accepts any unambiguous prefix of a command; `rei`, `rein` and
        // `reinit` all reach reinitialize (`re` and `r` are ambiguous).
        let isReinitialize = verb.count >= 3 && "reinitialize".hasPrefix(verb)
        switch isReinitialize ? "reinitialize" : verb {
        case "reinitialize":
            // `what` is completed as PyMOL's Shortcut does: any prefix of
            // "everything" means everything. Naming an object resets only its
            // settings, which leaves the rig.
            let what = unquoted(argument("what", at: 0) ?? "")
            let object = unquoted(argument("object", at: 1) ?? "")
            return object.isEmpty && (what.isEmpty || "everything".hasPrefix(what))
        case "load":
            guard let file = argument("filename", at: 0).map(unquoted), !file.isEmpty
            else { return false }
            let format = unquoted(argument("format", at: 3) ?? "")
            let isSession: Bool
            if !format.isEmpty {
                isSession = format == "pse" || format == "psw"
            } else {
                var name = (file as NSString).lastPathComponent
                if name.hasSuffix(".gz") || name.hasSuffix(".bz2") {
                    name = (name as NSString).deletingPathExtension
                }
                isSession = ["pse", "psw", "pze", "pzw"].contains((name as NSString).pathExtension)
            }
            guard isSession else { return false }
            let partial = unquoted(argument("partial", at: 9) ?? "0")
            return ["", "0", "false", "no", "off"].contains(partial)
        default:
            return false
        }
    }

    // MARK: - Box Select (rubber-band selection, #358)

    // Leading-edge throttle for the live commit, mirroring hoverPreview: a drag
    // produces a new rectangle every frame, and each commit projects EVERY drawn
    // atom, so an unthrottled drag would queue Python faster than it can run.
    private var boxWork: DispatchWorkItem?
    private var lastBoxFire = Date.distantPast
    private let kBoxCommitInterval = 0.045     // <= ~22 commits/s
    // Whether a box session is open (box_begin has run, so the pre-box snapshot
    // exists). Tracked so leaving the mode only pays for the teardown round-trip
    // when there is something to tear down — setInteractionMode runs on every
    // Move/Measure toggle too.
    private var boxSessionActive = false

    /// Enter / leave Box Select. The Selections panel's lasso control and the
    /// Tools menu both come through here, so the two can't disagree about state.
    func toggleBoxSelect() {
        setInteractionMode(interactionMode == .boxSelect ? .viewing : .boxSelect)
    }

    /// Begin a new box: snapshot the selection so that every re-commit of THIS
    /// box composes against what was there before it, not against its own
    /// previous commit. Called when a drag starts a fresh rectangle, not when
    /// one adjusts the existing one.
    func beginBoxSession() {
        boxSessionActive = true
        runPython("from pymol import metal_pick as _mp\n_mp.box_begin('sele')")
    }

    /// Update the rectangle and commit it. There is no preview/accept split: the
    /// committed selection IS the feedback, which is what makes the tool usable
    /// without hunting for a confirm button.
    func setBoxRect(_ rect: BoxRect?) {
        boxRect = rect
        guard let rect = rect, !rect.isDegenerate else { return }
        commitBoxRect(rect)
    }

    private func commitBoxRect(_ rect: BoxRect) {
        let aspect = gizmoAspect
        boxWork?.cancel()
        let fire: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.lastBoxFire = Date()
            // mode='add': the tool only ever grows the selection it opened on.
            self.runPython(
                "from pymol import metal_pick as _mp\n"
                + "_mp.box_commit_ndc(\(rect.minX), \(rect.minY), \(rect.maxX), \(rect.maxY), "
                + "\(aspect), name='sele', mode='add')")
        }
        let elapsed = Date().timeIntervalSince(lastBoxFire)
        if elapsed >= kBoxCommitInterval {
            fire()                                   // leading edge — track the drag
        } else {
            let work = DispatchWorkItem(block: fire) // trailing — final rest position
            boxWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + (kBoxCommitInterval - elapsed), execute: work)
        }
    }

    /// Forget the rectangle and close the session. The last commit STAYS — the
    /// tool has no cancel, because with commit-on-drag there is no uncommitted
    /// state left to throw away.
    private func clearBoxState() {
        boxWork?.cancel()
        boxWork = nil
        boxDrag = nil
        boxRect = nil
        // Reset the throttle clock too, so the FIRST rectangle of the next box
        // always commits on the leading edge instead of waiting out a window
        // left over from the previous one.
        lastBoxFire = .distantPast
        guard boxSessionActive else { return }
        boxSessionActive = false
        runPython("from pymol import metal_pick as _mp\n_mp.box_finish()")
    }

    /// Leave the tool. The selection the box made is already committed.
    func endBoxSelection() {
        setInteractionMode(.viewing)
    }

    // MARK: - Move mode (rigid-body object gizmo)

    /// Viewport aspect (width / height) for the gizmo projection. Falls back to
    /// 1.0 before the first reshape.
    var gizmoAspect: Float {
        let s = viewportPixelSize
        return s.height > 0 ? Float(s.width / s.height) : 1.0
    }

    func setInteractionMode(_ mode: InteractionMode) {
        #if RAYMOL_MPNN
        if MainActor.assumeIsolated({ designController.isCalculating }) { return }
        #endif
        let previous = interactionMode
        interactionMode = mode
        // Leaving Box Select (for viewing OR for another tool) must drop the
        // rectangle and its preview highlight, or the cyan atoms stay lit with no
        // box on screen to explain them.
        if mode != .boxSelect { clearBoxState() }
        // The viewport tools (Move, Box Select) and Lights are exclusive with the
        // other modes; .viewing is not a tool and leaves them alone (Esc unwinds
        // them via their own setters).
        if mode == .move || mode == .boxSelect || mode == .lights {
            if measureMode != nil { setMeasureMode(nil) }   // mutually exclusive
            setDesignMode(false)                             // mutually exclusive
            setPredictMode(false)                            // mutually exclusive
            clearBinderDesignMode()                          // mutually exclusive
        }
        if mode == .boxSelect {
            // The box freezes hover picking (MetalViewport.handleMouseMoved), so
            // nothing will refresh or clear the hover readout for the rest of the
            // session — drop it now rather than leave the chip naming whatever
            // the pointer happened to be over when the tool was switched on.
            clearHoverPreview()
            // Open with a rectangle already down and already committed. The tool
            // has no other affordance now that the overlay bar is gone, so an
            // empty viewport would just look like nothing happened.
            beginBoxSession()
            setBoxRect(.initial)
        }
        if mode == .lights {
            // Lights mode skips the hover pick (MetalViewport), so nothing would
            // clear a readout left from viewing; drop it now (it would cover the
            // bar's Done on macOS).
            clearHoverPreview()
            // Entering twice keeps the first entry snapshot (Revert's target).
            // The gizmo (#622) shows whenever the mode is on, so the eye demand
            // follows the mode: .everyFrame BEFORE begin(), whose refresh then
            // publishes the eye space and the projection at once.
            if previous != .lights {
                lightsEntryDocumentGeneration = documentGenerationReader()
                MainActor.assumeIsolated {
                    lightsController.eyeDemand = .everyFrame
                    lightsController.begin()
                }
            }
        } else if previous == .lights {
            lightsEntryDocumentGeneration = nil
            // Done, Esc or another mode: the edits stay, the snapshot goes; no
            // more per-frame eye reads, no gizmo hover or drag state, and the
            // aim dot's pick grids go back. A gizmo drag under way writes no
            // more, but its press stays the gizmo's to its release, so the
            // rest of it never reaches the camera.
            MainActor.assumeIsolated {
                lightsController.end()
                lightsController.eyeDemand = .pinnedOnly
                lightGizmoUI.reset()
            }
            lightGizmoPointer.endSession()
            releaseSurfacePick()
        }
        if mode == .move {
            refreshGizmo()
        } else {
            armedAxis = nil
            hoveredHandle = nil
            activeMoveObject = nil
            gizmo = nil
            // Clear lastAdjustSent FIRST. adjustFrameToggle and moveShiftHeld
            // both carry `didSet { syncAdjustFrame() }`, and syncAdjustFrame
            // calls readGizmo(), which re-reads the gizmo temp file — still
            // "active" here, because cleanup() below hasn't run yet. That
            // resurrects the gizmo and activeMoveObject just cleared above.
            // Zeroing lastAdjustSent first makes syncAdjustFrame's
            // `want != lastAdjustSent` guard early-return. The skipped
            // set_adjust(0) round-trip is redundant: cleanup() tears the whole
            // gizmo down a few lines later.
            lastAdjustSent = false
            adjustFrameToggle = false
            moveShiftHeld = false
            runPython("from pymol import metal_move as _mm\n_mm.cleanup()")
        }
    }

    /// Push adjust-frame mode to metal_move when it changes (overlay toggle or the
    /// Shift key). set_adjust rebuilds the gizmo (greys it / restores it).
    func syncAdjustFrame() {
        let want = adjustFrameActive
        guard want != lastAdjustSent else { return }
        lastAdjustSent = want
        runPython("from pymol import metal_move as _mm\n_mm.set_adjust(\(want ? 1 : 0))")
        readGizmo()
    }

    /// Clear the active object's custom gizmo frame → snap back to the auto frame.
    /// Distinct from resetActiveMovePosition (which resets the object's position).
    func resetGizmoFrame() {
        runPython("from pymol import metal_move as _mm\n_mm.reset_gizmo()")
        readGizmo()
    }

    /// Grab-what-you-touch: set the active object to whatever is under the point.
    func moveSetActiveAt(ndcX: Float, ndcY: Float, aspect: Float) {
        runPython("from pymol import metal_move as _mm\n_mm.pick_object(\(ndcX), \(ndcY), \(aspect))")
        readGizmo()
    }

    /// Explicitly set the active object (overlay dropdown).
    func setActiveMoveObject(_ name: String) {
        let nb = Data(name.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import metal_move as _mm\n"
            + "_mm.set_active(_b64.b64decode('\(nb)').decode('utf-8'), \(gizmoAspect))")
        readGizmo()
    }

    /// Re-emit the gizmo geometry (after the camera changed).
    func refreshGizmo(aspect: Float? = nil) {
        guard interactionMode == .move else { return }
        runPython("from pymol import metal_move as _mm\n_mm.refresh(\(aspect ?? gizmoAspect))")
        readGizmo()
    }

    func toggleArmedAxis(_ h: GizmoHandle) {
        armedAxis = (armedAxis == h) ? nil : h
    }

    func gizmoBeginDrag(_ handle: GizmoHandle, ndcX: Float, ndcY: Float, aspect: Float) {
        runPython("from pymol import metal_move as _mm\n_mm.begin_drag('\(handle.pyName)', \(ndcX), \(ndcY), \(aspect))")
        readGizmo()
    }

    func gizmoUpdateDrag(ndcX: Float, ndcY: Float, aspect: Float) {
        // Mid-drag: only issue the move. Skip readGizmo() — metal_move deliberately
        // does NOT re-emit geometry per tick (the gizmo is a 3D CGO that tracks the
        // molecule via its synced TTT, and hit-testing is idle while a handle is
        // grabbed), so there is no file to read back. This keeps the drag as light
        // as a vanilla-GL matrix update; the continuous draw loop repaints from
        // PyMOL's redisplay flag. end_drag re-emits geometry for the next hit-test.
        runPython("from pymol import metal_move as _mm\n_mm.update_drag(\(ndcX), \(ndcY), \(aspect))")
    }

    func gizmoEndDrag() {
        runPython("from pymol import metal_move as _mm\n_mm.end_drag()")
        readGizmo()
    }

    func resetActiveMovePosition() {
        runPython("from pymol import metal_move as _mm\n_mm.reset_active()")
        readGizmo()
    }

    // Read the gizmo geometry metal_move wrote to the temp dir (same-process
    // TMPDIR), synchronously — called right after each metal_move call (the
    // longPressPick pattern). Updates the published gizmo + active object.
    private func readGizmo() {
        let path = TempChannel.path(TempChannel.Stem.gizmo)
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        if (root["active"] as? Bool) == true, let g = GizmoGeometry(json: root) {
            // Only republish when the projected geometry actually changed. This is
            // called on every hover step (to keep the hit-test current against any
            // view change), so a static view must not fire objectWillChange each
            // move — that would churn every view observing the engine.
            if gizmo != g { gizmo = g }
            if activeMoveObject != g.obj { activeMoveObject = g.obj }
        } else {
            if gizmo != nil { gizmo = nil }
            if activeMoveObject != nil { activeMoveObject = nil }
        }
    }

    // MARK: - Settings panel

    func loadSettingsCatalog() {
        runPython("from pymol import appkit_settings as _as\n_as.catalog()")
    }

    func setSetting(_ name: String, _ value: String) {
        // base64 the name + value (see previewSelection): injection-safe.
        let nb = Data(name.utf8).base64EncodedString()
        let vb = Data(value.utf8).base64EncodedString()
        runPython("import base64 as _b64\nfrom pymol import appkit_settings as _as\n"
            + "_as.set_value(_b64.b64decode('\(nb)').decode('utf-8'), "
            + "_b64.b64decode('\(vb)').decode('utf-8'))")
    }

    // Read the settings catalog JSON the bridge wrote to the temp dir.
    private func loadSettingsCatalogFile() {
        let path = TempChannel.path(TempChannel.Stem.settings)
        guard let data = FileManager.default.contents(atPath: path),
              let items = try? JSONDecoder().decode([SettingItem].self, from: data)
        else { return }
        DispatchQueue.main.async { self.settingsCatalog = items }
    }

    // SETVAL:<name>=<val> — update one row after an edit (reflects clamping/parse).
    private func parseSetValFeedback(_ line: String) {
        let body = String(line.dropFirst("SETVAL:".count))
        guard let eq = body.firstIndex(of: "=") else { return }
        let name = String(body[..<eq])
        let val = String(body[body.index(after: eq)...])
        DispatchQueue.main.async {
            if let i = self.settingsCatalog.firstIndex(where: { $0.name == name }) {
                self.settingsCatalog[i].val = val
            }
        }
    }

    // WEIGHTS:<json> — progress of a model-weight download (#284).
    //
    // The fetch runs on a Python thread precisely so this poll can still fire while it
    // is in flight; before that, the download ran on the main thread and starved the
    // very timer that would have shown its progress.
    private func parseWeightsFeedback(_ line: String) {
        let body = String(line.dropFirst("WEIGHTS:".count))
        guard let data = body.data(using: .utf8),
              let state = try? JSONDecoder().decode(WeightsFetchState.self, from: data)
        else { return }
        DispatchQueue.main.async {
            // Hold an error on screen (the sheet offers Dismiss); a completed or
            // cancelled fetch just goes away, because the user already knows.
            self.weightsFetch = (state.state == "running" || state.state == "error")
                ? state : nil
        }
    }

    /// Stop every in-flight weight download. Wired to the progress sheet's Cancel.
    func cancelWeightsDownload() {
        // Through the command layer rather than a direct bridge call, so it is echoed
        // in the console like any other command and shares the same parsing.
        runCommand("predict_weights_cancel")
        weightsFetch = nil
    }

    // Parse MEASURE:<json> {kind,count,need,value?} → measureStatus text.
    func parseMeasureFeedback(_ line: String) {
        let js = String(line.dropFirst("MEASURE:".count))
        guard let data = js.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        let kind = root["kind"] as? String ?? "distance"
        let count = (root["count"] as? NSNumber)?.intValue ?? 0
        let need = (root["need"] as? NSNumber)?.intValue ?? 2
        let value = (root["value"] as? NSNumber)?.doubleValue
        let unit = kind == "distance" ? " Å" : "°"
        let status: String
        if let v = value {
            let s = (v == v.rounded()) ? String(Int(v)) : String(format: kind == "distance" ? "%.2f" : "%.1f", v)
            status = "\(kind.capitalized): \(s)\(unit)  ·  tap to start another"
        } else if count == 0 {
            status = "Tap \(need) atoms"
        } else {
            status = "Tap \(need - count) more atom\(need - count == 1 ? "" : "s")"
        }
        DispatchQueue.main.async { self.measureStatus = status }
    }

    // Fetch per-object residue sequences (one guide atom per residue) and emit
    // a SEQPANEL: feedback line parsed into `sequences`. Run via raw Python so
    // the command isn't echoed to the log.
    func fetchSequences() {
        guard isReady else { return }
        // Write the (potentially large) per-residue JSON to a temp file rather
        // than the feedback buffer — PyMOL feedback lines are capped (~1KB) and
        // long sequences would be split/truncated. Print only a short marker;
        // Swift reads the file (same process TMPDIR) on seeing it.
        // Each residue carries its guide-atom color index; a color table maps
        // index -> RGB so the panel can reflect the real molecular coloring.
        // While the theme studio preview is active, read the reserved example
        // object (excluded from public_objects) so the strip matches the viewport.
        // The query (incl. BIMO-style alignment gap layout) lives in the bundled
        // pymol.appkit_sequence module so it stays readable and testable.
        let preview = themePreviewActive ? "True" : "False"
        runPythonQuiet(
            "from pymol import appkit_sequence as _sq\n"
            + "_sq.poll(preview=\(preview))\n"
            + "print('SEQPANEL:ready')"
        )
    }

    // Poll which residues are in the active 'sele' selection so the sequence
    // panel can highlight them (3D -> sequence sync). Writes compact keys
    // ("obj/chain/resi") to a temp file; emits a short SEQSEL marker.
    func fetchSequenceSelection() {
        guard isReady else { return }
        runPythonQuiet(
            "import json\n"
            + "from pymol import cmd as _sc\n"
            + "from pymol import raymol_tmp as _rt\n"
            + "_sel = []\n"
            + "try:\n"
            + "    if 'sele' in (_sc.get_names('selections') or []):\n"
            + "        _sc.iterate('sele and guide', '_sel.append(model+chr(47)+chain+chr(47)+resi)', space={'_sel': _sel})\n"
            + "except Exception:\n"
            + "    pass\n"
            + "open(_rt.channel_path('\(TempChannel.Stem.sequenceSelection)'), 'w').write(json.dumps(_sel))\n"
            + "print('SEQSEL:ready')"
        )
    }

    // Tap-to-select via metal_pick (NDC in [-1,1], aspect = width/height).
    func pick(ndcX: Float, ndcY: Float, aspect: Float) {
#if DEBUG
        if let viewportInputTap {
            viewportInputTap(.pick(ndcX: ndcX, ndcY: ndcY))
            return
        }
#endif
        guard let inst = instance else { return }
        PyMOLBridge_Pick(inst, ndcX, ndcY, aspect)
    }

    /// Middle click in 3-Button Viewing (#936): PyMOL's single_middle 'cent'.
    /// Centres, animated, on the atom under the click (NDC in [-1,1], aspect =
    /// width/height). Empty space does nothing; the selection is untouched.
    func centerPick(ndcX: Float, ndcY: Float, aspect: Float) {
#if DEBUG
        if let viewportInputTap {
#if os(macOS)
            MDiag.log("ENGINE centerPick -> viewportInputTap (test seam), core NOT called")
#endif
            viewportInputTap(.center(ndcX: ndcX, ndcY: ndcY))
            return
        }
#endif
#if os(macOS)
        MDiag.log("ENGINE centerPick isReady=\(isReady) -> \(isReady ? "runPython(metal_pick.center_at)" : "DROPPED (core not ready)")")
#endif
        guard isReady else { return }
        runPython("from pymol import metal_pick as _mp; _mp.center_at(\(ndcX), \(ndcY), \(aspect))")
    }

    // MARK: - Surface pick (#614)

    /// The drawn surface point and normal under a view point, or nil on a miss
    /// (also before the core is up, in the letterbox bars, and while a movie
    /// export owns the core off the main thread).
    ///
    /// `viewNDCX/Y` and `viewAspect` are the whole view's, as the viewport
    /// computes them from its bounds; the letterbox is applied here. Main
    /// thread only. `updateReps` first rebuilds dirty representations, which
    /// can reach Python: leave it false on drag ticks (the pick then sees what
    /// the last frame drew, with no Python call) and call `prepareSurfacePick`
    /// once beforehand, e.g. on entering a mode that picks while dragging.
    func pickSurface(viewNDCX: Float, viewNDCY: Float, viewAspect: Float,
                     updateReps: Bool = false) -> SurfacePick? {
        guard Thread.isMainThread else {
            assertionFailure("pickSurface reads the core: main thread only")
            return nil
        }
        guard isReady, let instance, !exportRenderActive else { return nil }
        guard let scene = SurfacePick.sceneNDC(
            viewNDC: SIMD2(viewNDCX, viewNDCY), viewAspect: viewAspect,
            letterboxAspect: Self.letterboxAspect(handle: instance)) else { return nil }
        return Self.surfacePick(handle: instance, sceneNDCX: scene.x,
                                sceneNDCY: scene.y, updateReps: updateReps)
    }

    /// Build the pick grid of every drawn pickable representation now, so the
    /// first pick or drag does not pay for it. Returns how many grids are held
    /// (0 before the core is up or during a movie export). Main thread only.
    @discardableResult
    func prepareSurfacePick(updateReps: Bool = true) -> Int {
        guard Thread.isMainThread else {
            assertionFailure("prepareSurfacePick reads the core: main thread only")
            return 0
        }
        guard isReady, let instance, !exportRenderActive else { return 0 }
        return Self.surfacePickPrepare(handle: instance, updateReps: updateReps)
    }

    /// Drop every surface-pick grid, giving its memory back; the next pick or
    /// prepare rebuilds what it needs. Call it on leaving a mode that picks
    /// (the counterpart of `prepareSurfacePick`) or on a memory warning: the
    /// grids otherwise live as long as their representations. Returns how
    /// many were dropped (0 before the core is up or during a movie export).
    /// Main thread only.
    @discardableResult
    func releaseSurfacePick() -> Int {
        guard Thread.isMainThread else {
            assertionFailure("releaseSurfacePick touches the core: main thread only")
            return 0
        }
        guard isReady, let instance, !exportRenderActive else { return 0 }
        return Self.surfacePickRelease(handle: instance)
    }

    // The bridge calls behind the ones above, as seams whose signatures use
    // Swift types only: the unit-test bundle has no bridging header, so it
    // reaches the bridge (and its null-handle guards) through these.

    static func surfacePick(handle: UnsafeMutableRawPointer?, sceneNDCX: Float,
                            sceneNDCY: Float, updateReps: Bool) -> SurfacePick? {
        var raw = [Float](repeating: 0, count: SurfacePick.rawCount)
        let flags = raw.withUnsafeMutableBufferPointer { buffer in
            PyMOLBridge_SurfacePick(handle, sceneNDCX, sceneNDCY, updateReps ? 1 : 0,
                                    buffer.baseAddress, Int32(buffer.count))
        }
        return SurfacePick(raw: raw, flags: flags)
    }

    static func surfacePickPrepare(handle: UnsafeMutableRawPointer?, updateReps: Bool) -> Int {
        Int(PyMOLBridge_SurfacePickPrepare(handle, updateReps ? 1 : 0))
    }

    static func surfacePickRelease(handle: UnsafeMutableRawPointer?) -> Int {
        Int(PyMOLBridge_SurfacePickRelease(handle))
    }

    /// The live frame's letterbox aspect (0 = the scene fills the view).
    static func letterboxAspect(handle: UnsafeMutableRawPointer?) -> Float {
        PyMOLBridge_GetLetterboxAspect(handle)
    }

    /// The number of grid cells laid out (#697): 0 when grid_mode is off.
    static func gridSize(handle: UnsafeMutableRawPointer?) -> Int {
        Int(PyMOLBridge_GridSize(handle))
    }

    /// The letterbox aspect the live frame renders the scene into, which
    /// `pickSurface` maps view points through (0 = the scene fills the view,
    /// also before the core or its renderer is up).
    var currentLetterboxAspect: Float {
        guard let instance else { return 0 }
        return Self.letterboxAspect(handle: instance)
    }

    // MARK: - Hover pre-selection preview (issue #165)

    // Trailing coalescer for the hover re-pick so a fast mouse sweep collapses to
    // ~one pick every ~33 ms (mirrors MetalViewport.armPanEndDebounce). Plus a
    // last-NDC gate so a barely-moved pointer doesn't re-pick at all — the actual
    // projection over all atoms is the cost we're throttling.
    private var hoverWork: DispatchWorkItem?
    private var lastHoverNDC: (Float, Float)? = nil
    private var lastHoverFire = Date.distantPast
    private let kHoverInterval = 0.045        // leading-edge throttle: ≤~22 picks/s
    private let kHoverMinNDC: Float = 0.004   // sub-pixel move gate (NDC²-ish)
    /// Whether a hover pick that may have written '_preselect' has run since the
    /// last clear (#694). clearHoverPreview skips its Python select when false,
    /// so a press with nothing previewed (every press in Lights mode) runs no
    /// Python. Starts true so the first clear is unconditional (a session or
    /// script could have left '_preselect' populated).
    private(set) var hoverPreviewMayBeShown = true
    // Separate throttle state for the design-mode hover path so it doesn't
    // interfere with the viewing-mode hover path's NDC gate / work item.
    #if RAYMOL_MPNN
    private var designHoverWork: DispatchWorkItem?
    private var lastDesignHoverNDC: (Float, Float)? = nil
    private var lastDesignHoverFire = Date.distantPast
    #endif

    /// Update the hover pre-selection preview to what a click at (ndcX,ndcY)
    /// would select, without committing to 'sele'. No-op while the feature is
    /// disabled. LEADING-EDGE throttled (+ trailing catch-up) so the preview
    /// tracks CONTINUOUSLY while the pointer sweeps — a pure trailing debounce
    /// only fired once the pointer paused, which read as "hover doesn't work".
    func hoverPreview(_ ndcX: Float, _ ndcY: Float, _ aspect: Float) {
        // Either output is reason enough to pick: the highlight (#165) and the
        // top-right readout (#359) are separately toggleable but share this one
        // pick, so only BOTH being off makes hovering free.
        guard isReady, hoverPreviewEnabled || hoverReadoutEnabled else { return }
        if let last = lastHoverNDC {
            let dx = ndcX - last.0, dy = ndcY - last.1
            if abs(dx) < kHoverMinNDC && abs(dy) < kHoverMinNDC { return }
        }
        lastHoverNDC = (ndcX, ndcY)
        hoverWork?.cancel()
        let fire: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.lastHoverFire = Date()
            let wantsPreview = self.hoverPreviewEnabled
            let wantsInfo = self.hoverReadoutEnabled
            // Only a preview pick writes '_preselect'; a readout-only pick
            // leaves it alone, so it must not make the next clear run Python.
            if wantsPreview { self.hoverPreviewMayBeShown = true }
            self.runPython(
                "from pymol import metal_pick as _mp; "
                + "_mp.hover_preview_at(\(ndcX), \(ndcY), \(aspect), "
                + "\(wantsPreview ? 1 : 0), \(wantsInfo ? 1 : 0))")
            if wantsInfo { self.readHoverInfo() }
        }
        let elapsed = Date().timeIntervalSince(lastHoverFire)
        if elapsed >= kHoverInterval {
            fire()                                  // leading edge — update now
        } else {
            let work = DispatchWorkItem(block: fire) // trailing — final rest position
            hoverWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + (kHoverInterval - elapsed), execute: work)
        }
    }

    /// Cancel any pending hover pick and empty the preview selection. Cheap and
    /// idempotent — safe to call from mouse-down / drag-start / mouse-exit and
    /// when the user toggles the feature off; runs no Python when nothing was
    /// previewed since the last clear (#694).
    func clearHoverPreview() {
        hoverWork?.cancel()
        hoverWork = nil
        lastHoverNDC = nil
        // Drop the readout here too (not only when a pick reports empty space):
        // this is the mouse-exit / drag-start path, where no further pick runs
        // and the chip would otherwise keep naming whatever was last under the
        // cursor.
        if hoverReadout != nil { hoverReadout = nil }
        #if RAYMOL_MPNN
        designHoverWork?.cancel()
        designHoverWork = nil
        lastDesignHoverNDC = nil
        if designMode { MainActor.assumeIsolated { designController.clearHover() } }
        #endif
        // Nothing previewed since the last clear → '_preselect' is already empty;
        // skip the Python (#694: every Lights-mode press used to pay for it).
        guard isReady, hoverPreviewMayBeShown else { return }
        hoverPreviewMayBeShown = false
        // enable=0: never enable '_preselect' — enabling a selection is exclusive
        // and would disable the committed 'sele', hiding its markers. (The
        // renderer draws '_preselect' by membership regardless of enabled state.)
        runPython("from pymol import cmd as _c; _c.select('_preselect', 'none', enable=0)")
    }

    /// Read back the payload the hover pick just wrote and publish the formatted
    /// chip text. Called immediately after the pick on the same thread —
    /// `runPython` runs the interpreter inline, so the file on disk is this
    /// hover's result, not the previous one (same contract readDesignHoverHit
    /// relies on).
    ///
    /// An unreadable payload resolves to nil (chip hidden) rather than being
    /// ignored: keeping the last text on screen would name a residue the cursor
    /// has already left, which is worse than showing nothing.
    private func readHoverInfo() {
        let path = TempChannel.path(TempChannel.Stem.hoverInfo)
        let data = FileManager.default.contents(atPath: path)
        let root = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let text = HoverReadout.text(payload: root)
        if hoverReadout != text { hoverReadout = text }
    }

    #if RAYMOL_MPNN
    /// Design-mode hover: identify the residue under the cursor, update
    /// _preselect for the cyan glow, and update the design controller's
    /// hoveredResidueIndex so the propensity pill row re-renders.
    /// Uses an independent leading-edge throttle (same rate as hoverPreview).
    func hoverDesignPreview(_ ndcX: Float, _ ndcY: Float, _ aspect: Float) {
        guard isReady else { return }
        if let last = lastDesignHoverNDC {
            let dx = ndcX - last.0, dy = ndcY - last.1
            if abs(dx) < kHoverMinNDC && abs(dy) < kHoverMinNDC { return }
        }
        lastDesignHoverNDC = (ndcX, ndcY)
        designHoverWork?.cancel()
        let fire: () -> Void = { [weak self] in
            guard let self else { return }
            self.lastDesignHoverFire = Date()
            self.runHoverDesignPick(ndcX, ndcY, aspect)
            self.readDesignHoverHit()
        }
        let elapsed = Date().timeIntervalSince(lastDesignHoverFire)
        if elapsed >= kHoverInterval {
            fire()
        } else {
            let work = DispatchWorkItem(block: fire)
            designHoverWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + (kHoverInterval - elapsed), execute: work)
        }
    }

    /// Commit a Design-mode residue pick from a viewport tap (iOS). Calls the same
    /// Python hover pick that the hover path uses (hover_design_at writes the hit
    /// JSON synchronously), reads the result back, resolves a full-length residue
    /// index, and hands it to DesignController.tapResidue, which pins or edits the
    /// region per mode. Only acts when the hit lands on the current focus object.
    /// Runs on the main thread (UIKit tap callback); uses MainActor.assumeIsolated
    /// to satisfy Swift Concurrency's actor-isolation check (same pattern as
    /// readDesignHoverHit).
    /// What a `hover_design_at` payload means for the controller.
    ///
    /// Two outcomes that a single `hit == false` cannot express, and conflating them
    /// destroys the user's selection:
    ///   - nil  → the payload could not be READ (missing file, unparseable JSON, no
    ///            `hit` key). The pick told us nothing, so the tap must be a no-op.
    ///   - hit:false → the pick RAN and missed empty space, which must clear 'sele'
    ///            for normal-mode parity.
    /// `hover_design_at` always writes `obj` alongside `hit`, so a decodable payload
    /// carrying `hit` is always a genuine pick result.
    /// Static and payload-in so the distinction is unit-testable without an engine.
    static func designPickOutcome(payload: [String: Any]?)
        -> (object: String, chain: String, resi: String, hit: Bool)? {
        guard let root = payload, let hit = root["hit"] as? Bool else { return nil }
        return (object: hit ? (root["obj"] as? String ?? "") : "",
                chain: root["chain"] as? String ?? "",
                resi: root["resi"] as? String ?? "",
                hit: hit)
    }

    /// Read a hover-pick payload file and deliver the outcome — or deliver NOTHING
    /// when the payload cannot be read (no file, non-JSON bytes, JSON that is not an
    /// object, no `hit` key). `deliver` reaching the controller is the decision this
    /// function exists to make: `handleViewportHit(object: "")` CLEARS 'sele', so an
    /// unreadable payload must not be routed at all. Static, file-in, closure-out, so
    /// the guard itself is testable without a live core.
    static func routeDesignPick(payloadPath: String,
                                deliver: (_ object: String, _ chain: String,
                                          _ resi: String, _ hit: Bool) -> Void) {
        guard let data = FileManager.default.contents(atPath: payloadPath) else { return }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let out = designPickOutcome(payload: root) else { return }
        deliver(out.object, out.chain, out.resi, out.hit)
    }

    /// Run `hover_design_at`, which always writes '_preselect', and arm the
    /// hover clear (#694). Every caller goes through here so none can leave a
    /// glow that a later `clearHoverPreview` would skip.
    private func runHoverDesignPick(_ ndcX: Float, _ ndcY: Float, _ aspect: Float) {
        hoverPreviewMayBeShown = true
        runPython("from pymol import metal_pick as _mp; _mp.hover_design_at(\(ndcX), \(ndcY), \(aspect))")
    }

    func designPickResidue(ndcX: Float, ndcY: Float, aspect: Float) {
        guard designMode, isReady else { return }
        runHoverDesignPick(ndcX, ndcY, aspect)
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("pymol_hover_design.json")
        // An unreadable payload must NOT reach the controller: `handleViewportHit`
        // with an empty object CLEARS 'sele', so treating "I could not read the
        // pick" as "the pick missed" would silently destroy the user's selection.
        // A genuine MISS does still reach it: an empty-space tap clears the
        // selection (normal-mode parity). The old early return on `hit == false`
        // made empty taps silently inert. An empty `object` is exactly what the
        // macOS path already delivers on a miss (longPressPick builds LongPressHit
        // with obj: "" and isEmpty: true), so both platforms converge.
        PyMOLEngine.routeDesignPick(payloadPath: path) { obj, chain, resi, hit in
            MainActor.assumeIsolated {
                designController.handleViewportHit(object: obj, chain: chain,
                                                   resi: resi, hasResidue: hit)
            }
        }
    }

    /// Read back pymol_hover_design.json (written synchronously by hover_design_at)
    /// and update the design controller's hover state.
    /// Called from the fire closure which already runs on the main queue
    /// (DispatchQueue.main / @MainActor); uses MainActor.assumeIsolated to
    /// satisfy the Swift Concurrency actor-isolation check (macOS 14+).
    private func readDesignHoverHit() {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("pymol_hover_design.json")
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            MainActor.assumeIsolated { designController.clearHover() }
            return
        }
        let hit = (root["hit"] as? Bool) ?? false
        if hit {
            let obj   = root["obj"]   as? String ?? ""
            let chain = root["chain"] as? String ?? ""
            let resi  = root["resi"]  as? String ?? ""
            MainActor.assumeIsolated {
                if obj == designController.focusObject {
                    designController.setHovered(chain: chain, resi: resi)
                } else {
                    designController.clearHover()
                }
            }
        } else {
            MainActor.assumeIsolated { designController.clearHover() }
        }
    }
    #endif

    /// iOS long-press: identify the atom/residue under the press (read-only —
    /// does NOT change the selection) and publish it so ContentView can show the
    /// context menu. pick_info_at writes the hit JSON to the temp dir, which we
    /// read back synchronously (this runs on the main thread from the gesture).
    func longPressPick(ndcX: Float, ndcY: Float, aspect: Float) {
        guard isReady else { return }
        runPython("from pymol import metal_pick as _mp; _mp.pick_info_at(\(ndcX), \(ndcY), \(aspect))")
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("pymol_longpress.json")
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        let hit = (root["hit"] as? Bool) ?? false
        longPressHit = LongPressHit(
            isEmpty: !hit,
            obj: root["obj"] as? String ?? "",
            chain: root["chain"] as? String ?? "",
            resi: root["resi"] as? String ?? "",
            resn: root["resn"] as? String ?? "",
            name: root["name"] as? String ?? "",
            sel: root["sel"] as? String ?? "")
    }

    // MARK: - Render loop hooks (called by MetalViewport)

    func idle() {
        guard let inst = instance else { return }
        _ = PyMOLBridge_Idle(inst)
    }

    // Posted to force the MetalViewport off its on-demand gate for one frame.
    // The coordinator observes this (same handler as wake) and renders once
    // unconditionally. Needed when a command changes what's displayed but the
    // core's redisplay flag doesn't reach the next draw(in:) — notably a
    // per-object `set state` / movie `frame` scrub AFTER a movie exists, where
    // the flag is otherwise consumed before the gate checks it (issue #132).
    static let forceRedrawNotification = Notification.Name("PyMOLEngine.forceRedraw")

    // Request a single unconditional viewport repaint. Cheap (one extra frame);
    // safe during mplay (that path already renders every tick, so an extra
    // forced frame is a no-op there). Main-thread only — the coordinator kicks
    // an immediate draw() which must run on the UI thread.
    func requestViewportRedraw() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: PyMOLEngine.forceRedrawNotification, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: PyMOLEngine.forceRedrawNotification, object: nil)
            }
        }
    }

    func reshape(width: Int, height: Int) {
        guard let inst = instance else { return }
        PyMOLBridge_Reshape(inst, Int32(width), Int32(height))
    }

    // Last backing scale handed to the core, so the per-tick call is one compare.
    private var appliedDisplayScale = 0

    /// Match the core's display_scale_factor to the viewport screen's backing
    /// scale (2 on Retina, 3 on most iPhones). label_size is in points, so
    /// without this Retina labels render at half size. Called every render
    /// tick: it also follows the window between Retina and 1x displays.
    func syncDisplayScale(_ scale: CGFloat) {
        let s = Int(scale.rounded())
        guard s >= 1, s != appliedDisplayScale, let inst = instance else { return }
        appliedDisplayScale = s
        PyMOLBridge_SetDisplayScale(inst, Int32(s))
    }

#if DEBUG
    /// What the viewport hands the core for a pointer: a PyMOL button or
    /// drag event (the camera path), or a click's atom pick.
    enum ViewportInputEvent: Equatable {
        case button(button: Int32, state: Int32, x: Int32, y: Int32, modifiers: Int32)
        case drag(x: Int32, y: Int32, modifiers: Int32)
        case pick(ndcX: Float, ndcY: Float)
        case center(ndcX: Float, ndcY: Float)
    }

    /// Test seam (#622's routing tests): while set, `button`, `drag` and
    /// `pick` report here INSTEAD of reaching the core, so a test can drive
    /// MetalViewport's handlers and see what reached the camera path without
    /// moving the shared engine's camera (the core runs queued mouse input
    /// in the next rendered frame). Compiled out of Release.
    var viewportInputTap: ((ViewportInputEvent) -> Void)? = nil
#endif

    func button(_ btn: Int32, state: Int32, x: Int32, y: Int32, modifiers: Int32) {
#if DEBUG
        if let viewportInputTap {
            viewportInputTap(.button(button: btn, state: state, x: x, y: y, modifiers: modifiers))
            return
        }
#endif
        guard let inst = instance else { return }
        PyMOLBridge_Button(inst, btn, state, x, y, modifiers)
    }

    func drag(x: Int32, y: Int32, modifiers: Int32) {
#if DEBUG
        if let viewportInputTap {
            viewportInputTap(.drag(x: x, y: y, modifiers: modifiers))
            return
        }
#endif
        guard let inst = instance else { return }
        PyMOLBridge_Drag(inst, x, y, modifiers)
    }

    // Explicit camera-dolly zoom: frac > 0 zooms IN, frac < 0 zooms OUT.
    // Used by the pinch/scroll gestures instead of the scroll-wheel BUTTON path,
    // because PyMOL's default three_button_viewing binds the bare wheel to
    // 'slab' (clip), not zoom. The dolly distance is scaled by the current slab
    // depth (front+back)/2 so the feel is scene-size-independent, mirroring
    // cButModeZoomForward. get_view() here is the embedded 18-float layout
    // (front=v[15], back=v[16]). move('z', +d) moves the camera in → zoom in.
    func zoomBy(_ frac: Float) {
        guard isReady, frac.isFinite, abs(frac) > 1e-5 else { return }
        runPython("from pymol import cmd as _zc\n"
            + "_zv = _zc.get_view()\n"
            + "_zc.move('z', (_zv[15] + _zv[16]) * 0.5 * (\(frac)))")
    }

    // Absolute zoom: set the apparent magnification `mag` (independent of the Lens
    // control). Target camera distance = radius / (mag * tan(fov/2)); dolly the
    // camera there via move('z', current - target). `radius`/`fovDeg` come from the
    // scene poll (same values used to display the slider), so the target distance
    // is consistent with the shown magnification. move z + = camera moves in.
    func setZoomMagnification(_ mag: Double, radius: Double, fovDeg: Double) {
        guard isReady, radius > 0, mag > 0 else { return }
        let t = tan(fovDeg * .pi / 360.0)
        guard t > 1e-6 else { return }
        let target = radius / (mag * t)
        guard target.isFinite, target > 0.01 else { return }
        runPython("from pymol import cmd as _zc\n"
            + "_zv = _zc.get_view()\n"
            + "_cur = abs(_zv[11])\n"
            + "_zc.move('z', _cur - \(target))")
    }

    /// Fire a cmd.set_key binding by canonical PyMOL key token, returning
    /// whether one existed. The caller consumes the key event iff this is true,
    /// which is what lets an unbound ⌃D fall through to the Design menu item
    /// while a user-bound ⌃D shadows it (#258).
    ///
    /// Synchronous and in-process (same model as `complete(_:)`), so the answer
    /// is available while the NSEvent monitor still has to decide.
    func invokeKeyBinding(_ token: String) -> Bool {
        guard isReady, !token.isEmpty else { return false }
        return PyMOLBridge_InvokeKey(token) == 1
    }

    /// True iff `token` is an ALT-/CTSH- key whose binding the user defined (it
    /// differs from stock PyMOL's). The key monitor asks before taking such an
    /// event from the focused command line, when the "Send Key Bindings to
    /// Viewport While Typing" toggle is on (#261). Invokes nothing.
    func isUserBoundKey(_ token: String) -> Bool {
        guard isReady, !token.isEmpty else { return false }
        return PyMOLBridge_IsUserBoundKey(token) == 1
    }

    func renderMetal() {
        guard let inst = instance else { return }
        PyMOLBridge_RenderMetal(inst)
    }

    func pushValidContext() {
        guard let inst = instance else { return }
        PyMOLBridge_PushValidContext(inst)
    }

    func popValidContext() {
        guard let inst = instance else { return }
        PyMOLBridge_PopValidContext(inst)
    }

    // Construct the Metal renderer from the MTKView (idempotent in the bridge).
    func setupMetalRenderer(view: MTKView) {
        guard let inst = instance else { return }
        PyMOLBridge_SetupMetalRenderer(inst, Unmanaged.passUnretained(view).toOpaque())
    }

    // Render one live frame at width x height (backing pixels).
    //
    // The view — not a drawable — is what gets handed over: the bridge acquires
    // the CAMetalDrawable itself, after the scene has been encoded, since only
    // the final post pass writes to it (#396). Returns false when no drawable
    // arrived, i.e. nothing was presented and the caller should render again.
    @discardableResult
    func renderMetalFrame(view: MTKView, width: Int, height: Int, airTick: Bool = false) -> Bool {
        guard let inst = instance else { return false }
        let vPtr = Unmanaged.passUnretained(view).toOpaque()
        return PyMOLBridge_RenderMetalFrame(inst, vPtr, Int32(width), Int32(height), airTick ? 1 : 0) != 0
    }

    /// Live Metal frames committed but not yet completed on the GPU. The render
    /// loop caps this (RenderGate.maxFramesInFlight) so it skips a tick instead
    /// of queueing frames the GPU cannot retire.
    var metalFramesInFlight: Int {
        guard let inst = instance else { return 0 }
        return Int(PyMOLBridge_MetalFramesInFlight(inst))
    }

    /// Current `metal_raytrace` setting — the GPU-bound case, which the render
    /// loop runs at a lower tick rate.
    var metalRayTracing: Bool {
        guard let inst = instance else { return false }
        return PyMOLBridge_GetMetalRaytrace(inst) != 0
    }

    /// Whether the light rig's dust moves on its own (#618): the rig is on
    /// with dust and dust_speed, the dust clock is not pinned, no movie plays
    /// and something is shown. The render loop asks this only on a tick its
    /// redraw policy (AirRedrawGate) allows, and renders a frame when it is
    /// true. Plain C++ through the bridge, no Python. Main thread only, and
    /// false while a movie export owns the core.
    var lightAirAnimating: Bool {
        guard let inst = instance, !exportRenderActive else { return false }
        return PyMOLBridge_AirAnimating(inst) != 0
    }

    // MARK: - Polling

    private func pollFeedback() {
        guard let inst = instance else { return }
        // While a movie export owns the core off the main thread, skip polling —
        // reading feedback here is a core access that would race the exclusive
        // exporter (which reshapes global state). The exporter drives its own
        // progress, so nothing is lost. (#58 L-59)
        if exportRenderActive { return }
        guard let cStr = PyMOLBridge_GetFeedback(inst) else { return }
        let text = String(cString: cStr)
        PyMOLBridge_FreeFeedback(cStr)
        if !text.isEmpty {
            // Check for ObjectPanel feedback before appending to log
            for line in text.components(separatedBy: "\n") {
                // The Theme studio's restore is over once its own line is read
                // (it still goes on to the console below).
                if line == "THEMEPREVIEW:restore" || line.hasPrefix("THEMEPREVIEW_ERR:restore") {
                    themeRestorePending = false
                }
                if line.hasPrefix("OBJPANEL:") {
                    parseObjectPanelFeedback(line)
                } else if line.hasPrefix("OBJDETAIL:") {
                    parseObjectDetailFeedback(line)
                } else if line.hasPrefix("SESSIONVP:") {
                    let parts = line.dropFirst("SESSIONVP:".count).split(separator: ",")
                    if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), h > 0 {
                        let aspect = Float(w / h)
                        DispatchQueue.main.async { self.setLetterboxAspect(aspect) }
                    }
                } else if line.hasPrefix("SEQPANEL:") {
                    parseSequencePanelFeedback(line)
                } else if line.hasPrefix("SEQSEL:") {
                    parseSequenceSelectionFeedback(line)
                } else if line.hasPrefix("PLAYBACK:") {
                    parsePlaybackFeedback(line)
                } else if line.hasPrefix("PLAYBACK_ERR:") {
                    // swallow (don't flood the log with poll errors)
                } else if let (old, new) = Self.sceneRenameEvent(line) {
                    // A scene renamed from the console, Python or MCP (#655):
                    // re-key the Timeline's copy of the name too.
                    DispatchQueue.main.async {
                        let updated = Self.renamingScene(in: self.timelineItems, from: old, to: new)
                        if updated != self.timelineItems { self.timelineItems = updated }
                    }
                } else if line == "TIMELINE:ready" {
                    // A .pse load or reinitialize replaced the Timeline (#901).
                    // Read now, while the file is the one this line announces.
                    let path = TempChannel.path(TempChannel.Stem.timeline)
                    if let data = FileManager.default.contents(atPath: path),
                       let restored = Self.timelineRestorePayload(data) {
                        // Read now, in feedback order (see themeRestorePending).
                        let replacedSession = !themeRestorePending
                        DispatchQueue.main.async {
                            // A per-object player outlives the session it was
                            // started in, and would drive a restored object of
                            // the same name. runCommandCore stops them before a
                            // load it runs; this catches loads that bypass it
                            // (MCP, Python `cmd.load`). The Theme studio's
                            // restore is the same session: they keep playing.
                            // Not released: a restored .pse carries its
                            // objects' own states.
                            if replacedSession { self.stopAllObjectStates() }
                            self.applyRestoredTimeline(restored.items, untrackedMovie: restored.untrackedMovie)
                        }
                    }
                } else if line.hasPrefix("MOVIEEXPORT:") {
                    // cmd.movie_export (#581): a scripted export request.
                    let json = String(line.dropFirst("MOVIEEXPORT:".count))
                    DispatchQueue.main.async { self.startScriptedMovieExport(json) }
                } else if line.hasPrefix("SELPREVIEW:") {
                    let v = String(line.dropFirst("SELPREVIEW:".count))
                    let count = Int(v)
                    DispatchQueue.main.async { self.selectionPreviewCount = count }
                } else if line.hasPrefix("MEASURE:") {
                    parseMeasureFeedback(line)
                } else if line.hasPrefix("MEASURE_ERR:") {
                    // swallow
                } else if line.hasPrefix("MATERIALS:") {
                    parseMaterialsFeedback(line)
                } else if line.hasPrefix("MATKNOBS:") {
                    parseMaterialKnobsFeedback(line)
                } else if line.hasPrefix("LOOKS:") {
                    if let looks = PyMOLEngine.parseLooks(line) {
                        DispatchQueue.main.async { self.materialLooks = looks }
                    }
                } else if line.hasPrefix("SETTINGS:ready") {
                    loadSettingsCatalogFile()
                } else if line.hasPrefix("SETTINGS:err") {
                    // swallow
                } else if line.hasPrefix("SETVAL:") {
                    parseSetValFeedback(line)
                } else if line.hasPrefix("WEIGHTS:") {
                    // Model-weight download progress (#284). NOT inside an os(macOS)
                    // guard like PREDICT: below — WeightCache is plain Python and the
                    // sheet is platform-neutral, so gating it here would leave iOS
                    // silently frozen the day a downloadable bundle ships there.
                    parseWeightsFeedback(line)
                } else if line.hasPrefix("MSA:") {
                    // Swallowed, now that the object panel's ALIGNMENTS section shows a
                    // search while it runs (#298). Until it did, this marker had no
                    // branch at all and fell through to the console below, where each
                    // search printed several lines of raw JSON — the only indication a
                    // search was happening, and not a deliberate one.
                    //
                    // Nothing is parsed here on purpose: the marker fires exactly twice
                    // (worker start, worker settle), so it cannot drive a row that shows
                    // the phase advancing. The panel's 500 ms poll reads the live state
                    // instead. The human-readable account of what landed or failed is
                    // printed separately, by msa.pump(), and is not this.
                } else if line.hasPrefix("PREDICT:") {
                    // Structure prediction (#224). cmd.predict writes a request JSON to
                    // the temp dir and prints this marker; there is no Python->Swift call
                    // path, so this poll IS the invocation. The ROUTER picks the runtime
                    // from the request, so no manager sees a job that is not its own.
                    // Deliberately NOT inside the
                    // MAS-restricted #if used for MCP: below -- prediction ships in every
                    // build, on both platforms. No #if at all now: on iOS the marker can
                    // only be printed if cmd.predict got past host.available(), which is
                    // false unless PyMOLBridge.mm exported RAYMOL_PREDICT_HOST — and it
                    // does not in the Simulator. The platform gate lives there and in
                    // PredictAvailability, so a guard here would only be a third place to
                    // forget.
                    InferenceRouter.handle(marker: line)
                } else if line.hasPrefix("DESIGN_FORM:ready") {
                    #if os(macOS)
                    parseDesignFormFeedback()
                    #endif
                } else if line.hasPrefix("DESIGN_FORM:err") {
                    // Swallowed for the reason PREDICT_FORM:err is: a resolve error is
                    // already carried in the payload's `error` field on a normal `ready`,
                    // so this only fires if the WRITE failed, which the bar surfaces as a
                    // stale form rather than as a second error channel.
                } else if line.hasPrefix("PREDICT_FORM:ready") {
                    parsePredictFormFeedback()
                } else if line.hasPrefix("PREDICT_FORM:err") {
                    // swallow — a resolve error is already carried in the JSON payload's
                    // `error` field on a normal `ready`; this only fires if the write
                    // itself failed, which the bar surfaces as a stale form.
                } else if line.hasPrefix("MCP:") {
                    #if os(macOS) && !RAYMOL_MAS_RESTRICTED
                    let body = String(line.dropFirst("MCP:".count))
                    if let colon = body.firstIndex(of: ":") {
                        let kind = String(body[..<colon])
                        let b64 = String(body[body.index(after: colon)...])
                        let detail = Data(base64Encoded: b64)
                            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        DispatchQueue.main.async {
                            MCPServerManager.shared.handleFeedbackEvent(kind, detail)
                        }
                    }
                    #endif
                } else if !line.isEmpty {
                    DispatchQueue.main.async {
                        self.feedbackLog.append(line)
                        // Cap the log so it can't grow unbounded and thrash the
                        // SwiftUI list (which would starve the render/input loop).
                        if self.feedbackLog.count > 400 {
                            self.feedbackLog.removeFirst(self.feedbackLog.count - 400)
                        }
                    }
                }
            }
        }
    }

    // Run MCP tool work queued from the in-process server's HTTP request threads
    // on THIS (main) thread — the only thread where touching the embedded core is
    // safe (off-main cmd calls race SceneRenderMetal / corrupt the interpreter).
    // raymol_mcp.mainthread.run_on_main enqueues from the handler thread and blocks
    // until we drain here, once per ~100ms Timer tick. Gated on the server running
    // so there's no per-tick bridge call when MCP is off. A queued op runs
    // synchronously (it can block this tick — the same on-main invariant runHeavy
    // relies on); when idle the drain is an instant empty-queue check.
    private func drainMCPMainQueue() {
        #if os(macOS) && !RAYMOL_MAS_RESTRICTED
        guard isReady, MCPServerManager.shared.isRunning else { return }
        PyMOLBridge_RunPython("import raymol_mcp.mainthread as _mt; _mt.drain_main_thread_queue()")
        #endif
    }

    private var objectPollCounter = 0

    private func pollObjects() {
        // Poll every 5th tick (~500ms at 100ms timer) to avoid flooding
        objectPollCounter += 1
        guard objectPollCounter % 5 == 0 else { return }

        // Re-ask for the material table if the startup request never landed.
        // AFTER the tick guard on purpose: the retries want to be spread over a
        // couple of seconds, which is the timescale a slow Python layer would
        // need, not crammed into the first 500ms. A no-op once the table is in.
        requestMaterialsIfNeeded()

        // Keep the sequence-panel selection highlight in sync with the active
        // selection (3D-view picks/selects reflect in the sequence).
        if sequenceVisible {
            fetchSequenceSelection()
        }

        // Run via runPython (raw PyRun), NOT runCommand/cmd.do — cmd.do echoes
        // the whole command block into the feedback log every poll, which floods
        // the log and starves the UI. The print('OBJPANEL:ready') still reaches
        // the feedback buffer (parsed by pollFeedback); only the echo is avoided.
        // poll_panel writes the list to a temp file and prints just that marker,
        // so the payload can't overflow the ~1KB feedback-line cap (#231).
        // Quiet: a poll must not cost a re-render of a static scene.
        runPythonQuiet("from pymol import appkit_inspector as _ai\n_ai.poll_panel()")

        pollDetails()
        // Discover/refresh the timeline length + frame (cheap). Fast updates
        // during playback are handled by pollPlayback() on the 100ms tick.
        pollPlayback()
    }

    // Query active reps + per-rep settings + scene globals for the currently
    // EXPANDED object cards only (collapsed cards cost nothing). Emits an
    // OBJDETAIL feedback line via the bundled appkit_inspector module.
    // Public trigger: poll the expanded object's rep detail RIGHT NOW instead of
    // waiting up to ~500ms for the next pollObjects tick. Called when a card is
    // expanded so the rep list appears immediately (otherwise a heavy surface
    // build can starve the timer and the card lingers on "No representations").
    func refreshExpandedDetail() {
        pollDetails()
    }

    private func pollDetails() {
        // Always run (cheap when nothing expanded — just the ~8 scene gets) so
        // the Scene card stays fresh; per-object rep detail is queried only for
        // expanded cards.
        // At most one object card is open; the SCENE sentinel polls no object.
        var names: [String] = []
        if let d = expandedDetail, d != Self.sceneDetailKey { names = [d] }
        let pyList = names.map { "'\($0.replacingOccurrences(of: "'", with: ""))'" }.joined(separator: ", ")
        runPythonQuiet("from pymol import appkit_inspector as _ai\n_ai.poll([\(pyList)])")
    }

    #if os(macOS)
    /// The Binder Design bar's resolved target. The peer of
    /// ``parsePredictFormFeedback()``, and file-based for the same reason: the payload can
    /// exceed PyMOL's ~1KB feedback-line cap, so only the marker rides the line.
    ///
    /// A missing or undecodable file returns silently and leaves the bar showing its last
    /// resolve. That is deliberate: this runs off a 100 ms poll, and a throw here would
    /// take the whole feedback drain down.
    func parseDesignFormFeedback() {
        let path = TempChannel.path(TempChannel.Stem.designForm)
        guard let data = FileManager.default.contents(atPath: path),
              let payload = try? JSONDecoder().decode(DesignFormPayload.self, from: data)
        else { return }
        DispatchQueue.main.async { [weak self] in
            self?.binderDesignController.loadFormPayload(payload)
        }
    }

    #endif

    func parsePredictFormFeedback() {
        let path = TempChannel.path(TempChannel.Stem.predictForm)
        guard let data = FileManager.default.contents(atPath: path),
              let payload = try? JSONDecoder().decode(PredictFormPayload.self, from: data)
        else { return }
        DispatchQueue.main.async { [weak self] in
            self?.predictController.loadFormPayload(payload)
        }
    }

    // Parse the inspector JSON (written by appkit_inspector.poll to a temp file;
    /// `MATERIALS:[[id,name],...]` — the material table, once per session.
    ///
    /// Static and pure so it can be tested without standing up an engine (which
    /// starts the core). Returns nil for anything it cannot use, and the caller
    /// then keeps the table it already has: emptying the dropdowns mid-session
    /// because one payload was malformed would be worse than ignoring it.
    static func parseMaterials(_ line: String) -> [(id: Int, name: String)]? {
        let json = String(line.dropFirst("MATERIALS:".count))
        guard let data = json.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]]
        else { return nil }
        var out: [(id: Int, name: String)] = []
        for r in rows where r.count >= 2 {
            // Ids are table rows, not positions: `marble` is 7. A row that is
            // not an (Int, String) pair is dropped rather than guessed at.
            if let i = r[0] as? Int, let n = r[1] as? String { out.append((id: i, name: n)) }
        }
        return out.isEmpty ? nil : out
    }

    /// One object's `objmeta` entry -> ObjStateMeta.
    ///
    /// Static so a test can exercise it without an engine, the way
    /// parseMaterials is. The DEFAULTS are the point: they match
    /// each setting's own, so a payload from a build that predates a key reads
    /// as "not set" rather than as a value the user chose. `peel` in
    /// particular defaults to -1 (AUTO) and not 0 — 0 means the user turned
    /// peeling off, which is a different claim.
    static func parseObjMeta(_ m: [String: Any]) -> ObjStateMeta {
        ObjStateMeta(
            state: (m["state"] as? NSNumber)?.intValue ?? 1,
            overlayAll: ((m["all"] as? NSNumber)?.intValue ?? 0) != 0,
            titles: (m["titles"] as? [Any])?.map { $0 as? String ?? "" } ?? [],
            peel: (m["peel"] as? NSNumber)?.intValue ?? -1,
            peelResolved: ((m["peel_resolved"] as? NSNumber)?.intValue ?? 0) != 0,
            // This one breaks the "default to the setting's own" rule above, on
            // purpose: it is a GATE, not a value. A payload that predates it
            // renders no row rather than a row in a neutral state, which is the
            // safe direction — an inert control on an object it does not apply
            // to is worse than a missing one.
            hasPeelRow: ((m["peel_row"] as? NSNumber)?.intValue ?? 0) != 0,
            atomCount: (m["natoms"] as? NSNumber)?.intValue)
    }

    /// Ask the core for the material table, unless we already have it.
    ///
    /// Bounded: the table cannot change within a session, so after a handful of
    /// silent failures something is wrong in a way re-asking will not fix, and
    /// re-asking forever would put a Python call on every poll tick.
    func requestMaterialsIfNeeded() {
        guard materialNames.isEmpty, materialRequests < 5 else { return }
        materialRequests += 1
        runPythonQuiet("from pymol import appkit_inspector as _ai\n_ai.poll_materials()")
    }

    private func parseMaterialsFeedback(_ line: String) {
        guard let out = PyMOLEngine.parseMaterials(line) else { return }
        DispatchQueue.main.async { self.materialNames = out }
    }

    private func parseMaterialKnobsFeedback(_ line: String) {
        guard let (id, knobs) = PyMOLEngine.parseMaterialKnobs(line) else { return }
        DispatchQueue.main.async { self.materialKnobs[id] = knobs }
    }

    /// `MATKNOBS:<id>:[[suffix, label, min, max, control], ...]` -> (id, knobs),
    /// `control` being "slider" or "toggle" (#590; absent reads as a slider). One
    /// line per material: the whole table in one line is over PyMOL's ~1024-
    /// char feedback cap, and a split line would not parse.
    static func parseMaterialKnobs(_ line: String) -> (Int, [MaterialKnobInfo])? {
        guard line.hasPrefix("MATKNOBS:") else { return nil }
        let rest = line.dropFirst("MATKNOBS:".count)
        guard let colon = rest.firstIndex(of: ":"), let id = Int(rest[..<colon]) else { return nil }
        let json = String(rest[rest.index(after: colon)...])
        guard let data = json.data(using: .utf8),
              let ks = try? JSONSerialization.jsonObject(with: data) as? [[Any]]
        else { return nil }
        let knobs: [MaterialKnobInfo] = ks.compactMap { k in
            guard k.count >= 4, let s = k[0] as? String, let l = k[1] as? String,
                  let lo = (k[2] as? NSNumber)?.doubleValue,
                  let hi = (k[3] as? NSNumber)?.doubleValue, lo < hi else { return nil }
            let toggle = k.count >= 5 && (k[4] as? String) == "toggle"
            return MaterialKnobInfo(suffix: s, label: l, min: lo, max: hi, toggle: toggle)
        }
        return (id, knobs)
    }

    /// `LOOKS:[[name, label, material], ...]` -> the Look menu's entries.
    static func parseLooks(_ line: String) -> [MaterialLook]? {
        guard line.hasPrefix("LOOKS:"),
              let data = String(line.dropFirst("LOOKS:".count)).data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]]
        else { return nil }
        let out: [MaterialLook] = rows.compactMap { r in
            guard r.count >= 3, let n = r[0] as? String, let l = r[1] as? String,
                  let m = r[2] as? String, !n.isEmpty else { return nil }
            return MaterialLook(name: n, label: l, material: m)
        }
        return out.isEmpty ? nil : out
    }

    /// A rep payload's `material` entry -> MaterialCustomState, or nil.
    static func parseMaterialCustom(_ r: [String: Any]) -> MaterialCustomState? {
        guard let m = r["material"] as? [String: Any] else { return nil }
        var st = MaterialCustomState()
        st.drawn = (m["drawn"] as? NSNumber)?.intValue ?? 0
        if let ks = m["knobs"] as? [String: Any] {
            for (k, v) in ks { st.knobs[k] = (v as? NSNumber)?.doubleValue ?? 0 }
        }
        if let cs = m["custom"] as? [Any] {
            st.custom = Set(cs.compactMap { $0 as? String })
        }
        if let ss = m["set"] as? [Any] {
            st.set = ss.compactMap { $0 as? String }
        }
        st.follows = (m["follows"] as? NSNumber)?.boolValue ?? false
        return st
    }

    // the feedback line is just the "OBJDETAIL:ready" trigger) → objectDetails +
    // sceneState. File-based to avoid the ~1KB feedback-line cap splitting the
    // payload and leaking continuation lines into the terminal log.
    func parseObjectDetailFeedback(_ line: String) {
        let path = TempChannel.path(TempChannel.Stem.objectDetail)
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        var details: [String: [RepState]] = [:]
        if let detail = root["detail"] as? [String: Any] {
            for (obj, repsAny) in detail {
                guard let reps = repsAny as? [[String: Any]] else { continue }
                details[obj] = reps.map { r in
                    var values: [String: Double] = [:]
                    if let vals = r["vals"] as? [String: Any] {
                        for (k, v) in vals { values[k] = (v as? NSNumber)?.doubleValue ?? 0 }
                    }
                    var settingColors: [String: String] = [:]
                    if let cols = r["colors"] as? [String: Any] {
                        for (k, v) in cols { settingColors[k] = v as? String ?? "inherit" }
                    }
                    var atomTransp: AtomTransp? = nil
                    if let at = r["atom_transp"] as? [String: Any],
                       let setting = at["setting"] as? String {
                        atomTransp = AtomTransp(
                            setting: setting,
                            min: (at["min"] as? NSNumber)?.doubleValue ?? 0,
                            max: (at["max"] as? NSNumber)?.doubleValue ?? 0)
                    }
                    return RepState(
                        rep: r["rep"] as? String ?? "",
                        visible: ((r["vis"] as? NSNumber)?.intValue ?? 1) != 0,
                        values: values,
                        color: r["color"] as? String ?? "inherit",
                        settingColors: settingColors,
                        atomTransp: atomTransp,
                        material: PyMOLEngine.parseMaterialCustom(r))
                }
            }
        }

        var scene = SceneState()
        if let sc = root["scene"] as? [String: Any] {
            for (k, v) in sc {
                if k == "bg", let arr = v as? [Any] {
                    scene.bg = arr.map { ($0 as? NSNumber)?.doubleValue ?? 0 }
                } else if k == "outline_rgb", let arr = v as? [Any] {
                    scene.outlineColor = arr.map { ($0 as? NSNumber)?.doubleValue ?? 0 }
                } else {
                    scene.values[k] = (v as? NSNumber)?.doubleValue ?? 0
                }
            }
        }

        var meta: [String: ObjStateMeta] = [:]
        if let om = root["objmeta"] as? [String: Any] {
            for (obj, mAny) in om {
                guard let m = mAny as? [String: Any] else { continue }
                meta[obj] = PyMOLEngine.parseObjMeta(m)
            }
        }

        // Note-linked full-scene bookmarks are implementation details. Keep them
        // inside the .pse for reliable restoration without cluttering the user's
        // Scenes panel, timeline composer, or viewport scene chips.
        let scenes = ((root["scenes"] as? [String]) ?? [])
            .filter { !$0.hasPrefix("__raymol_note_") }
        let curScene = (root["cur_scene"] as? String) ?? ""

        DispatchQueue.main.async {
            // Equality-guard: the ~500ms poll re-emits identical detail most of
            // the time; re-publishing unchanged values re-renders the inspector
            // and resets any open menu to the top. Only assign on real changes.
            if self.objectDetails != details { self.objectDetails = details }
            if self.sceneState != scene { self.sceneState = scene }
            if self.objectMeta != meta { self.objectMeta = meta }
            if self.sceneNames != scenes { self.sceneNames = scenes }
            if self.currentScene != curScene { self.currentScene = curScene }
        }
    }

    // Parse PLAYBACK:<json> → currentFrame / frameCount / isPlaying / fps / loop.
    // Mirrors core state; never overrides a user scrub in progress.
    func parsePlaybackFeedback(_ line: String) {
        let js = String(line.dropFirst("PLAYBACK:".count))
        guard let data = js.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        let frame = (root["frame"] as? NSNumber)?.intValue ?? 1
        let count = max((root["count"] as? NSNumber)?.intValue ?? 1, 1)
        let playing = ((root["playing"] as? NSNumber)?.intValue ?? 0) != 0
        let loop = ((root["loop"] as? NSNumber)?.intValue ?? 1) != 0
        let fps = (root["fps"] as? NSNumber)?.doubleValue ?? 15

        DispatchQueue.main.async {
            // Equality-guard every assignment: a @Published set fires the
            // publisher even when the value is unchanged, so unguarded writes
            // here would re-render the transport bar on every poll. Only the
            // genuinely-changing currentFrame ticks during playback.
            let pb = self.playback
            if pb.frameCount != count { pb.frameCount = count }
            if pb.isPlaying != playing { pb.isPlaying = playing }
            if pb.movieLoop != loop { pb.movieLoop = loop }
            if fps > 0 && pb.movieFPS != fps { pb.movieFPS = fps }
            // Don't fight an active drag; otherwise track the core frame.
            if !self.isScrubbing {
                let f = min(max(frame, 1), count)
                if pb.currentFrame != f { pb.currentFrame = f }
            }
            // The transport-bar visibility gate (observed by `engine`) flips
            // only when crossing the 1-frame threshold — not per frame.
            let has = count > 1
            if self.hasTimeline != has { self.hasTimeline = has }
        }
    }

}

// MARK: - Data models
// ObjectEntry is the canonical model, defined in ObjectPanel.swift.
// MoleculeObject is a typealias for backward compatibility.
typealias MoleculeObject = ObjectEntry

// MARK: - Lights bar actions (#619)

extension LightsAction {
    /// What the engine runs for a Lights button: a `lights` console command,
    /// or (Revert, Revert this light) one Python call.
    enum Invocation: Equatable {
        case command(String)
        case python(String)
    }

    /// The command or Python for this action; nil when a name is not a light or
    /// preset name, or an air value is not one the `atmosphere` command takes,
    /// so nothing is run (no quoting is ever needed). The command strings are
    /// pinned by LightsActionInvocationTests and, run through the core, by
    /// testing/tests/raymol/lighting_mode.py TestBarCommands (the highlight
    /// strings by lighting_gizmo.py TestHighlightCommand, the aim=centre
    /// string by lighting_gizmo.py TestAimCentreCommand, the rename string by
    /// lighting_mode.py TestBarCommands, the Atmosphere
    /// card's by lighting_atmosphere.py TestCardCommands): change them
    /// together.
    var invocation: Invocation? {
        switch self {
        case .add:
            return .command("lights add")
        case .remove(let name):
            return Self.isValidName(name) ? .command("lights remove, \(name)") : nil
        case .preset(let name):
            return Self.isValidName(name) ? .command("lights \(name)") : nil
        case .recenter:
            return .command("lights recenter")
        case .setEnabled(let on):
            return .command(on ? "lights on" : "lights off")
        case .restore(let json):
            // base64, so the JSON is never quoted into Python source.
            let encoded = Data(json.utf8).base64EncodedString()
            return .python("from pymol import appkit_lights as _al\n_al.restore('\(encoded)')")
        case .restoreLight(let name, let json):
            // Revert this light (#620): the entry JSON as base64 and a name
            // that passed the core's rule, so neither is ever quoted.
            guard Self.isValidName(name) else { return nil }
            let encoded = Data(json.utf8).base64EncodedString()
            return .python(
                "from pymol import appkit_lights as _al\n_al.restore_light('\(encoded)', '\(name)')")
        case .highlight(let name, let x, let y, let rim, let pin):
            // #622's ⌥-click: #612's click= helper, run once (a click, never
            // a drag tick). pin=1 keeps a pinned light pinned: without it the
            // helper leaves a camera light.
            guard Self.isValidName(name), let xs = Self.clickCoordinate(x),
                  let ys = Self.clickCoordinate(y) else { return nil }
            var command = "lights \(name), click=\(xs)/\(ys)"
            if let rim {
                guard let degrees = Self.rimDegrees(rim) else { return nil }
                command += ", rim=\(degrees)"
            }
            if pin { command += ", pin=1" }
            return .command(command)
        case .aimAtCentre(let name):
            // #699's double-click or double-tap on the aim dot, run once.
            return Self.isValidName(name) ? .command("lights \(name), aim=centre") : nil
        case .rename(let old, let new):
            // #797: the inspector's Rename, checked first with `nameCheck`.
            guard Self.isValidName(old), Self.isValidName(new) else { return nil }
            return .command("lights \(old), name=\(new)")
        case .atmosphereOff:
            return .command("atmosphere off")
        case .setAir(let values):
            // The Atmosphere card's On (#726): known fields, finite values,
            // a whole seed; numbers in Swift's shortest round-trip form.
            guard !values.isEmpty, values.allSatisfy(\.isValid) else { return nil }
            return .command("atmosphere "
                            + values.map { "\($0.field)=\($0.text)" }.joined(separator: ", "))
        }
    }

    /// The console line when `invocation` is nil and nothing was run.
    var rejectionLine: String {
        switch self {
        case .atmosphereOff, .setAir:
            return " atmosphere: not a valid air value; nothing was run"
        default:
            return " lights: not a light or preset name; nothing was run"
        }
    }

    /// A click= coordinate: x or y in scene NDC as "%.4f", -0.0000 written as
    /// 0.0000; nil unless finite and in -1...1 (the helper's range).
    static func clickCoordinate(_ value: Double) -> String? {
        guard value.isFinite, (-1.0...1.0).contains(value) else { return nil }
        let text = String(format: "%.4f", value)
        return text == "-0.0000" ? "0.0000" : text
    }

    /// A rim= angle in whole degrees; nil unless it rounds to 1...179 (the
    /// helper takes 0 to under 180, and 0 would be the mirror rule).
    static func rimDegrees(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        let degrees = value.rounded()
        guard degrees >= 1, degrees <= 179 else { return nil }
        return Int(degrees)
    }

    /// The words a light cannot be named after: the `lights` command's
    /// keywords (lighting_commands.KEYWORDS, which lighting_mode.py checks
    /// this list against); the preset names come from the core's menu.
    static let reservedNames = ["add", "remove", "presets", "recenter", "on", "off", "clear"]

    /// What a typed light name comes to (#797).
    enum NameCheck: Equatable {
        /// A name Rename can send.
        case ok
        /// The light already has exactly this name: nothing to send.
        case unchanged
        /// Refused, with the reason to show beside the field.
        case refused(String)
    }

    /// Check `text` as the new name of the light called `current`, with the
    /// core's rules: letters, digits and `_`, not starting with a digit, at
    /// most 32 characters, not a keyword or a preset, and unique among the
    /// lights ignoring case (the light's own name may change case). `text`
    /// is trimmed first, as the command trims it. Checked in the Swift side
    /// so that a refused name is never sent.
    static func nameCheck(_ text: String, renaming current: String, among names: [String],
                          presets: [String]) -> NameCheck {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .refused("Enter a name") }
        if name.count > 32 { return .refused("At most 32 characters") }
        if !isValidName(name) {
            if let first = name.unicodeScalars.first, first.value >= 48, first.value <= 57 {
                return .refused("A name can't start with a digit")
            }
            return .refused("Use letters, digits and _ only")
        }
        let key = name.lowercased()
        if reservedNames.contains(key) { return .refused("\"\(name)\" is a command word") }
        if presets.contains(where: { $0.lowercased() == key }) {
            return .refused("\"\(name)\" is a preset name")
        }
        let own = current.lowercased()
        if key != own, let clash = names.first(where: { $0.lowercased() == key }) {
            return .refused("A light named \"\(clash)\" already exists")
        }
        return name == current ? .unchanged : .ok
    }

    /// The core's light-name rule (LightNameValid; lighting_commands.NAME_RE):
    /// ^[A-Za-z_][A-Za-z0-9_]{0,31}$, ASCII only.
    static func isValidName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard (1...32).contains(bytes.count) else { return false }
        func isLetter(_ b: UInt8) -> Bool { (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 }
        func isDigit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
        guard isLetter(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { isLetter($0) || isDigit($0) }
    }
}
