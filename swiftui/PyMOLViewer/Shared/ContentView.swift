// ContentView.swift — Main layout: viewport + side panels
// Adapts between macOS (sidebar + inspector) and iPadOS (tab-based panels).

import SwiftUI
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

// App Store build configuration. `iosRestricted` is the iOS App Store fallback:
// when the `RAYMOL_IOS_APPSTORE_RESTRICTED` compile flag is set, the iOS build
// hides the command-line input to satisfy App Review guideline 2.5.2
// (no user-supplied/LLM-generated code execution). Default OFF — both surfaces
// ship. macOS is never restricted (the flag is gated to os(iOS)).
enum RayMolBuild {
    static let iosRestricted: Bool = {
        #if os(iOS) && RAYMOL_IOS_APPSTORE_RESTRICTED
        return true
        #else
        return false
        #endif
    }()

    // macOS MCP server gate. The whole MCP feature (local server, run_python,
    // bridge) is incompatible with the Mac App Store sandbox + guideline 2.5.2,
    // so a MAS archive sets RAYMOL_MAS_RESTRICTED to compile it out. Default ON
    // for the Developer-ID build. Gated to os(macOS).
    static let mcpEnabled: Bool = {
        #if os(macOS) && !RAYMOL_MAS_RESTRICTED
        return true
        #else
        return false
        #endif
    }()
}

// macOS File-menu commands (defined on the App scene) post these; ContentView's
// macOS layout observes them and runs the matching open/save/export action, so
// the native menu items share the toolbar's logic + get standard shortcuts.
extension Notification.Name {
    static let raymolOpenFile     = Notification.Name("raymol.menu.openFile")
    static let raymolFetch        = Notification.Name("raymol.menu.fetch")
    static let raymolClearSession = Notification.Name("raymol.menu.clearSession")
    static let raymolSaveSession  = Notification.Name("raymol.menu.saveSession")
    static let raymolSaveSessionAs = Notification.Name("raymol.menu.saveSessionAs")
    static let raymolExportImage  = Notification.Name("raymol.menu.exportImage")
    static let raymolCopyImage    = Notification.Name("raymol.menu.copyImage")
    static let raymolToggleTimeline = Notification.Name("raymol.menu.toggleTimeline")
    static let mcpOpenConnectSheet = Notification.Name("raymol.mcp.openConnectSheet")
    // Posted by the macOS app-menu item and the iOS Settings row to open the
    // "What's New" splash on demand; observed in ContentView.body.
    static let raymolShowWhatsNew = Notification.Name("raymol.menu.showWhatsNew")
    static let raymolInsertNoteView = Notification.Name("raymol.notes.insertView")
    static let raymolToggleNotePreview = Notification.Name("raymol.notes.togglePreview")
    static let raymolNotesFontIncrease = Notification.Name("raymol.notes.fontIncrease")
    static let raymolNotesFontDecrease = Notification.Name("raymol.notes.fontDecrease")
    static let raymolPerformInsertNoteView = Notification.Name("raymol.notes.performInsertView")
    static let raymolPerformToggleNotePreview = Notification.Name("raymol.notes.performTogglePreview")
    static let raymolPerformFontIncrease = Notification.Name("raymol.notes.performFontIncrease")
    static let raymolPerformFontDecrease = Notification.Name("raymol.notes.performFontDecrease")
    // Posted by the iOS MetalViewport when a viewport touch gesture begins or
    // ends (userInfo["gestureActive"]: Bool); drives the iPhone chrome fade (#391).
    static let raymolViewportActivity = Notification.Name("raymol.viewport.activity")
}

#if os(iOS)
// Reports the key window's safe-area insets via UIKit's safeAreaInsetsDidChange,
// which fires at the correct time on rotation (including a landscapeLeft<->Right
// flip, where the size doesn't change but the Dynamic Island moves sides).
private struct SafeAreaReader: UIViewRepresentable {
    var onChange: (UIEdgeInsets) -> Void
    func makeUIView(context: Context) -> Reader { Reader(onChange) }
    func updateUIView(_ uiView: Reader, context: Context) { uiView.onChange = onChange; uiView.report() }
    final class Reader: UIView {
        var onChange: (UIEdgeInsets) -> Void
        init(_ onChange: @escaping (UIEdgeInsets) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError() }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); report() }
        override func didMoveToWindow() { super.didMoveToWindow(); report() }
        func report() { onChange(window?.safeAreaInsets ?? .zero) }
    }
}
#endif

/// Segments of the adaptive right/bottom inspector switcher:
/// Console = left terminal; Settings = the Display render card).
private enum InspectorTab: String, CaseIterable, Identifiable {
    case objects = "Objects", scenes = "Scenes", movie = "Movie", notes = "Notes", display = "Display"
    var id: String { rawValue }
    /// Matches the iPhone tab-bar symbols (Settings → Display uses the slider icon).
    var systemImage: String {
        switch self {
        case .objects: return "cube"
        case .scenes:  return "rectangle.on.rectangle"
        case .movie:   return "film"
        case .notes:   return "note.text"
        case .display: return "slider.horizontal.3"
        }
    }
    /// One-line description shown under the segmented tab picker.
    var blurb: String {
        switch self {
        case .objects: return "Structures, representations & model playback"
        case .scenes:  return "Store & recall saved views"
        case .movie:   return "Camera keyframes, scenes & model clips"
        case .notes:   return "Session-linked observations & analysis"
        case .display: return "Background, lighting & effects"
        }
    }
}

// MARK: - Per-tab natural-height measurement (portrait "hug content" sizing)
//
// Each portrait pane reports the NATURAL height of its content (measured from
// INSIDE its own scroll/stack, so it's the true content height — not the
// constrained panel frame) keyed by its tab tag. The portrait layout reads the
// active tab's reported height and sizes the bottom panel to hug it (capped).
struct PaneHeightKey: PreferenceKey {
    static let defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { max($0, $1) }
    }
}

extension View {
    /// Report this view's measured height for `tag` up the preference chain
    /// (used by the portrait panel to hug each tab's natural content height).
    func reportPaneHeight(_ tag: Int) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: PaneHeightKey.self, value: [tag: g.size.height])
        })
    }

    /// Applies the iPhone chrome fade (#391) to a floating viewport control.
    func phoneChromeFade(_ appearance: PhoneChromeFade.Appearance) -> some View {
        // Scoped to the opacity alone, so a layout or colour change that lands in
        // the same transaction (the tongue's chevron, the dock opening) is not
        // animated with it (cf. #480).
        animation(.easeInOut(duration: PhoneChromeFade.fadeDuration)) { $0.opacity(appearance.opacity) }
            .allowsHitTesting(appearance.isHitTestable)
    }
}


private extension View {
    /// Tighten inter-section spacing on grouped lists (iOS 17+); no-op elsewhere.
    @ViewBuilder func compactListSections() -> some View {
        #if os(iOS)
        if #available(iOS 17.0, *) { self.listSectionSpacing(.compact) }
        else { self }
        #else
        self
        #endif
    }
}

/// What the macOS mouse-mode legend shows (#677). Lights mode hides it so it
/// can't cover the Lights side column in short windows; the user's persisted
/// collapsed/expanded choice is untouched and applies again once the mode ends.
enum MouseLegendPresentation: Equatable {
    case hidden, collapsed, expanded

    static func resolve(collapsed: Bool, interactionMode: InteractionMode) -> MouseLegendPresentation {
        if interactionMode == .lights { return .hidden }
        return collapsed ? .collapsed : .expanded
    }
}

struct ContentView: View {
    @EnvironmentObject var engine: PyMOLEngine
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var notes: AnalysisNotesStore
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    // "What's New" splash: auto-shows once after a version bump; also opened on
    // demand via the app menu / Settings (see WhatsNewModel / WhatsNewModal).
    @StateObject private var whatsNew = WhatsNewModel()
    // Debug hook only (PYMOL_AUTOLIGHTS_EDIT `expand`): the phone light sheet
    // starts expanded (and the iPad inspector expanded). Always false in
    // normal runs.
    @State private var lightsInspectorExpandOverride = false
    // Debug hook only (PYMOL_AUTOLIGHTS_EDIT `air`, #726): the bar's
    // Atmosphere popover starts open (macOS, iPad, #889), and the phone sheet starts
    // expanded and reveals its Atmosphere section through the Lights bar
    // entry's path: the request is 1 for each mode entry under the token,
    // else 0 (LightsSheet's atmosphereRevealRequest; the Lights bar's
    // Atmosphere entry bumps the same request). Always false in normal runs.
    @State private var lightsAtmosphereExpandOverride = false
    @State private var lightsAtmosphereRevealRequest = 0
    // The phone light tools (#623, #885). In portrait the Lights bar shows the
    // light menu and the bottom sheet stays closed (`lightsEditorOpen`, false
    // until "Edit light…", the Atmosphere entry or a DEBUG `expand`/`air`
    // token opens it). The sheet's height is seeded compact each
    // time Lights mode opens (expanded under the DEBUG `expand` or `air`, or
    // when "Edit light…" opens it), never persisted. `lightsSheetMoving` is
    // true only for the one snap after a release (the drawable is frozen
    // meanwhile and the gizmo fades); `lightsFieldFocused` while an Orbit,
    // Pitch or Atmosphere field of the sheet, the side panel, the iPad float
    // or the bar's Atmosphere popover
    // has the keyboard (the viewport then keeps its size, #623, #725). The
    // pane overrides bring the console or the sequence strip back beside the
    // portrait tools for the rest of the mode (LightsPaneRule). The header,
    // rows, room and side sizes are what the tools measured.
    @State private var lightsSheetDetent: LightsSheetDetent = .compact
    /// The portrait full editor (#885): true while the bottom sheet is open.
    @State private var lightsEditorOpen = false
    /// The portrait sheet's identity: "Edit light…" moves it on, so the
    /// editor opens fresh on the light's rows (LightsPortraitTools.editLight).
    @State private var lightsEditorGeneration = 0
    @State private var lightsSheetMoving = false
    @State private var lightsFieldFocused = false
    @State private var lightsShowsConsole = false
    @State private var lightsShowsSequence = false
    @State private var lightsSheetHeader: CGFloat = LightsSheetMetrics.minimumHeader
    @State private var lightsSheetRows: CGFloat = 0
    @State private var lightsRoom: CGSize = .zero
    @State private var lightsSideSize: CGSize = .zero
    // The placement as last laid out, for code that runs outside body (the
    // PYMOL_AUTOLIGHTS hook's delayed closures): a copy of the view captured
    // there keeps the size classes of the moment it was made, while State
    // reads stay live.
    @State private var lightsPlacementSeen: LightsToolsPlacement = .column
    // The iPad's floating orbit view (#623): its corner is remembered across
    // launches (bottom-leading when absent); the DEBUG `corner:` token
    // overrides it for one run without storing anything. The viewport's
    // bottom chrome reports its heights (the float keeps clear of them), and
    // the float its cards' frames (the DEBUG covered= field).
    @AppStorage(PanelLayout.lightsOrbitCornerKey) private var lightsOrbitCornerStored =
        LightsFloatCorner.default.rawValue
    @State private var lightsOrbitCornerOverride: LightsFloatCorner?
    @State private var viewportChrome = ViewportChromeHeights()
    @State private var lightsFloatFrames: LightsFloatLayout.Frames?
    @State private var showThemeStudio = false   // inline Theme studio (replaces a panel region)

    @AppStorage("mouseLegendCollapsed") private var mouseLegendCollapsed = false
    // Pending auto-minimize of the expanded mouse legend (fires ~1s after the
    // pointer leaves it); cancelled if the pointer returns.
    @State private var mouseLegendCollapseWork: DispatchWorkItem?
    // Pane visibility persists across launches (#332) — a user who closes the
    // console or the inspector gets it back closed, not reset. Keys live in
    // PanelLayout so both platform layouts read the same contract.
    @AppStorage(PanelLayout.objectsVisibleKey) private var showObjectPanel = true
    @AppStorage(PanelLayout.consoleVisibleKey) private var showCommandPanel = true
    // The console height the USER chose, as a fraction of the window height, so
    // restoring into a differently-sized window can't squeeze the viewport away
    // (#332). 0 means "never resized", which selects the absolute per-platform
    // default instead (#331) — read by both the macOS band and the iOS termH path.
    @AppStorage(PanelLayout.consoleFracKey) private var consoleFrac = 0.0
    // The console height the current macOS drag started from, in points. nil when
    // no drag is in flight; the committed size lives in `consoleFrac`.
    @State private var macConsoleDragAnchor: CGFloat? = nil
    // The macOS inspector width the USER chose, as a fraction of the window width
    // (#350: object names were unreadable at the fixed column width). 0 means
    // "never resized", which selects the absolute default instead (PanelLayout).
    @AppStorage(PanelLayout.inspectorFracKey) private var inspectorFrac = 0.0
    // The inspector width the current macOS seam drag started from, in points.
    @State private var macInspectorDragAnchor: CGFloat? = nil

    // ~/.raymolrc first-run migration prompt (RayMol#225): shown once, before
    // raymolrc.load() ever runs, when an existing ~/.pymolrc(.py) could be
    // imported. Declining writes a skip marker so we don't ask again.
    // macOS-only: a startup rc file is a desktop concept, and iOS has no
    // user-visible home directory to put one in (see loadRaymolrcOrOfferMigration).
    #if os(macOS)
    @State private var showRaymolrcMigrationPrompt = false
    #endif

    // Export menu state. exportRayTraced persists across launches; when on, all
    // image exports are ray-traced (AO + shadows) regardless of the live view.
    @AppStorage("exportRayTraced") private var exportRayTraced = true
    // Transparent background for exported images (sets ray_opaque_background=0
    // just before the offscreen render). Persists across launches.
    @AppStorage("exportTransparent") private var exportTransparent = false
    // Save Structure object picker (#220): the open request (drives the sheet) and
    // the choice confirmed in it, held until the sheet has finished dismissing so
    // the save panel / share sheet doesn't present over a sheet that is going away.
    @State private var saveStructureRequest: SaveStructureRequest?
    @State private var saveStructureConfirmed: (ext: String, choice: SaveStructureChoice)?
    @State private var showCustomSizeSheet = false
    @State private var customWidth = "3840"
    @State private var customHeight = "2160"

    #if os(macOS)
    // macOS empty-state "Fetch from PDB…" alert state (the Open File… path uses an
    // NSOpenPanel directly, so it needs no presentation state).
    @State private var showMacFetch = false
    @State private var macFetchID = ""
    // Drag-and-drop: true while a file is hovered over the viewport (draws a border).
    @State private var isViewportDropTargeted = false
    // Local key-down monitor token for the Esc → clear-selection handler
    // (issues #163 + #166). Installed in macOSLayout.onAppear, removed on
    // .onDisappear. NSEvent.addLocalMonitorForEvents (not .onKeyPress, which is
    // macOS 14+) keeps us on the macOS 13 deployment target.
    @State private var escKeyMonitor: Any?
    // Local key-down monitor token for cmd.set_key dispatch (#258). Same
    // rationale as escKeyMonitor above: MetalViewport declines first-responder
    // status (#73), so the viewport never receives keyDown and a monitor is the
    // only way to see keys at all. Installed/removed alongside it.
    @State private var pymolKeyMonitor: Any?
    // Local key-down monitor token for Tab / Shift+Tab → cycle the selection
    // mode (#319). Same rationale and lifecycle as the two monitors above.
    @State private var selectionModeKeyMonitor: Any?
    #endif
    #if os(macOS) && !RAYMOL_MAS_RESTRICTED
    @EnvironmentObject private var mcpManager: MCPServerManager
    @State private var showConnectSheet = false
    #endif

    // Export render-option toggles (shared by the iOS + macOS export menus).
    @ViewBuilder private var renderOptionToggles: some View {
        Toggle(isOn: $exportRayTraced) {
            Label("Ray-traced (AO + shadows)", systemImage: "sparkles")
        }
        // Applies ray_opaque_background to the core on the spot (not only at
        // export time) so a typed `ray`/`png` honors it too. The Canvas Background
        // swatch's opacity writes the same default and does the same (#378); an
        // .onChange on the @AppStorage did not fire for toolbar-menu toggles.
        Toggle(isOn: Binding(
            get: { exportTransparent },
            set: { on in
                exportTransparent = on
                engine.runCommand(BackgroundOpacity.command(transparent: on))
            })) {
            Label("Transparent background", systemImage: "square.dashed")
        }
    }

    var body: some View {
        layout
            // The Lights inspector's Exposure row (#733): the same setting the
            // Effects slider edits.
            .environment(\.lightsExposure,
                         .scene(values: engine.sceneState.values, run: { engine.runCommand($0) }))
            // The first Timeline add over a movie no lane describes (#901). One
            // alert here, not per TimelinePanel: the dock and the inspector can
            // both show one. Dismissal clears the held add a beat later, so a
            // Replace tap runs it first.
            .alert("Replace this session's movie?", isPresented: Binding(
                get: { engine.pendingTimelineAdd != nil },
                set: { if !$0 { DispatchQueue.main.async { engine.pendingTimelineAdd = nil } } })) {
                Button("Cancel", role: .cancel) {}
                Button("Replace", role: .destructive) { engine.confirmMovieReplace() }
            } message: {
                Text("This session has a movie that wasn't made in the Timeline. "
                    + "Adding to the Timeline rebuilds the movie from its clips, "
                    + "which replaces the existing one.")
            }
            // What's New splash (both platforms, single hook): once-per-launch
            // auto-show, the manual-open notification, and the sheet itself.
            .onAppear {
                notes.configureEmbeddedPersistence(
                    stage: { engine.stageAnalysisNotes(documentURL: $0, assetsDirectory: $1) },
                    export: { engine.exportAnalysisNotes(documentURL: $0, assetsDirectory: $1) }
                )
                notes.openSession(at: engine.currentSessionURL)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    whatsNew.presentAutoIfNeeded()
                }
            }
            .onChange(of: engine.currentSessionURL) { url in
                notes.openSession(at: url)
            }
            .onReceive(NotificationCenter.default.publisher(for: .raymolShowWhatsNew)) { _ in
                whatsNew.presentManually()
            }
            .onReceive(NotificationCenter.default.publisher(for: .raymolInsertNoteView)) { _ in
                openNotesAndPost(.raymolPerformInsertNoteView)
            }
            .onReceive(NotificationCenter.default.publisher(for: .raymolToggleNotePreview)) { _ in
                openNotesAndPost(.raymolPerformToggleNotePreview)
            }
            .onReceive(NotificationCenter.default.publisher(for: .raymolNotesFontIncrease)) { _ in
                openNotesAndPost(.raymolPerformFontIncrease)
            }
            .onReceive(NotificationCenter.default.publisher(for: .raymolNotesFontDecrease)) { _ in
                openNotesAndPost(.raymolPerformFontDecrease)
            }
            .sheet(isPresented: $whatsNew.isPresented, onDismiss: { whatsNew.didDismiss() }) {
                WhatsNewModal(pages: whatsNew.pages,
                              versionLabel: whatsNew.currentVersion) {
                    whatsNew.isPresented = false
                }
            }
            .sheet(item: $saveStructureRequest, onDismiss: {
                if let done = saveStructureConfirmed {
                    saveStructureConfirmed = nil
                    performSaveStructure(ext: done.ext, choice: done.choice)
                }
            }) { request in
                SaveStructurePicker(request: request,
                                    onCancel: { saveStructureRequest = nil },
                                    onConfirm: { choice in
                    saveStructureConfirmed = (request.ext, choice)
                    saveStructureRequest = nil
                })
            }
            #if RAYMOL_MPNN
            // Single lifecycle observer for Design mode, shared by macOS and iOS:
            // fires on EVERY designMode transition (rail pill, toolbar button, menu,
            // Move/Measure exclusion) so the scene is always restored on exit
            // regardless of which path caused the change. Hoisted out of the macOS
            // layout in Phase 2d — without it, iOS dims and recolours with no restore.
            .onChange(of: engine.designMode) { on in
                if on {
                    engine.designController.allObjects = engine.objects
                        .filter { !$0.isSelection }.map { $0.name }
                    engine.designController.enter()
                } else {
                    engine.designController.exit()
                }
            }
            #endif
            #if os(iOS)
            // Hold the screen awake while a fold or a weight download is in flight.
            // Attached at the root, and to BOTH feeds, so it does not depend on the
            // Predict panel still being on screen — the tool can be exited (or the mode
            // switched) while the job it started keeps running, and that is exactly when
            // a suspended app is easiest to cause and hardest to explain. See
            // PredictScreenAwake for why this is load-bearing rather than polish.
            .onChange(of: engine.predictionJobs) { _ in applyScreenAwake() }
            .onChange(of: engine.weightsFetch) { _ in applyScreenAwake() }
            .onDisappear {
                // Never leave the idle timer disabled behind us — that would keep the
                // display on for the rest of the app's life.
                PredictScreenAwake.apply(false)
            }
            #endif
    }

    #if os(iOS)
    private func applyScreenAwake() {
        PredictScreenAwake.apply(
            PredictScreenAwake.shouldStayAwake(predictions: engine.predictionJobs,
                                               weightsFetching: engine.weightsFetch != nil))
    }
    #endif

    @ViewBuilder private var layout: some View {
        #if os(macOS)
        macOSLayout
        #else
        iPadOSLayout
        #endif
    }

    // "Calculating…" overlay: shown (after the engine's 2s reveal delay) while a
    // long op runs, so the app reads as busy rather than frozen. Platform-neutral
    // so both the macOS and iOS layouts can attach it.
    @ViewBuilder private var busyOverlay: some View {
        if engine.isBusy {
            CalculatingOverlay(label: engine.busyLabel)
        }
        // #284 + #291. One tray for every non-blocking background job, deliberately
        // NOT gated on isBusy: these run on their own threads, so the app is fully
        // usable while they are on screen. Declared after busyOverlay so the tray
        // stays ABOVE the busy scrim -- `predict` is not in heavyLabel, so a fetch
        // and a `ray` genuinely co-occur and the tray's Cancel must stay hittable.
        ProgressTray(items: ProgressItem.tray(weights: engine.weightsFetch,
                                              predictions: engine.predictionJobs,
                                              designs: engine.designJobs,
                                              morphs: engine.morphJobs)) { item in
            switch item.action {
            case .command(let cmd):   engine.runCommand(cmd)
            case .python(let src):    engine.runPython(src)
            case .cancelWeightsFetch: engine.cancelWeightsDownload()
            case .none:               break
            }
        }
        #if RAYMOL_MPNN
        // Design inference blocks input like a long PyMOL op. Rendered by a dedicated
        // view that OBSERVES the controller — see DesignBusyOverlayView.
        if !engine.isBusy && engine.designMode {
            DesignBusyOverlayView(controller: engine.designController)
        }
        #endif
    }

    // Shared empty-state CTA visuals (atom icon + title + Open/Fetch buttons),
    // used by both the iOS overlay and the macOS overlay so the two platforms
    // read identically. The Open/Fetch actions differ per platform (iOS fileImporter
    // + alert; macOS NSOpenPanel + alert), so they're injected as closures.
    @ViewBuilder
    private func emptyStateContent(title: String,
                                   onOpen: @escaping () -> Void,
                                   onFetch: @escaping () -> Void) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "atom")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title2).fontWeight(.semibold)
            Text("Open a molecular file or fetch one from the PDB.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button(action: onOpen) {
                    Label("Open File…", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                Button(action: onFetch) {
                    Label("Fetch from PDB…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .padding(28)
        .frame(maxWidth: 420)
        .allowsHitTesting(true)
    }

    // Live hover readout chip (issue #359): names whatever the cursor is over, at
    // the current selection level. Shared by the macOS and iOS viewports. Empty
    // space (or the setting off) publishes nil, so the chip disappears rather
    // than going stale. Animated so a sweep across the structure reads as the
    // text updating, not as flicker.
    @ViewBuilder private var hoverReadoutOverlay: some View {
        if let readout = engine.hoverReadout, engine.hoverReadoutEnabled {
            HoverReadoutChip(text: readout)
                .padding(10)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.12), value: readout)
        }
    }

    // MARK: - macOS: viewport column + resizable inspector column

    #if os(macOS)
    // Minimizable mouse-mode legend: full card with a minimize button, or a
    // small mouse button when collapsed (state persists via @AppStorage).
    // Lights mode hides it entirely so it can't cover the Lights side column (#677).
    @ViewBuilder private var mouseLegendCard: some View {
        switch MouseLegendPresentation.resolve(collapsed: mouseLegendCollapsed, interactionMode: engine.interactionMode) {
        case .hidden:
            EmptyView()
        case .collapsed:
            Button { withAnimation(.easeInOut(duration: 0.15)) { mouseLegendCollapsed = false } } label: {
                Image(systemName: "computermouse")
                    .font(.system(size: 15))
                    .padding(8)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help("Show mouse controls")
            .padding(8)
        case .expanded:
            // The minimize button lives in a reserved trailing gutter (top-right),
            // NOT overlaid on the panel: MousePanel's mode Picker uses
            // `maxWidth: .infinity`, so its `.menu` chevron would otherwise run
            // into the corner and blend with / hide the "−" (issue #111). The
            // gutter guarantees the button is a distinct, clearly-separated
            // affordance the picker can't reach.
            ZStack(alignment: .topTrailing) {
                MousePanel()
                    .frame(width: 220)
                    // Reserve space on the right so the picker chevron stops short
                    // of the corner where the minimize button sits.
                    .padding(.trailing, 22)
                    // Fill the gutter with the same theme surface MousePanel
                    // paints, so the strip under the "−" doesn't show as a
                    // lighter material band beside the card (#906). The clip
                    // rounds MousePanel's own square background too.
                    .background(themeManager.active.panelBackground.color)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
                Button { withAnimation(.easeInOut(duration: 0.15)) { mouseLegendCollapsed = true } } label: {
                    // Two-tone: a strong (primary) minus glyph over a subtly tinted
                    // circle. The old single-tone `.secondary` fill was nearly
                    // invisible against the translucent header (issue #111).
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.primary, Color.primary.opacity(0.18))
                        .padding(4)
                }
                .buttonStyle(.plain)
                .help("Minimize")
            }
            .padding(8)
            .onHover { hovering in
                mouseLegendCollapseWork?.cancel()
                // Entering Lights removes the card (#677); a hover-exit caused by
                // that removal must not minimize it, or Lights would change the
                // persisted preference.
                guard !hovering, engine.interactionMode != .lights else { return }
                // Auto-minimize ~1s after the pointer leaves the expanded legend.
                let work = DispatchWorkItem {
                    withAnimation(.easeInOut(duration: 0.15)) { mouseLegendCollapsed = true }
                }
                mouseLegendCollapseWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
            }
        }
    }

    // macOS layout body + notification handlers + sheets. Extracted from
    // macOSLayout so the type-checker can resolve each part in isolation
    // (the full inline modifier chain tripped the "unable to type-check in
    // reasonable time" limit — same pattern as macViewport above).
    // The console at its persisted share of the window, plus the handle that
    // resizes it. Split out of macOSLayoutBase purely so the type-checker can
    // resolve each part in isolation — inlining it tripped "unable to type-check
    // this expression in reasonable time", the same hazard macViewport hit.
    @ViewBuilder
    private func macConsoleBand(windowHeight: CGFloat) -> some View {
        let maxH = PanelLayout.maxConsoleHeight(windowHeight: windowHeight)
        let h = PanelLayout.consoleHeight(frac: CGFloat(consoleFrac),
                                          windowHeight: windowHeight,
                                          defaultHeight: PanelLayout.macDefaultConsoleHeight,
                                          minHeight: PanelLayout.macMinConsoleHeight,
                                          maxHeight: maxH)
        CommandPanel(showInput: !RayMolBuild.iosRestricted).frame(height: h)
        macConsoleDivider(windowHeight: windowHeight)
    }

    // macOS: drag handle under the console that resizes it. The console is not a
    // VSplitView pane (see macOSLayoutBase), so this is what makes it resizable —
    // and, unlike a splitter, it can report the new size, which is how the share
    // gets persisted (#332). Drawn as the same 1pt themed hairline the rest of the
    // desktop chrome uses, with a taller invisible hit area and a resize cursor.
    @ViewBuilder
    private func macConsoleDivider(windowHeight: CGFloat) -> some View {
        let maxH = PanelLayout.maxConsoleHeight(windowHeight: windowHeight)
        Rectangle()
            .fill(hairlineColor)
            .frame(height: 1)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .onHover { inside in
                #if os(macOS)
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                #endif
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { v in
                        let start = macConsoleDragAnchor ?? PanelLayout.consoleHeight(
                            frac: CGFloat(consoleFrac), windowHeight: windowHeight,
                            defaultHeight: PanelLayout.macDefaultConsoleHeight,
                            minHeight: PanelLayout.macMinConsoleHeight, maxHeight: maxH)
                        macConsoleDragAnchor = start
                        let h = min(max(start + v.translation.height,
                                        PanelLayout.macMinConsoleHeight), maxH)
                        if let f = PanelLayout.consoleFrac(height: h, windowHeight: windowHeight) {
                            consoleFrac = Double(f)
                        }
                    }
                    .onEnded { _ in macConsoleDragAnchor = nil }
            )
    }

    // The right (inspector / Theme Studio) column's current width: the share the
    // user dragged the seam to, or the absolute default until they have
    // (#350) — clamped every layout pass so a window shrink can't squeeze the
    // viewport below its minimum width.
    private func macInspectorWidth(windowWidth: CGFloat) -> CGFloat {
        PanelLayout.inspectorWidth(frac: CGFloat(inspectorFrac),
                                   windowWidth: windowWidth,
                                   maxWidth: PanelLayout.maxInspectorWidth(windowWidth: windowWidth))
    }

    // macOS: the seam between the viewport column and the right column, doubling
    // as the drag handle that resizes it (#350 — object names truncate at a fixed
    // width). Same recipe as macConsoleDivider: a 1pt themed hairline with a wider
    // invisible hit strip, a resize cursor, and the committed size persisted as a
    // fraction of the window width. Deliberately NOT an HSplitView divider — its
    // mouse-tracking band swallowed clicks on the inspector tongue that straddles
    // this seam (#325); the tongue's pill draws later than this strip, so it keeps
    // winning hit-testing where the two overlap.
    @ViewBuilder
    private func macInspectorDivider(windowWidth: CGFloat) -> some View {
        let maxW = PanelLayout.maxInspectorWidth(windowWidth: windowWidth)
        Rectangle()
            .fill(hairlineColor)
            .frame(width: 1)
            // A 9pt grab band (about what an AppKit splitter tracks) grown entirely
            // on the VIEWPORT side, so the visible hairline still sits immediately
            // against the panel's leading edge — which is where panelTongue's
            // seam:true offset expects it, and how the seam looked before it became
            // draggable. Padding is layout width in the HStack, not an overlay, so
            // it cannot steal clicks from the panel's own controls; a 1pt-wide
            // target, meanwhile, was measurably hard to hit in VM testing.
            .padding(.leading, 8)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { v in
                        let start = macInspectorDragAnchor ?? macInspectorWidth(windowWidth: windowWidth)
                        macInspectorDragAnchor = start
                        // Freeze the Metal drawable while the seam moves so the
                        // renderer doesn't reallocate its offscreen targets every
                        // frame (same guard as the iOS resizeDivider); the frames
                        // still track the drag, and one reshape snaps the viewport
                        // crisp on release.
                        engine.suppressDrawableResize = true
                        // The column sits on the RIGHT: dragging left grows it.
                        let w = min(max(start - v.translation.width,
                                        PanelLayout.macMinInspectorWidth), maxW)
                        if let f = PanelLayout.inspectorFrac(width: w, windowWidth: windowWidth) {
                            inspectorFrac = Double(f)
                        }
                    }
                    .onEnded { _ in
                        macInspectorDragAnchor = nil
                        engine.suppressDrawableResize = false
                    }
            )
            // A drag that never ends normally — the column is toggled away by the
            // tongue or a menu while the button is still down — would otherwise
            // leave the drawable frozen at its mid-drag size for good (a blurry,
            // wrongly-scaled viewport with no way back but a relaunch). onEnded
            // doesn't fire for a cancelled gesture, so release the freeze here too.
            .onDisappear {
                macInspectorDragAnchor = nil
                engine.suppressDrawableResize = false
            }
    }

    private var macOSLayoutBase: some View {
        // Sequence height cap: 1–5 sequence rows (~26pt each + 8pt padding) so the
        // strip can't grow into the viewport. minHeight is set a few pt below the
        // cap so the VSplitView still hands the user a draggable splitter (a strict
        // min == max would freeze it).
        // Default height fits up to 5 sequence rows; beyond that the panel
        // scrolls (or the user drags the splitter to open it further).
        let seqRows = min(max(engine.sequences.count, 1), 5)
        // Each object block is a ruler(11) + residue(~17) row = ~28pt; +30pt for
        // the always-visible horizontal scrollbar and inter-block/edge padding so
        // the top row isn't clipped when several sequences are shown.
        let seqH = CGFloat(seqRows) * 30 + 30

        // The window's content height, used for the console's 1/5 default and its
        // persisted share (#331/#332). A GeometryReader is the only reliable source
        // here: measuring the column with a preference key reported an inflated
        // 748pt inside a 684pt window, and NSWindow isn't on screen yet at first
        // layout. Its children are explicitly told to fill it, below.
        return GeometryReader { winGeo in
        // #914: the window decides how the inspector can be shown — docked beside
        // the viewport, auto-hidden, or (opened while narrow) over the whole window.
        let narrow = PanelLayout.macInspectorIsNarrow(windowWidth: winGeo.size.width)
        let inspector = PanelLayout.macInspectorPresentation(
            windowWidth: winGeo.size.width, userShown: showObjectPanel,
            narrowOpen: engine.macInspectorNarrowOpen)
        // A full-width right column (below) covers the whole left column.
        let leftCovered = (narrow && showThemeStudio)
            || (!showThemeStudio && inspector == .fullWidth)
        VStack(spacing: 0) {
            // (The MCP "Claude is controlling RayMol" banner is NOT laid out here:
            // as a stack child it pushed the whole window down on every tool call,
            // reshaping the Metal drawable (#908). It floats over the viewport —
            // see macViewportStack.)
            // Left | right as a plain HStack, NOT an HSplitView: that split view's
            // system divider had a mouse-tracking band that SWALLOWED clicks on the
            // inspector tongue sitting on the seam (#325; bisected in the VM: x=679
            // dead, x=690 live). Our own seam (macInspectorDivider) draws the same
            // 1pt hairline, lets the tongue straddle it, and — since #350 — is also
            // the drag handle that resizes the right column, with the share
            // persisted the way the console's is. The VSplitView inside — which IS
            // draggable and carries the console/sequence sizing — stays.
            HStack(spacing: 0) {
            // Left column: the pane rail pinned on TOP, then terminal, sequence and
            // the 3D viewport stacked in a VSplitView so each stays drag-resizable.
            // The desktop keeps its splitters — #325 converged only the SHOW/HIDE
            // affordance onto the iOS rail + tongue, not the layout engine, so the
            // toolbar's three panel toggles are gone.
            VStack(spacing: 0) {
                // Docked band above the split whenever a top pane (or a mode bar) is
                // up; otherwise the rail floats over the viewport — see
                // macViewportStack. tools:false because the Mac keeps its own Tools
                // pill cluster in the toolbar (#323).
                if macAnyTopPane {
                    topPaneRail(floating: false).background(themeChromeBg)
                    Rectangle().fill(hairlineColor).frame(height: 1)
                }
                // The console sits ABOVE the split view with a DEFINITE height and
                // its own drag divider, rather than as a VSplitView pane. It was a
                // pane until #331/#332: inside the split it converged on its own
                // CONTENT height (131pt in a 684pt window) and ignored every
                // idealHeight we gave it — verified in the VM, and re-keying either
                // the pane or the whole split view didn't change it. A definite
                // height is honoured, and the divider below keeps it resizable
                // (still generously — see PanelLayout.maxConsoleHeight, which
                // preserves #317's "drag it open to read a long log").
                if showCommandPanel {
                    macConsoleBand(windowHeight: winGeo.size.height)
                }
            VSplitView {
                if engine.sequenceVisible {
                    SequencePanel()
                        // idealHeight grows with the sequence count (up to 5 rows);
                        // maxHeight stays large so the user can drag the splitter
                        // open further. .id(seqRows) forces the VSplitView to
                        // re-adopt idealHeight when the row count changes (otherwise
                        // a pinned divider keeps the panel at its first-seen height,
                        // hiding sequences loaded later).
                        .frame(minHeight: 24, idealHeight: seqH, maxHeight: 400)
                        .id(seqRows)
                }

                // The viewport takes the remaining (majority of) space, with the
                // Timeline transport docked beneath it whenever there's more than
                // one frame to play (states / trajectory / movie).
                macViewportStack
                // Drag a .pdb/.cif/.pse/etc. onto the viewport to load it (same
                // path as File ▸ Open / Finder "Open With"). Highlight while hovered.
                .onDrop(of: [.fileURL], isTargeted: $isViewportDropTargeted) { providers in
                    handleViewportDrop(providers)
                }
                .overlay {
                    if isViewportDropTargeted {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(themeManager.active.tabTint.color, lineWidth: 3)
                            .padding(2)
                            .allowsHitTesting(false)
                    }
                }
            }
            } // end left-column VStack
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // #914: while a full-width panel covers this column, nothing in it may
            // take keys or VoiceOver focus — Tab must not walk back into the hidden
            // console, nor VoiceOver read the hidden rail. Applied BEFORE the
            // overlays, so the panel on top stays live. The column (and its Metal
            // viewport) stays mounted; see also resignCoveredTextFocus.
            .disabled(leftCovered)
            .accessibilityHidden(leftCovered)
            // Inspector CLOSED → its tongue rides the left column's trailing edge, so
            // there is still something to grab once the toolbar toggle is gone. Open →
            // the tongue moves onto the inspector's own leading edge (below). Hidden
            // while Theme Studio owns the right column: that panel has its own close
            // button. Mirrors the iPad landscape layout.
            .overlay(alignment: .trailing) {
                if !showThemeStudio && inspector == .hidden {
                    panelTongue(shown: objectsBinding, axis: .vertical)
                }
            }
            // #914: a window too narrow to dock the right column shows it OVER the
            // left column instead, at the full window width, rather than squeezing
            // it (its content then overflowed onto the viewport). An overlay, not a
            // replacement, so the Metal viewport keeps its identity underneath.
            // The tongue sits on the panel's leading edge to close it again.
            .overlay {
                if narrow && showThemeStudio {
                    macThemeStudioPanel
                } else if !showThemeStudio && inspector == .fullWidth {
                    inspectorSwitcher()
                        .overlay(alignment: .leading) {
                            panelTongue(shown: objectsBinding, axis: .vertical)
                        }
                }
            }

            // Right column: objects + (chat). Only exists (and only occupies its
            // width) when at least one of its panels is shown — when both are off
            // the layout collapses to just the left column. Width is the default until
            // the user drags the seam (#350); Theme Studio shares the SAME width so
            // toggling between the two never makes the right edge jump. The mouse
            // legend moved to the floating viewport overlay (above) so it stays
            // reachable regardless.
            if showThemeStudio && !narrow {
                // Theme studio takes over the right column; viewport stays live.
                macInspectorDivider(windowWidth: winGeo.size.width)
                macThemeStudioPanel
                    .frame(width: macInspectorWidth(windowWidth: winGeo.size.width))
            } else if !showThemeStudio && inspector == .docked {
                // The seam the tongue centres on, and (#350) the drag handle that
                // resizes the column. The Movie-tab transport is shrunk (TransportBar
                // kT* consts) to fit the default width rather than requiring more.
                macInspectorDivider(windowWidth: winGeo.size.width)
                inspectorSwitcher()
                    .frame(width: macInspectorWidth(windowWidth: winGeo.size.width))
                    .overlay(alignment: .leading) {
                        // seam:true shifts the pill left by half its width so it is
                        // centred ON the hairline rather than sitting beside it.
                        panelTongue(shown: objectsBinding, axis: .vertical, seam: true)
                    }
            }
        }
        } // end VStack
        // #914: every crossing of the dock width resets "opened while narrow", so
        // shrinking a window auto-hides a docked panel (without touching the
        // user's persisted side-panel flag) and widening it re-docks whatever
        // that flag says. Shrinking further while full-width crosses nothing, so
        // a panel the user opened stays open.
        .onChange(of: narrow, initial: true) { _, isNarrow in
            engine.macInspectorNarrow = isNarrow
            engine.macInspectorNarrowOpen = false
        }
        .onChange(of: leftCovered) { _, covered in
            if covered { resignCoveredTextFocus() }
        }
        .overlay { busyOverlay }
        .alert("Fetch from PDB", isPresented: $showMacFetch) {
            TextField("PDB ID (e.g. 1ubq)", text: $macFetchID)
            Button("Fetch") { macFetch() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Download a structure from the RCSB PDB.")
        }
        .alert("Import your PyMOL startup script?", isPresented: $showRaymolrcMigrationPrompt) {
            Button("Import") { confirmRaymolrcMigration() }
            Button("Not Now", role: .cancel) { declineRaymolrcMigration() }
        } message: {
            raymolrcMigrationAlertText
        }
        .toolbar {
            // Leading — Open only.
            macOpenToolbar
            // Trailing — actions and status only. Everything that toggles a pane or
            // a mode now lives on the pane rail (#325): Console · Seq · Tools is one
            // pill cluster there, and the Inspector is an edge tongue, exactly as on
            // iPhone/iPad. (The Timeline/movie toggle was removed earlier — it lives
            // on the Movie menu / ⌥⌘M. Theme is in the Display segment, mirroring
            // iOS Settings → Themes.)
            exportMenu
            #if !RAYMOL_MAS_RESTRICTED
            ToolbarItem(placement: .primaryAction) {
                MCPStatusView()
            }
            #endif
        }
        // Native File-menu commands → reuse the same actions as the toolbar.
        .onReceive(NotificationCenter.default.publisher(for: .raymolOpenFile)) { _ in macOpenFile() }
        .onReceive(NotificationCenter.default.publisher(for: .raymolFetch)) { _ in macFetchID = ""; showMacFetch = true }
        .onReceive(NotificationCenter.default.publisher(for: .raymolClearSession)) { _ in engine.clearSession() }
        .onReceive(NotificationCenter.default.publisher(for: .raymolSaveSession)) { _ in saveSession() }
        .onReceive(NotificationCenter.default.publisher(for: .raymolSaveSessionAs)) { _ in saveSessionAs() }
        .onReceive(NotificationCenter.default.publisher(for: .raymolExportImage)) { _ in saveImage(size: exportSize(scale: 2)) }
        .onReceive(NotificationCenter.default.publisher(for: .raymolCopyImage)) { _ in copyImageToClipboard() }
        .onReceive(NotificationCenter.default.publisher(for: .raymolToggleTimeline)) { _ in
            withAnimation(.easeInOut(duration: 0.2)) { engine.timelineMode.toggle() }
        }
        #if !RAYMOL_MAS_RESTRICTED
        .onReceive(NotificationCenter.default.publisher(for: .mcpOpenConnectSheet)) { _ in
            showConnectSheet = true
        }
        #endif
        .sheet(isPresented: $showCustomSizeSheet) {
            customSizeSheet
        }

        #if !RAYMOL_MAS_RESTRICTED
        .sheet(isPresented: $showConnectSheet) {
            MCPConnectSheet().environmentObject(mcpManager)
        }
        .alert("Allow Claude to control RayMol?", isPresented: Binding(
            get: { mcpManager.pendingApproval },
            set: { if !$0 { mcpManager.pendingApproval = false } })) {
            Button("Stop server", role: .destructive) { mcpManager.denyAndStop() }
            Button("Allow") { mcpManager.approveSession() }
        } message: {
            Text("A local app connected to RayMol and can now run commands, "
                + "run Python, and load structures until you stop it.")
        }
        #endif
        } // end GeometryReader (window height for the console share)
        // #914: OUTSIDE the GeometryReader (which reports no minimum of its own),
        // so this is what the window enforces — see .windowResizability in PyMOLApp.
        .frame(minWidth: PanelLayout.macMinWindowWidth,
               maxWidth: .infinity, maxHeight: .infinity)
    }

    // #914: a full-width panel just covered the left column. `.disabled` stops
    // new focus going there but doesn't end an edit already in progress, so a
    // focused console field would keep taking keystrokes — and Return would run
    // them — invisibly under the panel. Any field focused at this point is in the
    // covered column or in a panel view that was just replaced (docked Theme
    // Studio → full-width), so drop the field editor either way.
    private func resignCoveredTextFocus() {
        guard let window = NSApp.keyWindow, window.firstResponder is NSText else { return }
        window.makeFirstResponder(nil)
    }

    // Theme Studio in the right column — docked, or full-width in a narrow
    // window (#914).
    private var macThemeStudioPanel: some View {
        ThemeStudioPanel(onClose: { withAnimation(.easeInOut(duration: 0.2)) { showThemeStudio = false } })
            .environmentObject(engine)
            .environmentObject(themeManager)
    }

    private var macOSLayout: some View {
        macOSLayoutBase
            .preferredColorScheme(themeManager.active.resolvedColorScheme)
            .tint(themeManager.active.tabTint.color)
            .onChange(of: engine.isReady) { ready in if ready { applyPersistedTheme() } }
            .onChange(of: showThemeStudio) { open in
                if open { engine.beginThemePreview() } else { engine.endThemePreview() }
            }
            .onAppear {
                initializeEngine()
                maybePresentFirstBootTheme()
                autoSelectThemeFromEnv()
                if ProcessInfo.processInfo.environment["PYMOL_AUTOSHEET"] == "theme" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { showThemeStudio = true }
                }
                #if DEBUG && os(macOS)
                // Test affordance: render the Export Movie controls to PNGs
                // (MovieExportSnapshot). PYMOL_SNAPSHOT_MOVIEEXPORT=<dir>.
                if let dir = ProcessInfo.processInfo.environment["PYMOL_SNAPSHOT_MOVIEEXPORT"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                        MovieExportSnapshot.write(engine: engine, to: dir)
                    }
                }
                #endif
                // Test affordance: show the in-viewport scene buttons at launch so the
                // overlay can be screenshotted. PYMOL_AUTOSCENEBUTTONS=1.
                if ProcessInfo.processInfo.environment["PYMOL_AUTOSCENEBUTTONS"] != nil {
                    showSceneButtons = true
                }
                // Test affordance: enter Move mode and make PYMOL_AUTOMOVE=<object>
                // the active object so the gizmo can be screenshotted without a tap.
                if let mv = ProcessInfo.processInfo.environment["PYMOL_AUTOMOVE"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) {
                        engine.setInteractionMode(.move)
                        if !mv.isEmpty { engine.setActiveMoveObject(mv) }
                    }
                }
                autoEnterLightsModeFromEnv()
                installEscKeyMonitor()
                installPyMOLKeyMonitor()
                installSelectionModeKeyMonitor()
            }
            .onDisappear {
                if let token = escKeyMonitor {
                    NSEvent.removeMonitor(token)
                    escKeyMonitor = nil
                }
                if let token = pymolKeyMonitor {
                    NSEvent.removeMonitor(token)
                    pymolKeyMonitor = nil
                }
                if let token = selectionModeKeyMonitor {
                    NSEvent.removeMonitor(token)
                    selectionModeKeyMonitor = nil
                }
            }
    }

    // PredictBar docked in the macOS viewport column. Declared here (inside the
    // first #if os(macOS) block) so macViewportStack can reference it without a
    // second #if guard — same scoping pattern as mouseLegendCard / macViewport.
    @ViewBuilder private var predictBar: some View {
        PredictBar(controller: engine.predictController, engine: engine, theme: themeManager)
    }

    // Binder Design bar (#342), docked in the same strip and declared here for the same
    // scoping reason as predictBar.
    @ViewBuilder private var binderDesignBar: some View {
        BinderDesignBar(controller: engine.binderDesignController,
                          engine: engine, theme: themeManager)
    }

    // Is anything docked at the top of the left column? Mirrors the iOS layouts'
    // `anyTop`: the rail sits on a chrome band above the panes when one is open and
    // floats over the viewport otherwise. Move / Measure / Design / Lights are
    // included even though their macOS bars float over the viewport rather than
    // docking — with the rail floating too they would land on the same spot.
    // Predict is NOT: PredictBar docks inside macViewportStack, ABOVE the rail's
    // overlay.
    private var macAnyTopPane: Bool {
        showCommandPanel || engine.sequenceVisible
            || engine.interactionMode == .move || engine.measureMode != nil
            || engine.designMode || engine.binderDesignMode
            || engine.interactionMode == .lights
    }

    // Top inset for the floating MCP banner (#908): clear the floating rail
    // capsule (8pt pad + ~24pt pills) or a full-width mode bar (move / measure /
    // lights / design, ~40pt) that sits on the viewport's top edge. With only the
    // console/sequence docked above, the viewport's top edge is free.
    private var mcpBannerTopInset: CGFloat {
        let modeBar = engine.interactionMode == .move || engine.measureMode != nil
            || engine.designMode || engine.interactionMode == .lights
        if modeBar { return 50 }
        return macAnyTopPane ? 8 : 40
    }

    // The viewport column in the macOS HSplitView: PredictBar (when active) + the
    // 3D Metal view + the Timeline dock. Extracted so macOSLayoutBase's body stays
    // within the type-checker's size limit — same pattern as macViewport itself.
    @ViewBuilder private var macViewportStack: some View {
        VStack(spacing: 0) {
            if engine.predictMode {
                predictBar
                Divider()
            }
            if engine.binderDesignMode {
                binderDesignBar
                Divider()
            }
            macViewport
                // Nothing docked → the rail floats on its frosted capsule over the
                // viewport, exactly as on iPad. Attached HERE rather than inside
                // macViewport so it lands below PredictBar, and so macViewport's
                // already-long modifier chain stays inside the type-checker's limit.
                .overlay(alignment: .top) {
                    if !macAnyTopPane {
                        topPaneRail(floating: true).padding(.top, 8)
                    }
                }
                #if !RAYMOL_MAS_RESTRICTED
                // Floating, so it takes no layout space (#908). Inset below
                // whatever already owns the viewport's top edge so it never
                // covers the rail's pills or a mode bar's controls.
                .overlay(alignment: .top) {
                    MCPDrivingBanner().padding(.top, mcpBannerTopInset)
                }
                #endif
            // The docked bottom transport was removed: movie playback lives
            // in the Movie tab, model stepping in the Object panel. Only the
            // full timeline editor still docks here (when expanded).
            if engine.timelineMode {
                Divider()
                TimelinePanel()
            }
        }
    }

    // Shared by all three local key-down monitors below: a modal, sheet,
    // popover or NSPanel owns the keyboard while it is up, so keys belong to it
    // (pgup/pgdn must not change scenes behind an open Fetch-from-PDB sheet,
    // Esc must dismiss the sheet rather than clear the selection, …).
    //
    // Detect secondary windows STRUCTURALLY: SwiftUI's NSApp.mainWindow is
    // unreliable (often nil in Window-scene apps), so a `keyWindow != mainWindow`
    // test wrongly swallows keys on the main window.
    private func secondaryWindowOwnsKeys() -> Bool {
        if NSApp.modalWindow != nil { return true }
        if let keyWindow = NSApp.keyWindow {
            // Sheets set isSheet; popovers/NSMenu helpers are NSPanels.
            return keyWindow.isSheet || keyWindow is NSPanel
        }
        return false
    }

    // The two keyboard-focus facts the dispatching monitors need:
    //   focused — an editable field is first responder (drives KeyRouting's
    //     Tier A non-US-keyboard yield for ALT/CTSH combos).
    //   editing — focused AND non-empty (drives Tier B, the arrows/home/end/
    //     ctrl-letter yield while the user is composing).
    // We require the text view to be editable or a field editor: the feedback
    // log is a selectable-but-not-editable NSTextView (ConsoleTextView, #406),
    // and it DOES take first responder when clicked — its `string` is the entire
    // log, so counting it as a focused field would silently disable arrows/
    // home/end for as long as the console held focus.
    private func textFocusFlags() -> (focused: Bool, editing: Bool) {
        let responder = NSApp.keyWindow?.firstResponder
        if let tv = responder as? NSTextView, tv.isEditable || tv.isFieldEditor {
            return (true, !tv.string.isEmpty)
        }
        if let tf = responder as? NSTextField, tf.isEditable {
            return (true, !tf.stringValue.isEmpty)
        }
        return (false, false)
    }

    // Esc → back out one level. A local key-down monitor rather than .onKeyPress
    // because the whole main window must catch Esc even when the viewport isn't
    // the SwiftUI focus — MetalViewport deliberately declines first-responder
    // status (issue #73) so the command line stays hot for typing.
    //
    // The ladder, in order (issues #163 + #166, then #235):
    //   (a) a sheet / panel / popover is up (their window is key, not the main
    //       RayMol window) — Esc belongs to it, pass through so it dismisses;
    //   (b) an exclusive interaction mode (Move / Design / Measure) is active —
    //       leave it, then consume;
    //   (c) otherwise — two-stage clear selection, then consume.
    // Non-Esc keys always pass through untouched.
    // NOTE: iOS external-keyboard Esc is a deliberate follow-up (not wired here);
    // the routing itself lives on PyMOLEngine and is platform-neutral, so wiring
    // iOS later is just a key source, not a second policy.
    private func installEscKeyMonitor() {
        guard escKeyMonitor == nil else { return }
        escKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }  // 53 = Esc
            // (a) A modal/sheet/panel/popover owns the interaction → let it handle
            // Esc (dismiss). See secondaryWindowOwnsKeys above.
            if secondaryWindowOwnsKeys() { return event }
            // NOTE: intentionally does NOT defer to a focused text field — Esc
            // acts regardless of keyboard focus (incl. while the command-line box
            // is focused), per product decision. Only true modal/sheet/panel
            // windows above still get Esc for dismissal.
            //
            // (b) Leaving an interaction mode outranks clearing the selection —
            // #166 anticipated exactly this ("exiting a mode should take priority
            // before the selection stages kick in"). Routed through the engine so
            // Esc reuses each mode's own exit path rather than duplicating it.
            if engine.exitActiveInteractionMode() { return nil }
            // (c) No mode was active → the selection stages.
            engine.escapeClearSelection()
            return nil  // consume — don't beep or propagate
        }
    }

    // cmd.set_key dispatch (#258). A local key-down monitor for the same reason
    // the Esc handler is one: MetalViewport deliberately declines
    // first-responder status (#73), so keyDown never reaches the viewport and
    // the app would otherwise never see a key at all.
    //
    // The consume rule is the whole conflict policy: KeyRouting decides whether
    // an event is even a candidate, then we consume it ONLY if a binding
    // actually fired. So an unbound ⌃D falls through to the Design menu item
    // naturally, while a user-bound ⌃D shadows it — no reserved-key table
    // needed. Esc (keyCode 53) never yields a token, so this monitor and the Esc
    // one never contend.
    private func installPyMOLKeyMonitor() {
        guard pymolKeyMonitor == nil else { return }
        pymolKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Shared modal/sheet/panel guard (secondaryWindowOwnsKeys above):
            // if a sheet, alert, or popover is the key window, keys belong to
            // it — pgup/pgdn must not change scenes behind an open
            // Fetch-from-PDB sheet, for example.
            if secondaryWindowOwnsKeys() { return event }

            let focus = textFocusFlags()
            if let nudge = KeyRouting.lightNudge(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags,
                    lightsMode: engine.interactionMode == .lights,
                    lightSelected: engine.lightsController.selectedIndex != nil,
                    textFieldFocused: focus.focused) {
                engine.lightsController.nudge(nudge)
                return nil  // consume: in Lights mode the arrows move the light, not the frame
            }
            // "Send Key Bindings to Viewport While Typing" (#261): read live from
            // UserDefaults (the menu Toggle writes it), default off. With it on,
            // KeyRouting asks the engine whether the user defined an ALT-/CTSH-
            // token before taking it from the focused field.
            let viewportKeys = UserDefaults.standard.bool(
                forKey: KeyRouting.viewportKeysWhileTypingKey)
            guard let token = KeyRouting.token(
                    keyCode: event.keyCode,
                    charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                    modifiers: event.modifierFlags,
                    textFieldFocused: focus.focused,
                    textEditingActive: focus.editing,
                    viewportKeysWhileTyping: viewportKeys,
                    isUserBound: { engine.isUserBoundKey($0) }) else { return event }
            return engine.invokeKeyBinding(token) ? nil : event
        }
    }

    // Tab / Shift+Tab → cycle the selection mode (#319), i.e. the same
    // atoms/residues/chains/… list SelectionModeMenu shows. A third local
    // monitor for the same reason as the two above (#73), and it cannot contend
    // with them: Esc only looks at keyCode 53, and Tab carries neither CTRL nor
    // ALT so KeyRouting.token always returns nil for it.
    //
    // Which Tab presses are ours lives in KeyRouting.selectionModeStep (pure,
    // unit-tested) — bare Tab and Shift+Tab only, and never while a field is
    // mid-edit, so the command line's Tab completion is untouched. The
    // modal/sheet/panel guard stays here alongside the other monitors', and as
    // with the Esc monitor the event is consumed only when the shortcut
    // actually fires; otherwise it falls through to normal focus navigation.
    private func installSelectionModeKeyMonitor() {
        guard selectionModeKeyMonitor == nil else { return }
        selectionModeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let step = KeyRouting.selectionModeStep(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags,
                    textEditingActive: textFocusFlags().editing) else { return event }
            if secondaryWindowOwnsKeys() { return event }
            SelectionModeMenu.cycle(engine, forward: step > 0)
            return nil  // consume — don't move keyboard focus as well
        }
    }

    // Lights mode on macOS (#619, #620): the bar across the top of the viewport
    // and, under it at the trailing edge, the Lights side column (the selected
    // light's inspector; #621's orbit view joins it there). The bar is
    // full-width, so the column needs no height measurement; the stack's
    // transparent space passes clicks through to the viewport, and nothing
    // reshapes the drawable on entering the mode.
    private var macLightsOverlay: some View {
        VStack(alignment: .trailing, spacing: 8) {
            lightsBar.lightGizmoTopChrome(engine.lightGizmoUI)
            lightsSideColumn.padding(.trailing, 10).padding(.bottom, 10)
        }
    }

    // The macOS viewport: the Metal view plus its floating overlays and the
    // right-click context menu. Extracted from macOSLayout's body so the
    // type-checker can resolve each in isolation (the inline chain tripped the
    // "unable to type-check in reasonable time" limit).
    @ViewBuilder
    private var macViewport: some View {
        MetalViewport()
            .frame(minWidth: PanelLayout.macViewportMinWidth, minHeight: 360)
            .layoutPriority(1)
            // The light gizmo (#622): first, so the bar and the side column
            // in the next overlay draw above it.
            .overlay { if engine.interactionMode == .lights { lightGizmoOverlay } }
            .overlay(alignment: .top) {
                if engine.measureMode != nil { measureOverlay }
                else if engine.interactionMode == .move { moveOverlay }
                else if engine.interactionMode == .lights { macLightsOverlay }
            }
            #if RAYMOL_MPNN
            // Design mode overlay: a separate overlay so the #if guard does not
            // break the if-else chain above. Mutually exclusive with move/measure,
            // so only one overlay is ever shown at a time.
            // DesignOverlayView holds @ObservedObject controller: DesignController so
            // colorMeaning / isScoring / focusObject / legendDomain changes re-render
            // the toggle highlight immediately (ContentView doesn't observe the nested OO).
            .overlay(alignment: .top) {
                if engine.designMode {
                    DesignOverlayView(
                        controller: engine.designController,
                        engine: engine,
                        theme: themeManager
                    )
                }
            }
            #endif
            // Box Select rubber band (#358). Unlike the Move gizmo (a 3D CGO in
            // the Metal scene) the box is pure 2D screen furniture, so SwiftUI
            // draws it; MetalViewport hit-tests the same rectangle in NDC.
            .overlay {
                if engine.interactionMode == .boxSelect {
                    BoxSelectRectOverlay(rect: engine.boxRect,
                                         accent: themeManager.active.accent.color,
                                         onClose: { engine.endBoxSelection() })
                }
            }
            // (The Move-mode gizmo is a 3D CGO object rendered in the Metal
            // scene by metal_move.py; no SwiftUI overlay is needed. Input is
            // hit-tested against the projected geometry in MetalViewport.)
            // Pick-debug crosshair: marks exactly where the last click landed,
            // so a screenshot shows click-vs-selection offset.
            .overlay { debugClickMarker }
            // Debug bullseye (PYMOL_BULLSEYE=1): draws the gizmo hit-test targets +
            // a cursor bullseye so gizmo hover/click↔handle mismatches are visible.
            .overlay {
                if PyMOLEngine.bullseyeEnabled && engine.interactionMode == .move {
                    GizmoBullseyeOverlay(gizmo: engine.gizmo,
                                         cursorNDC: engine.bullseyeCursorNDC,
                                         hovered: engine.hoveredHandle)
                }
            }
            // Live hover readout (issue #359), top-trailing. Only ever populated
            // in viewing mode — the hover pick bails out under move/measure and
            // Lights (#619), and Design mode runs its own hover path — so it can
            // never collide with the mode bars that occupy the top edge above
            // (the Lights bar's Done sits right there).
            .overlay(alignment: .topTrailing) { hoverReadoutOverlay }
            // Mouse-mode legend as a compact floating card at the bottom-trailing
            // corner, so it's reachable even when the right column is collapsed
            // (where MousePanel used to live). Minimizable to free up the view.
            .overlay(alignment: .bottomTrailing) { mouseLegendCard }
            // Opt-in glanceable scene buttons (Scenes inspector → "Show scene
            // buttons in viewport"). The iOS path wires this in viewportView;
            // macOS needs it here too. Flat 12pt bottom padding: the TransportBar
            // docks BELOW the viewport frame (sibling in the VStack), so no
            // transport clearance is needed as on iOS.
            .overlay(alignment: .bottomLeading) {
                bottomLeadingViewportChrome
                    .padding(.leading, 12)
                    .padding(.bottom, 12)
            }
            .overlay(alignment: .bottom) {
                if showCameraPanel && !engine.objects.isEmpty {
                    CameraDock(engine: engine, onClose: { withAnimation(.easeOut(duration: 0.22)) { showCameraPanel = false } })
                        .padding(.horizontal, 10)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .gesture(DragGesture().onEnded { v in
                            if v.translation.height > 40 {
                                withAnimation(.easeOut(duration: 0.22)) { showCameraPanel = false }
                            }
                        })
                }
            }
            // Empty-state CTA centered in the VIEWPORT (not over the docked
            // timeline below it).
            .overlay { if engine.objects.isEmpty && !showThemeStudio { macEmptyState } }
            // Right-click context menu: a right-click in the viewport picks the
            // atom/residue under the cursor (or empty space) and sets
            // engine.longPressHit; present the same native menu the iOS
            // long-press uses. PyMOL's own pop-up menu is never drawn under this
            // Metal backend (internal_gui=0). In Design mode, clicks route to
            // focus instead (see the #if RAYMOL_MPNN onChange below).
            .confirmationDialog(
                engine.longPressHit?.title ?? "",
                isPresented: Binding(
                    get: { engine.longPressHit != nil && !engine.designMode },
                    set: { if !$0 { engine.longPressHit = nil } }),
                titleVisibility: .visible,
                presenting: engine.longPressHit
            ) { hit in
                longPressActions(hit)
            }
            #if RAYMOL_MPNN
            // Design mode click routing: a click (left or right) sets longPressHit.
            // Routes through handleViewportHit (four-way rule: empty space clears,
            // same-object residue tap toggles region membership via tapResidue, same-
            // object non-residue tap is a no-op, different object refocuses) so iOS and
            // macOS behave identically.
            // Clears longPressHit so the context-menu dialog never fires in design mode.
            .onChange(of: engine.longPressHit) { hit in
                guard engine.designMode, let hit = hit else { return }
                engine.designController.handleViewportHit(
                    object: hit.obj,
                    chain: hit.chain,
                    resi: hit.resi,
                    hasResidue: !hit.isEmpty)
                engine.longPressHit = nil
            }
            #endif
            .confirmationDialog("Color residue", isPresented: $showLongPressColor,
                                titleVisibility: .visible) {
                longPressColorActions()
            }
    }

    // macOS empty-state CTA, mirroring the iOS overlay visuals. "Open File…" uses
    // an NSOpenPanel; "Fetch from PDB…" presents the macFetch alert.
    private var macEmptyState: some View {
        emptyStateContent(
            title: "No structure loaded",
            onOpen: { macOpenFile() },
            onFetch: { macFetchID = ""; showMacFetch = true }
        )
    }

    // Allowed import types — same molecular/map/session extension set the iOS
    // empty-state file picker uses (iosImportTypes), so the two platforms accept
    // identical files.
    private var macImportTypes: [UTType] {
        let exts = ["pdb", "ent", "cif", "mmcif", "mcif", "sdf", "mol", "mol2",
                    "xyz", "pdbqt", "pqr", "mae", "pse", "ccp4", "mrc", "map",
                    "dx", "mtz", "fasta", "pir"]
        return exts.compactMap { UTType(filenameExtension: $0) } + [.data]
    }

    // Drag-and-drop: load each dropped file URL through the same path as the Open
    // menu / Finder "Open With" — loadOpenedFile handles security scope, temp copy,
    // name sanitizing, and engine-not-ready retry. A dropped .pse restores a session.
    private func handleViewportDrop(_ providers: [NSItemProvider]) -> Bool {
        let engine = self.engine
        var accepted = false
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            accepted = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.isFileURL else { return }
                Task { @MainActor in loadOpenedFile(url, into: engine) }
            }
        }
        return accepted
    }

    // Open a molecule/session via NSOpenPanel and load it. PyMOL infers the format
    // from the extension; the object name is the filename stem (sanitized).
    private func macOpenFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = macImportTypes
        panel.title = "Open Structure"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // A chosen .pse replaces the whole session (no multi-window yet, #29) —
        // same warn/save/cancel stopgap as the Finder open path (issue #349).
        guard confirmReplaceSessionIfNeeded(opening: url, engine: engine) else { return }
        let raw = url.deletingPathExtension().lastPathComponent
        var name = String(raw.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        if name.isEmpty { name = "mol" }
        engine.loadStructure(path: url.path, name: name)
        // Track an opened .pse as the current document so ⌘S overwrites it; a
        // non-.pse structure clears the tracked document.
        engine.currentSessionURL = (url.pathExtension.lowercased() == "pse") ? url : nil
    }

    private func macFetch() {
        let id = macFetchID.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "'", with: "")
        guard !id.isEmpty else { return }
        engine.fetchStructure(id: id)
    }
    #endif

    // MARK: - iPadOS: TabView with panels

    // iPad/macOS right-inspector active segment (Objects/Scenes/Movie/Display).
    // Declared outside #if os(iOS) so macOSLayout can also reference inspectorSwitcher.
    @State private var inspectorTab: InspectorTab = .objects
    // Scenes tab: opt-in glanceable scene buttons overlaid on the viewport.
    // Also outside #if os(iOS) since inspectorSwitcher (shared) binds to it.
    @State private var showSceneButtons = false
    // Scene-chip long-press "Rename…" flow (nil = alert hidden).
    @State private var sceneRenameTarget: String? = nil
    @State private var sceneRenameText: String = ""
    @State private var showCameraPanel = false   // viewport Camera overlay (shared macOS/iOS)
    // iPhone chrome fade (#391): the last viewport/chrome interaction, whether a
    // viewport gesture is in progress, and the clock the fade is evaluated at
    // (bumped by the idle task in viewportView so the dim happens on time).
    // Seconds on the monotonic clock (ProcessInfo.systemUptime), see PhoneChromeFade.
    @State private var chromeLastInteraction = ProcessInfo.processInfo.systemUptime
    @State private var chromeGestureActive = false
    @State private var chromeFadeNow = ProcessInfo.processInfo.systemUptime

    private func openNotesAndPost(_ name: Notification.Name) {
        inspectorTab = .notes
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            NotificationCenter.default.post(name: name, object: nil)
        }
    }

    // Floating scene chips over the viewport (teal/global), shown only when the
    // Scenes tab's "Show scene buttons in viewport" toggle is on. Tap = recall.
    // Declared outside #if os(iOS) so BOTH the iOS viewportView overlay and the
    // macOS macOSLayout viewport overlay can consume it (single source of truth).
    private var sceneButtonsOverlay: some View {
        // Hug the chips: use the plain row when it fits (background wraps it
        // tightly); fall back to a scrolling row capped at 230 when there are
        // too many scenes. (The old fixed maxWidth:230 left dead space.)
        ViewThatFits(in: .horizontal) {
            // Preferred: the plain row, which the background then hugs tightly (no
            // dead space). Falls back to a 230-wide scroller only when the chips
            // genuinely don't fit. (The old outer maxWidth:230 padded the narrow
            // row out to 230 → the dead space.)
            sceneOverlayRow
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) { sceneOverlayRow }
                    .frame(width: 230)
                    // Fade both edges so a half-chip dissolves under the pill's
                    // rim — the resting cue that this row scrolls, since the
                    // native scrollbar only shows mid-scroll (issue #131). A
                    // symmetric mask reads correctly over the translucent
                    // material regardless of the backing color.
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.06),
                                .init(color: .black, location: 0.94),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading, endPoint: .trailing)
                    )
                    .onAppear { proxy.scrollTo(engine.currentScene, anchor: .center) }
                    .onChange(of: engine.currentScene) { s in
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(s, anchor: .center) }
                    }
            }
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11))
        .alert("Rename scene", isPresented: Binding(
            get: { sceneRenameTarget != nil },
            set: { if !$0 { sceneRenameTarget = nil } })) {
            TextField("Scene name", text: $sceneRenameText)
            Button("Rename") {
                if let t = sceneRenameTarget { engine.renameScene(t, to: sceneRenameText) }
                sceneRenameTarget = nil
            }
            Button("Cancel", role: .cancel) { sceneRenameTarget = nil }
        }
    }

    private var sceneOverlayRow: some View {
        HStack(spacing: 6) {
            ForEach(engine.sceneNames, id: \.self) { name in
                let sel = name == engine.currentScene
                Button {
                    engine.runCommand("scene \(name), recall, animate=1")
                } label: {
                    Text(shortSceneName(name))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .padding(.horizontal, 9).frame(height: 28)
                        .background(sel ? TimelineTheme.accent : Color.white.opacity(0.92))
                        .foregroundColor(sel ? .white : TimelineTheme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .id(name)
                .contextMenu { sceneChipMenu(name) }
            }
        }
        .padding(6)
    }

    // Shared long-press menu for a scene chip: reset (update to the current
    // view) / rename / delete. (Tapping the chip already recalls, so no Recall.)
    @ViewBuilder
    private func sceneChipMenu(_ name: String) -> some View {
        Text(name)
        Button { engine.updateScene(name) } label: { Label("Reset to current view", systemImage: "arrow.clockwise") }
        Button { sceneRenameText = name; sceneRenameTarget = name } label: { Label("Rename…", systemImage: "pencil") }
        Button(role: .destructive) { engine.deleteScene(name) } label: { Label("Delete", systemImage: "trash") }
    }

    // Overlay chips stay glanceable: cap the displayed name (full name lives in
    // the Scenes tab + the long-press menu) so one long rename can't blow out
    // the row / clip the selected chip.
    private func shortSceneName(_ n: String) -> String {
        n.count > 8 ? String(n.prefix(7)) + "…" : n
    }

    // Long-press / right-click context menu state (shared macOS + iOS): the color
    // sub-sheet toggle + the residue sel it colors. Both platforms present the
    // same menu from engine.longPressHit (iOS long-press, macOS right-click).
    @State private var showLongPressColor = false
    @State private var longPressColorSel: String?

    // Buttons for the long-press / right-click context menu. Empty space →
    // scene-level actions; a hit → residue-scoped actions on hit.sel (an
    // obj/chain/resi selector). Shared by iOS (long-press) and macOS (right-click).
    @ViewBuilder
    private func longPressActions(_ hit: LongPressHit) -> some View {
        if hit.isEmpty {
            Button("Reset view") { engine.runCommand("reset") }
            Button("Deselect all") { engine.runCommand("deselect") }
        } else {
            Button("Zoom to residue") { engine.runCommand("zoom (\(hit.sel)), animate=1") }
            Button("Select residue") { engine.runCommand("select sele, (?sele) or (\(hit.sel))\nenable sele") }
            Button("Label residue") { engine.runCommand("label first (\(hit.sel)), '\(hit.resn)\(hit.resi)'") }
            Button("Hide residue") { engine.runCommand("hide everything, (\(hit.sel))") }
            Button("Center here") { engine.runCommand("center (\(hit.sel))") }
            Button("Auto-lock focus") { engine.runCommand(CameraCommands.lockFocus(on: hit.sel)) }
            Button("Color…") { longPressColorSel = hit.sel; showLongPressColor = true }
        }
        Button("Cancel", role: .cancel) {}
    }

    // Color choices for the "Color…" sub-sheet (a few presets + by-element).
    @ViewBuilder
    private func longPressColorActions() -> some View {
        let sel = longPressColorSel ?? ""
        ForEach(["red", "orange", "yellow", "green", "cyan", "blue", "magenta", "white"], id: \.self) { c in
            Button(c.capitalized) { engine.runCommand("color \(c), (\(sel))") }
        }
        Button("By element") { engine.runCommand("python\nfrom pymol import util; util.cnc('(\(sel))')\npython end") }
        Button("Cancel", role: .cancel) {}
    }

    /// True while any MLX Design inference is in flight. Routes through
    /// PyMOLEngine.isDesignCalculating (a @Published property kept in sync via Combine)
    /// so ContentView re-renders and the `.disabled()` modifiers below take effect.
    /// Placed before the #if os(iOS) block so it is visible to both iOS rail toggles
    /// (inside that block) and macOS toolbar items (outside it).
    /// Returns false unconditionally in non-MPNN builds (no design mode exists).
    private var isDesignLocked: Bool {
        #if RAYMOL_MPNN
        return engine.isDesignCalculating
        #else
        return false
        #endif
    }

    // iPhone landscape == compact width + compact height (iPad is regular height in
    // both orientations; iPhone portrait is compact width + regular height).
    // Declared outside the #if os(iOS) block because the SHARED pane rail
    // (topPaneRail / railTongue) reads it to drop pill labels on the narrow phone
    // rail. macOS has no size classes, so it is unconditionally false there.
    private var isPhoneLandscape: Bool {
        #if os(iOS)
        return hSize == .compact && vSize == .compact
        #else
        return false
        #endif
    }
    // Effective pane bindings: iPhone landscape uses its own minimal-default state;
    // everywhere else (iPad, macOS) the shared show* bools. Also outside
    // #if os(iOS) — since #325 the macOS layout drives the same rail and tongue.
    // Phone portrait Lights mode (#623) adds one case: the console gives way
    // to the docked sheet (LightsPaneRule) and its pill shows it off; tapping
    // it writes the override and the stored flag, so once touched it behaves
    // as usual. The mode itself never writes the stored flag.
    private var consoleBinding: Binding<Bool> {
        #if os(iOS)
        if isPhoneLandscape { return $landConsole }
        if phoneLightsDocked {
            return Binding(get: { LightsPaneRule.shows(stored: showCommandPanel, override: lightsShowsConsole,
                                                       docked: true) },
                           set: { lightsShowsConsole = $0; showCommandPanel = $0 })
        }
        return $showCommandPanel
        #else
        return $showCommandPanel
        #endif
    }
    // The sequence strip's effective binding: the shared engine flag, with the
    // same phone portrait Lights case as the console.
    private var sequenceBinding: Binding<Bool> {
        #if os(iOS)
        if phoneLightsDocked {
            return Binding(get: { LightsPaneRule.shows(stored: engine.sequenceVisible,
                                                       override: lightsShowsSequence, docked: true) },
                           set: { lightsShowsSequence = $0; engine.sequenceVisible = $0 })
        }
        return $engine.sequenceVisible
        #else
        return $engine.sequenceVisible
        #endif
    }

    // Where the Lights tools go (#623, #885, LightsToolsPlacement): by size
    // class on iOS (the light menu and on-demand bottom sheet in phone
    // portrait, the side panel on compact height, the float on iPad), the side
    // column on macOS.
    private var lightsPlacement: LightsToolsPlacement {
        #if os(iOS)
        return LightsToolsPlacement.resolve(compactWidth: hSize == .compact, compactHeight: vSize == .compact)
        #else
        return .column
        #endif
    }
    // Phone portrait (the iPhoneLayout) in Lights mode: the console, the
    // sequence strip and the bottom panel give way to the portrait light tools
    // (the light menu on the bar, and the bottom sheet while the full editor
    // is open, #885).
    private var phoneLightsDocked: Bool {
        #if os(iOS)
        return hSize == .compact && vSize == .regular && engine.interactionMode == .lights && !iosFullScreen
        #else
        return false
        #endif
    }
    // Compact height (every iPhone in landscape) in Lights mode: the tools
    // take the trailing panel slot, whatever the Objects toggle says.
    private var lightsSidePanelShown: Bool {
        #if os(iOS)
        return lightsPlacement == .sidePanel && engine.interactionMode == .lights && !iosFullScreen
        #else
        return false
        #endif
    }
    private var objectsBinding: Binding<Bool> {
        #if os(iOS)
        return isPhoneLandscape ? $landObjects : $showObjectPanel
        #else
        // #914: in a window too narrow to dock, "shown" is the full-width panel.
        // The user's choice is still written to the persisted flag, so widening
        // the window keeps it (opened → docks; closed → stays closed).
        return Binding(
            get: { engine.macInspectorNarrow ? engine.macInspectorNarrowOpen : showObjectPanel },
            set: { shown in
                if engine.macInspectorNarrow { engine.macInspectorNarrowOpen = shown }
                showObjectPanel = shown
            })
        #endif
    }

    #if os(iOS)
    // Default to the Objects tab: a touch user tunes representations far more
    // than they type commands, and it avoids greeting them with console log text.
    @State private var selectedTab = 1
    @State private var showFetch = false
    @State private var fetchID = ""
    // Confirmation for the destructive "Clear session" reset action.
    @State private var showClearSessionConfirm = false
    // iPhone: the transport floats as a 1-line peek over the viewport and
    // expands in place to the full multi-row control. (Ignored on regular-width
    // iPad, where the bar is always full.)
    @State private var transportExpanded = false
    // Test affordance (PYMOL_AUTOSHEET=builder|export): auto-present a movie
    // sheet so the screenshot harness can capture it (simctl can't tap).
    @State private var showBuilderSheet = false
    @State private var showExportSheet = false
    // Explainer when "Export Movie" is tapped with no animation built yet.
    @State private var showNoMovieAlert = false
    @State private var showSettingsSheet = false
    // The panel + viewport FRAME resize live while dragging the divider, but the
    // Metal DRAWABLE is frozen during the drag (engine.suppressDrawableResize) so
    // the renderer doesn't reallocate all offscreen targets (MSAA/SSAO/shadow/RT/
    // OIT/post) every frame — the choppy/OOM cause. One reshape fires on release.
    // Test affordance (PYMOL_AUTOEXPORTMOVIE="mp4|gif,first,last"): run a headless
    // movie export and copy the result to /tmp so the harness can validate it.
    @StateObject private var exportTester = MovieExporter()

    // Adaptive control surface. Placement + sizing depend on size class AND
    // orientation: a resizable SIDE column only on a regular-width iPad in
    // landscape (where there's horizontal surplus); otherwise — portrait, or any
    // COMPACT-width device (iPhone) — a resizable BOTTOM panel, so the 3D viewport
    // stays maximal. `panelFrac` (committed at each drag end) is the panel's share
    // of the short axis; `panelCollapsed` hides it for a full-bleed viewport.
    @Environment(\.horizontalSizeClass) private var hSize
    // verticalSizeClass distinguishes iPhone orientation: on iPhone, landscape ==
    // vSize.compact, portrait == vSize.regular (iPad is .regular in both). So
    // "iPhone portrait" == hSize.compact && vSize.regular — the only case that
    // keeps the compact bottom-panel layout; everything else (iPad both
    // orientations, iPhone landscape) uses the mac-style layout.
    @Environment(\.verticalSizeClass) private var vSize
    @State private var panelFrac: CGFloat = 0.53
    @State private var committedFrac: CGFloat = 0.53
    /// True while dragging the panel divider; resets on gesture end or cancel (#724).
    @GestureState private var dividerDragging = false
    /// The divider's drag froze the drawable and has not released it yet, so
    /// a cancel or the divider leaving the layout (rotation) releases only a
    /// freeze it set, never another feature's (#724).
    @State private var dividerFroze = false
    @State private var panelCollapsed = false
    // iPhone: full-screen viewport mode (hides the bottom panel + sequence strip).
    // Currently always off — the explicit toggle was removed; collapse the rail +
    // inspector instead for an immersive view.
    @State private var iosFullScreen = false
    // Settings tab: in-panel drill into the display-settings card.
    @State private var settingsSceneOpen = false
    // Panel fraction to restore after the Theme Studio closes (it temporarily
    // opens to ~60% of the screen so the viewport/studio split matches the spec).
    @State private var fracBeforeThemeStudio: CGFloat? = nil
    private let themeStudioFrac: CGFloat = 0.6
    // Panel share to return to when no detail view is open. While a detail view
    // (SCENE or an object card) is expanded the panel auto-grows to its max so
    // the options are visible; collapsing restores this remembered size.
    @State private var collapsedFrac: CGFloat = PanelLayout.defaultPanelFrac
    // The remembered ("collapsed") panel share, persisted across launches (#332).
    // Written at each drag end; read once in onAppear to seed the three @States.
    @AppStorage(PanelLayout.panelFracKey)
    private var storedPanelFrac = Double(PanelLayout.defaultPanelFrac)
    // Portrait per-tab "hug content" sizing: natural content height per tab tag,
    // reported via PaneHeightKey. The portrait panel sizes to the active tab's
    // content (capped). (panelFrac/committedFrac above are now iPad-only.)
    @State private var paneHeights: [Int: CGFloat] = [:]
    @State private var didConfigForCompact = false
    @AppStorage("ipadGestureCoachSeen") private var gestureCoachSeen = false
    @State private var showGestureLegend = false

    // Test hook (PYMOL_SKIP_GESTURE_HELP): suppress the first-run gesture-coach
    // overlay entirely. On a fresh simulator gestureCoachSeen defaults to false,
    // so the coach auto-appears once a structure loads and its full-screen dimming
    // background (see gestureCoachOverlay) swallows the very first tap — which
    // makes XCUITests that tap a viewport chip on launch fail. Setting this env
    // var to any value keeps the coach from ever appearing; the manual "Gesture
    // help" button still works.
    private var skipGestureHelp: Bool {
        ProcessInfo.processInfo.environment["PYMOL_SKIP_GESTURE_HELP"] != nil
    }

    // iPhone-LANDSCAPE pane visibility. Separate from the iPad bools (showCommand/
    // Object, which default ON) so iPhone landscape starts MINIMAL —
    // Console + Objects OFF, showing just the viewport (+ the sequence
    // strip if the shared engine.sequenceVisible is on). They persist across
    // rotations (so a pane the user turned on stays on). iPad keeps the show* bools.
    // Persisted per #332, keeping their minimal defaults for a first launch.
    @AppStorage(PanelLayout.landscapeConsoleVisibleKey) private var landConsole = false
    @AppStorage(PanelLayout.landscapeObjectsVisibleKey) private var landObjects = true
    // The actual right-edge window safe-area inset (the Dynamic Island only when
    // it's on the trailing side). Fed by SafeAreaReader via UIKit's
    // safeAreaInsetsDidChange — reliable across a landscapeLeft<->Right flip,
    // unlike geo.safeAreaInsets (which reports the island inset regardless of side).
    @State private var windowTrailingInset: CGFloat = 0
    // The window's BOTTOM safe-area inset (the home indicator). iPhone portrait runs
    // the viewport full-bleed under the safe area, so the collapsed inspector tongue
    // (a .bottom overlay on the viewport) would otherwise land on the system gesture
    // bar. We lift the tongue by this inset. Fed by SafeAreaReader.
    @State private var windowBottomInset: CGFloat = 0
    // In landscape the window reports the island inset SYMMETRICALLY on both sides,
    // so the insets can't tell us which side the island is physically on — the
    // interface orientation does. Verified on-device (iPhone 15 Pro): when the
    // island sits on the RIGHT the interface orientation is .landscapeRight.
    @State private var islandOnRight = false
    // True when the interface is in a portrait orientation. On iPad this gates the
    // expanded-timeline dock (landscape-only): its entry points are disabled and
    // the dock auto-closes on rotation into portrait. Fed by refreshIslandSide().
    @State private var interfacePortrait = false

    private func refreshIslandSide() {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let io = scene?.interfaceOrientation {
            interfacePortrait = io.isPortrait
            // Verified on-device (iPhone 15 Pro, yellow bg) AND on-sim (cutout visible
            // inside a debug-colored stripe): the Dynamic Island sits on the physical
            // RIGHT when interfaceOrientation == .landscapeLeft. (The naming is
            // counter-intuitive; trust the empirical mapping, not the enum label.)
            islandOnRight = (io == .landscapeLeft)
        }
        #endif
    }

    // iPad in portrait (regular width + portrait interface orientation). The
    // expanded timeline dock is landscape-only, so its Expand button + the nav-bar
    // clapperboard toggle are disabled here and the dock auto-closes on rotation.
    private var isPadPortrait: Bool { hSize != .compact && interfacePortrait }

    // ── Bottom-edge chrome: the parked tongue vs the camera dock (#474) ──────
    //
    // In a PORTRAIT layout with the inspector closed, the horizontal tongue parks
    // on the viewport's bottom edge — the same edge CameraDock docks to. The dock
    // overlay is declared inside `viewportView` while the tongue overlay is applied
    // by the layout that wraps it, so the tongue wins the z-order and lands across
    // the dock's icon row (only the pill is hit-testable, so it also swallowed taps
    // on the buttons under it). The dock pads itself clear of the pill instead.

    // True when that horizontal pill is parked at the bottom edge. Landscape parks
    // the tongue on the trailing edge instead, where it can't reach the dock.
    // The phone light sheet (#623) takes the bottom edge in Lights mode, and
    // the parked tongue is hidden meanwhile.
    private var bottomTongueShown: Bool {
        guard !showThemeStudio, !iosFullScreen, !objectsBinding.wrappedValue, !phoneLightsDocked else { return false }
        return isPadPortrait || (hSize == .compact && vSize == .regular)
    }
    // How far the parked tongue is lifted off the bottom edge: the iPhone viewport
    // is full-bleed under the home indicator and needs that cleared by hand; iPad
    // keeps the standard safe area, so the edge is already clear.
    private var bottomTongueInset: CGFloat { hSize == .compact ? windowBottomInset : 0 }
    // Camera dock bottom margin: its usual 10pt, or above the tongue when parked.
    private var cameraDockBottomPad: CGFloat {
        bottomTongueShown ? bottomTongueInset + parkedTongueHeight + 8 : 10
    }

    // iPad (regular size class) mac-style layout state. The left column stacks the
    // terminal (CommandPanel) on top, the sequence (SequencePanel) under it, then
    // the viewport — matching the desktop app. `termH` is the resizable terminal
    // height (drag the divider beneath it); the sequence strip auto-sizes to its
    // row count; the right column (Objects / Raymond) has a fixed ideal width.
    // 0 means "not seeded yet": the height is resolved lazily from the persisted
    // fraction (a fifth of the screen on a first launch, #331/#332) the first time
    // a layout knows how tall the screen is — see iosConsoleHeight.
    @State private var termH: CGFloat = 0
    @State private var committedTermH: CGFloat = 0

    /// The iOS console height for a screen of `total` points: the persisted share
    /// until the user drags, then whatever they dragged to. The [60, 33%] clamp is
    /// the iOS layout's own long-standing rule and is applied last.
    private func iosConsoleHeight(total: CGFloat) -> CGFloat {
        let maxTerm = max(140, total * 0.33)
        let base = termH > 0
            ? termH
            : PanelLayout.consoleHeight(frac: CGFloat(consoleFrac), windowHeight: total,
                                        defaultHeight: PanelLayout.iosDefaultConsoleHeight,
                                        minHeight: PanelLayout.iosMinConsoleHeight,
                                        maxHeight: maxTerm)
        return min(max(base, PanelLayout.iosMinConsoleHeight), maxTerm)
    }

    private var iPadOSLayout: some View {
        NavigationStack {
            GeometryReader { geo in
                // iPhone PORTRAIT keeps the compact bottom-panel layout; everything
                // else (iPad both orientations + iPhone LANDSCAPE) uses the mac-style
                // layout (terminal+sequence above the viewport, Objects+Raymond panel).
                let phonePortrait = hSize == .compact && vSize == .regular
                // The Movie tab (tag 2) IS the timeline on iPhone: enter it directly
                // from the tab selection (not just after onChange sets timelineMode),
                // so there's no 1-frame flash of the old builder pane.
                // The Lights tools' resets and DEBUG layout line (#623) observe
                // the one layout site.
                observingLightsLayout(Group {
                    // iPhone: the Movie tab hosts the timeline (the tab bar stays).
                    // iPad: the timeline lives in the right inspector's Movie tab and
                    // optionally docks full-width at the bottom (iPadMacStyleLayout) —
                    // no full-screen takeover, so the inspector stays usable.
                    if phonePortrait {
                        iPhoneLayout(geo: geo)
                    } else if isPhoneLandscape {
                        // iPhone landscape mirrors the portrait UX with the same
                        // 5-tab control panel, docked on the RIGHT instead of bottom.
                        iPhoneLandscapeLayout(geo: geo)
                    } else {
                        iPadMacStyleLayout(geo: geo)
                    }
                })
                .overlay(alignment: .center) {
                    if !gestureCoachSeen && !skipGestureHelp && !engine.objects.isEmpty { gestureCoachOverlay }
                }
            }
            // Full-bleed on iPhone: the viewport uses every pixel, including under
            // the notch / Dynamic Island and behind the (transparent) nav bar, for
            // an immersive 3D view. iPad keeps the standard safe area so the
            // iPadOS 26 floating-toolbar capsule reserves its space and never
            // overlaps the Objects panel / terminal (it floats over content that
            // ignores the safe area). Ignore only the CONTAINER region (notch/bars)
            // — NOT the keyboard — so keyboard avoidance still pushes the console +
            // command field up above the on-screen keyboard.
            .ignoresSafeArea(.container, edges:
                (hSize == .regular && vSize == .regular) ? []      // iPad: standard safe area
                : isPhoneLandscape ? .all                          // iPhone landscape: island letterbox handled inline
                : [.bottom, .horizontal])                          // iPhone portrait: keep the rail/chrome below the status bar + island
            // A field of the iPad float with the keyboard (#725): the size the
            // layouts read holds too, so the panes sized from it (the portrait
            // bottom inspector, the console) and the viewport between them keep
            // their heights. The layouts' own rule covers what is inside them.
            .ignoresSafeArea(lightsFieldFocused && lightsPlacement == .floating ? .keyboard : [], edges: .bottom)
            #if os(iOS)
            // Track the real per-side window safe-area inset (correct across a
            // landscapeLeft<->Right flip) for the landscape panel's trailing inset.
            .background {
                SafeAreaReader { insets in
                    if windowTrailingInset != insets.right { windowTrailingInset = insets.right }
                    if windowBottomInset != insets.bottom { windowBottomInset = insets.bottom }
                }
            }
            #endif
            // (Move / Measure bars now dock in the rail stack — see iPhoneLayout,
            // iPhoneLandscapeLayout, and iPadMacStyleLayout — so the former
            // top-safe-area inset that hosted them is gone.)
            // iPad PORTRAIT: large left-aligned nav title. iPhone portrait uses a
            // compact in-content title (see iPhoneLayout) — the iOS large title
            // reserved too much top space on the phone. Landscape has no nav title
            // (it heads the right inspector panel; iPhone landscape hides the nav bar).
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            // iPhone landscape hides the nav bar entirely (its toolbar items are
            // re-floated over the viewer) so the right panel content starts at the
            // very top with no nav-bar gap.
            // Nav bar hidden on ALL devices; the title + Open/Save/Export float
            // in-content (iPhone: top row; iPad portrait: top band; landscape: the
            // right inspector header) so nothing wastes a nav-bar row.
            .toolbar(.hidden, for: .navigationBar)
            // Auto-grow the panel when a detail view opens so its options are
            // visible (the panel's ScrollView covers any remaining overflow);
            // restore the user's size when everything collapses.
            .onChange(of: engine.expandedDetail) { detail in
                // The immediate rep-detail poll on expand is fired from
                // PyMOLEngine.expandedDetail's didSet (so every layout — incl.
                // macOS, which has no such observer — populates at once, #107).
                // Here we only drive the iPhone panel auto-grow.
                // Only the iPhone (compact) bottom panel auto-grows; the iPad
                // mac-style right column scrolls its own content at fixed width.
                guard hSize == .compact else { return }
                withAnimation(.easeInOut(duration: 0.22)) {
                    if detail != nil {
                        panelFrac = 0.6
                        committedFrac = 0.6
                    } else {
                        panelFrac = collapsedFrac
                        committedFrac = collapsedFrac
                    }
                }
            }
            // A full-height tab needs near-full height to be usable, so selecting
            // tab 3 grows the bottom panel to fill; leaving it restores the
            // remembered normal size. Compact (iPhone) only.
            .onChange(of: selectedTab) { tab in
                guard hSize == .compact else { return }
                withAnimation(.easeInOut(duration: 0.22)) {
                    if tab == 3 {
                        panelFrac = 0.92
                        committedFrac = 0.92
                    } else if committedFrac >= 0.85 {
                        panelFrac = collapsedFrac
                        committedFrac = collapsedFrac
                    }
                }
            }
            // Move (Move-mode toggle) replaces the Timeline/movie button here: the
            // clapperboard rendered as an unlabeled circle and jumped users into
            // movie mode unexpectedly, so it was removed (movie/timeline stays on
            // the Movie tab / ⌥⌘M). iPad per-pane toggles now live in master's
            // reworked inspector (iosPadPanelMenu retired).
            // Nav bar is hidden on all iOS devices; Open/Save/Export + the title are
            // floated in-content (top row / top band / inspector header) via
            // iosToolPills(), so there's no nav-bar toolbar content here.
            .fileImporter(isPresented: $showFileImporter,
                          allowedContentTypes: iosImportTypes,
                          allowsMultipleSelection: false) { result in
                iosHandleImport(result)
            }
            .alert("Fetch from PDB", isPresented: $showFetch) {
                TextField("PDB ID (e.g. 1ubq)", text: $fetchID)
                    .textInputAutocapitalization(.never)
                Button("Fetch") { iosFetch() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Download a structure from the RCSB PDB.")
            }
            .alert("Clear session?", isPresented: $showClearSessionConfirm) {
                Button("Clear", role: .destructive) { engine.clearSessionAndAutosave() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes all loaded structures and resets the view, effects, and settings to defaults. This can’t be undone.")
            }
            // Long-press context menu: a native action sheet for the atom/residue
            // under the press (or scene-level actions on empty space). Presented
            // when handleLongPress → engine.longPressPick sets engine.longPressHit.
            // Suppressed in Design mode — taps route to DesignController instead
            // (see handleTap #if RAYMOL_MPNN block) so the action sheet must not fire.
            .confirmationDialog(
                engine.longPressHit?.title ?? "",
                isPresented: Binding(get: { engine.longPressHit != nil && !engine.designMode },
                                     set: { if !$0 { engine.longPressHit = nil } }),
                titleVisibility: .visible,
                presenting: engine.longPressHit
            ) { hit in
                longPressActions(hit)
            }
            // Color sub-sheet (confirmationDialog buttons can't nest, so "Color…"
            // opens this second sheet for the residue captured in longPressColorSel).
            .confirmationDialog("Color residue", isPresented: $showLongPressColor,
                                titleVisibility: .visible) {
                longPressColorActions()
            }
            .sheet(isPresented: $showGestureLegend) {
                VStack(spacing: 16) {
                    gestureLegendCard
                    Button("Done") { showGestureLegend = false }
                        .buttonStyle(.bordered)
                }
                .padding(24)
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showBuilderSheet) { MovieBuilderSheet() }
            .sheet(isPresented: $showExportSheet) { MovieExportSheet() }
            .sheet(isPresented: $showSettingsSheet) { SettingsSheet() }
        }
        .preferredColorScheme(themeManager.active.resolvedColorScheme)
        .tint(themeManager.active.tabTint.color)
        .onChange(of: engine.isReady) { ready in if ready { applyPersistedTheme() } }
        .onChange(of: showThemeStudio) { open in
            if open {
                engine.beginThemePreview()
                // Mobile: open the studio to a ~60% sheet (viewport ~40% above),
                // matching the spec; restore the prior panel size on close.
                fracBeforeThemeStudio = panelFrac
                withAnimation(.easeInOut(duration: 0.2)) {
                    panelCollapsed = false
                    panelFrac = themeStudioFrac
                }
            } else {
                engine.endThemePreview()
                if let prior = fracBeforeThemeStudio {
                    withAnimation(.easeInOut(duration: 0.2)) { panelFrac = prior }
                    fracBeforeThemeStudio = nil
                }
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            refreshIslandSide()   // interface orientation is valid immediately (no settle delay)
            // The expanded timeline dock is landscape-only on iPad: collapse it when
            // rotating into portrait so it never lingers behind a disabled toggle.
            if hSize != .compact && interfacePortrait && engine.timelineMode {
                withAnimation(.easeInOut(duration: 0.2)) { engine.timelineMode = false }
            }
        }
        #endif
        .onAppear {
            #if os(iOS)
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            refreshIslandSide()
            #endif
            initializeEngine()
            maybePresentFirstBootTheme()
            // iPhone (compact): start full-screen with the panel collapsed and
            // the 64pt sequence strip off — the controls are a peek to expand.
            if !didConfigForCompact {
                didConfigForCompact = true
                if hSize == .compact { panelCollapsed = true }
                // Per-idiom sequence-strip default, applied ONLY on a genuine
                // first run: iPhone (compact) starts without the 64pt strip —
                // the controls are a peek to expand — while iPad (regular)
                // defaults to the mac-style terminal + sequence stack above the
                // viewport. Once the user has toggled it, the persisted choice
                // wins (#332), so this must not run again.
                if UserDefaults.standard.object(forKey: PanelLayout.sequenceVisibleKey) == nil {
                    engine.sequenceVisible = (hSize != .compact)
                }
                // Restore the bottom-panel share (#332), clamped so a value saved
                // on another device/orientation can't hide the viewport.
                let frac = PanelLayout.clampPanelFrac(CGFloat(storedPanelFrac))
                panelFrac = frac
                committedFrac = frac
                collapsedFrac = frac
                // Test affordance (screenshot harness): force the panel open so
                // the responsive layout can be captured without a tap, which
                // simctl can't synthesize. PYMOL_AUTOPANEL=open|closed.
                if let p = ProcessInfo.processInfo.environment["PYMOL_AUTOPANEL"] {
                    panelCollapsed = (p != "open")
                    engine.sequenceVisible = (p == "open")
                }
                // Test affordance: fully collapse the top stack + inspector so the
                // full-bleed viewport + floating rail can be screenshotted (simctl
                // can't tap the pills). PYMOL_AUTOCOLLAPSE=1.
                if ProcessInfo.processInfo.environment["PYMOL_AUTOCOLLAPSE"] != nil {
                    showCommandPanel = false
                    engine.sequenceVisible = false
                    showObjectPanel = false
                    landConsole = false
                    landObjects = false
                    panelCollapsed = true
                }
                // Test affordance: preselect a bottom-panel tab for the screenshot
                // harness (simctl can't tap). PYMOL_AUTOTAB=console|objects|movie|settings.
                if let t = ProcessInfo.processInfo.environment["PYMOL_AUTOTAB"] {
                    switch t {
                    case "console":  selectedTab = 0
                    case "objects":  selectedTab = 1
                    case "movie":    selectedTab = 2
                    case "settings": selectedTab = 4
                    case "scenes":   selectedTab = 5
                    default: break
                    }
                }
                // Test affordance: force the in-viewport scene buttons on.
                if ProcessInfo.processInfo.environment["PYMOL_AUTOSCENEBTN"] != nil {
                    showSceneButtons = true
                }
            }
            if let s = ProcessInfo.processInfo.environment["PYMOL_AUTOSHEET"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    if s == "builder" { showBuilderSheet = true }
                    if s == "export" { showExportSheet = true }
                    if s == "settings" { showSettingsSheet = true }
                    if s == "theme" { withAnimation { showThemeStudio = true } }
                    if s == "whatsnew" { whatsNew.presentManually() }
                }
            }
            // Test affordance (screenshot harness): auto-open the Camera control
            // dock so its layout can be captured without a tap (simctl can't
            // synthesize one). Delayed so an AUTOLOAD/AUTOCMD structure is present
            // (the dock only shows when an object exists). PYMOL_AUTOCAMERA=1.
            if ProcessInfo.processInfo.environment["PYMOL_AUTOCAMERA"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    withAnimation(.easeOut(duration: 0.22)) { showCameraPanel = true }
                }
            }
            autoSelectThemeFromEnv()
            if let m = ProcessInfo.processInfo.environment["PYMOL_AUTOMEASURE"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                    engine.setMeasureMode(MeasureKind(rawValue: m) ?? .distance)
                }
            }
            // Test affordance: enter Move mode and make PYMOL_AUTOMOVE=<object>
            // the active object, so the gizmo can be screenshotted without a tap.
            if let mv = ProcessInfo.processInfo.environment["PYMOL_AUTOMOVE"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.8) {
                    engine.setInteractionMode(.move)
                    if !mv.isEmpty { engine.setActiveMoveObject(mv) }
                }
            }
            autoEnterLightsModeFromEnv()
            if let e = ProcessInfo.processInfo.environment["PYMOL_AUTOEXPORTMOVIE"] {
                // "fmt,first,last[,WxH[,quality]]" — fmt: mp4|hevc|mov|gif|png.
                let parts = e.split(separator: ",").map(String.init)
                var o = MovieExportOptions()
                switch parts.first {
                case "gif": o.format = .gif
                case "png": o.format = .png
                case "hevc": o.codec = .hevc
                case "mov": o.codec = .prores
                default: break
                }
                o.width = 640; o.height = 360
                if parts.count > 3 {
                    let wh = parts[3].split(separator: "x").compactMap { Int($0) }
                    if wh.count == 2 { o.width = wh[0]; o.height = wh[1] }
                }
                if parts.count > 4, let q = MovieQuality(rawValue: parts[4]) { o.applyPreset(q) }
                let f = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
                let l = parts.count > 2 ? (Int(parts[2]) ?? 10) : 10
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                    exportTester.start(engine: engine, options: o, first: f, last: l, fps: 15)
                }
            }
            #if RAYMOL_MPNN
            // Test affordance (PYMOL_AUTODESIGN="<object>[,<selection>]"): enter
            // Design mode, focus the object, and optionally designate a selection as
            // the region and run one redesign. Logs a grep-able marker on completion.
            // This is the only headless way to drive Design mode; pair with
            // PYMOL_AUTOLOAD to get a structure in first.
            if let d = ProcessInfo.processInfo.environment["PYMOL_AUTODESIGN"] {
                let parts = d.split(separator: ",").map(String.init)
                let objectName = parts.first ?? ""
                let selectionName = parts.count > 1 ? parts[1] : nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                    guard !objectName.isEmpty else {
                        NSLog("AUTODESIGN_FAIL: no object given")
                        return
                    }
                    guard DesignAvailability.isSupported else {
                        NSLog("AUTODESIGN_FAIL: Design mode not supported on this OS (requires iOS \(DesignAvailability.minimumIOSMajorVersion)+)")
                        return
                    }
                    engine.setDesignMode(true)
                    let c = engine.designController
                    Task { @MainActor in
                        await c.focusAwait(objectName)
                        guard c.focusObject != nil, !c.focusResidues.isEmpty else {
                            NSLog("AUTODESIGN_FAIL: focus produced no residues for \(objectName)")
                            return
                        }
                        if let sel = selectionName {
                            // Unified path: a named selection reaches Design mode by
                            // becoming 'sele', exactly as it does from the prompt.
                            // '?' so a name that does not exist empties 'sele' rather
                            // than raising, and the guard below reports it.
                            engine.runPython(
                                "from pymol import cmd as _c; _c.select('sele', '(?\(sel))', enable=1)")
                            c.syncFromSele()
                            guard c.regionModeActive else {
                                NSLog("AUTODESIGN_FAIL: selection '\(sel)' matched no designable residues")
                                return
                            }
                            await c.redesignSelectionAwait()
                            if let err = c.errorText {
                                NSLog("AUTODESIGN_FAIL: \(err)")
                                return
                            }
                        }
                        let score = c.sequenceScore.map { String(format: "%.4f", $0) } ?? "nil"
                        NSLog("AUTODESIGN_DONE: \(objectName) score=\(score) edits=\(c.editCount)")
                    }
                }
            }
            #endif
        }
        // The Movie tab IS the timeline: on iPhone it renders inside the tab UI
        // (tab bar stays visible — no Done). Keep timelineMode synced to the tab
        // so the TransportBar's timeline styling applies, and reset it on leave.
        .onChange(of: selectedTab) { tab in
            if hSize == .compact {
                withAnimation(.easeInOut(duration: 0.2)) { engine.timelineMode = (tab == 2) }
            }
            // Entering the Movie tab = authoring; stop any model-inspection playback
            // and hand the objects back to the movie (releasing their pinned states).
            if tab == 2 { engine.pause(); engine.stopAllObjectStates(releasing: true) }
        }
        // Programmatic entry (test hooks / "Open in movie"): flipping timelineMode
        // on iPhone jumps to the Movie tab that now HOSTS the timeline.
        .onChange(of: engine.timelineMode) { on in
            if hSize == .compact && on && selectedTab != 2 {
                withAnimation(.easeInOut(duration: 0.2)) { selectedTab = 2 }
            }
        }
        .onChange(of: exportTester.finishedURL) { url in
            guard let url = url else { return }
            let dst = URL(fileURLWithPath: "/tmp/pymol_export_test.\(url.pathExtension)")
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.copyItem(at: url, to: dst)
            NSLog("EXPORTTEST_DONE: \(dst.path)")
        }
    }

    // MARK: iPhone (compact) layout — UNCHANGED

    // The original iPhone arrangement: the 3D viewport fills the screen and a
    // single resizable/collapsible control panel (TabView of Console / Objects /
    // Sequence / Raymond) docks at the bottom. Selecting a tab and dragging the
    // divider behave exactly as before.
    // Bottom-panel chrome that must fit ABOVE the reported pure content height:
    // the floating tab bar's footprint + a little breathing room. Tuned on-device.
    private let portraitPanelChrome: CGFloat = 84

    /// Portrait bottom-panel height, per active tab (no drag — heights are policy
    /// driven). Console is a fixed tall pane; Objects/Scenes/Movie HUG their content
    /// up to a per-tab cap (then scroll); Settings is compact at its root and grows
    /// to 3/4 when a detail editor (Display settings / Themes) is open.
    private func portraitPanelHeight(total: CGFloat) -> CGFloat {
        let floor: CGFloat = 150
        // A detail editor open in Settings → 3/4 of the screen.
        if showThemeStudio || (selectedTab == 4 && settingsSceneOpen) {
            return total * 0.75
        }
        // Measured content + chrome, for the hug tabs.
        func hug(_ tag: Int, cap: CGFloat, extra: CGFloat = 0) -> CGFloat {
            let content = paneHeights[tag].map { $0 + extra + portraitPanelChrome }
            return min(max(content ?? cap, floor), cap)
        }
        switch selectedTab {
        case 0:  return total * 0.5                              // Console — fixed tall
        case 1:  // Objects — hug compact; grow to half-screen when a card is expanded.
            return engine.expandedDetail != nil ? total * 0.5 : hug(1, cap: total / 3, extra: 44)
        case 5:  return hug(5, cap: total * 0.5)                 // Scenes
        case 2:  return hug(2, cap: total * 0.72)               // Movie — timeline studio
        case 4:  return total * 0.42                             // Settings root — compact
        default: return total * 0.45
        }
    }

    // iPad-portrait bottom inspector height — mirrors portraitPanelHeight's policy
    // but keyed to the inspector's segmented tab. The Movie tab hugs its measured
    // content (reportPaneHeight(2)); the scroll-based tabs use fixed caps (they
    // fill a sensible fraction rather than collapsing to nothing).
    private func inspectorPortraitHeight(total: CGFloat) -> CGFloat {
        let floor: CGFloat = 150
        // Segmented picker + blurb row + divider sit above the tab content.
        let chrome: CGFloat = 96
        func hug(_ tag: Int, cap: CGFloat) -> CGFloat {
            let content = paneHeights[tag].map { $0 + chrome }
            return min(max(content ?? cap, floor), cap)
        }
        switch inspectorTab {
        case .objects: return engine.expandedDetail != nil ? total * 0.5 : total / 3
        case .scenes:  return hug(5, cap: total * 0.5)
        case .movie:   return hug(2, cap: total * 0.72)
        case .notes:   return total * 0.5
        case .display: return total * 0.5
        }
    }

    // (Retired) iOS full-screen timeline takeover. The timeline now lives in the
    // iPhone Movie tab (iPhoneLayout) and, on iPad, in the right inspector's Movie
    // tab + an optional bottom dock (iPadMacStyleLayout) — no takeover.

    @ViewBuilder
    private func iPhoneLayout(geo: GeometryProxy) -> some View {
        let total = geo.size.height
        let maxTerm = max(140, total * 0.33)
        let clampedTermH = iosConsoleHeight(total: geo.size.height)
        // Mirrors the iPad portrait model on the phone: the rail is pinned on top
        // (Console·Seq·Move·Measure), panes open UNDER it (Console → Seq →
        // Move/Measure bar), and the inspector docks along the bottom headed by the
        // RayMol title. Collapsed → the rail floats over the full-bleed viewport.
        // In Lights mode the console and the sequence strip give way to the
        // docked light sheet unless brought back from the rail (#623,
        // consoleBinding / sequenceBinding); otherwise these are the stored
        // flags.
        let cTerm = consoleBinding.wrappedValue && !iosFullScreen
        let showSequence = sequenceBinding.wrappedValue
        let anyTop = !iosFullScreen && (cTerm || showSequence
            || engine.interactionMode == .move || engine.measureMode != nil
            || engine.designMode || engine.predictMode
            || engine.interactionMode == .lights)
        VStack(spacing: 0) {
            // Top row, right under the status bar (nav bar is hidden on iPhone):
            // RayMol title on the left, Open/Save/Export on the right. It takes the
            // panel chrome when a pane is open so the whole top reads as one block;
            // transparent (over the full-bleed viewport) when collapsed.
            HStack {
                Text("RayMol")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(themeManager.active.panelText.color)
                Spacer(minLength: 0)
                iosToolPills()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .background(anyTop ? themeChromeBg : Color.clear)
            if anyTop {
                topPaneRail(floating: false).background(themeChromeBg)
                Rectangle().fill(hairlineColor).frame(height: 1)
                if cTerm {
                    CommandPanel(showInput: !RayMolBuild.iosRestricted).frame(height: clampedTermH)
                    termResizeDivider(maxTerm: maxTerm, current: clampedTermH, total: geo.size.height)
                }
                if showSequence {
                    SequencePanel().frame(height: ipadSequenceHeight)
                    Rectangle().fill(hairlineColor).frame(height: 1)
                }
                if engine.interactionMode == .move { moveOverlay }
                else if engine.interactionMode == .lights { lightsBar }
                else if engine.measureMode != nil { measureOverlay }
                else if engine.designMode { designModeBar }
                else if engine.predictMode { predictModeBar }
            }
            // The viewport and the bottom region sit in one UNCONDITIONAL
            // GeometryReader (#623), so MetalViewport keeps one structural
            // position whatever the mode (a conditional wrapper would rebuild
            // the MTKView) and the light sheet reads its room: the viewport
            // plus the sheet's slot. While an Orbit or Pitch field of the
            // sheet has the keyboard, this container ignores it, so the
            // viewport never resizes for it (the console keeps its own
            // keyboard avoidance).
            GeometryReader { lower in
                VStack(spacing: 0) {
                    viewportView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) { if !anyTop { topPaneRail(floating: true) } }
                        // Closed → the tongue rides the viewport's bottom edge (tap to
                        // reopen). Open → it straddles the seam via the inspector overlay
                        // below (which paints on top of both viewport and panel). Hidden
                        // while the light sheet docks there.
                        .overlay(alignment: .bottom) {
                            if !showThemeStudio && !iosFullScreen && !showObjectPanel && !phoneLightsDocked {
                                // Lift the tongue above the home indicator — the viewport is
                                // full-bleed under the bottom safe area, so without this the
                                // tappable pill sits on the system gesture bar.
                                panelTongue(shown: objectsBinding, axis: .horizontal)
                                    .padding(.bottom, bottomTongueInset)
                            }
                        }
                    if !iosFullScreen {
                        // Lights mode: the portrait light tools first (the
                        // full-editor sheet when open, else a zero-height room
                        // reader so the molecule stays unobstructed, #885);
                        // Theme Studio and the inspector come back on exit.
                        if phoneLightsDocked {
                            if LightsPortraitTools.showsSheet(placement: lightsPlacement,
                                                              editorOpen: lightsEditorOpen) {
                                lightsSheet(room: lower.size)
                            } else {
                                // While the editor is closed the inspector, which
                                // speaks a refused 4th shadow (#672), is not on
                                // screen; the gizmo's Shadow chip and the light
                                // menu still refuse, so the refusal is spoken here
                                // (once: the inspector is unmounted meanwhile).
                                Color.clear.frame(height: 0)
                                    .onAppear { lightsRoom = lower.size }
                                    .onChange(of: lower.size) { _, s in lightsRoom = s }
                                    .onReceive(engine.lightsController.shadowRefusalEvents) {
                                        LightsInspectorState.announce(LightsInspectorState.shadowCapAnnouncement)
                                    }
                            }
                        } else if showThemeStudio {
                            ThemeStudioPanel(onClose: { withAnimation(.easeInOut(duration: 0.2)) { showThemeStudio = false } })
                                .environmentObject(engine)
                                .environmentObject(themeManager)
                                .frame(height: portraitPanelHeight(total: total))
                        } else if showObjectPanel {
                            Rectangle().fill(hairlineColor).frame(height: 1)
                            inspectorSwitcher(hugContent: true)
                                .frame(height: inspectorPortraitHeight(total: total))
                                .background(themeChromeBg)
                                .overlay(alignment: .top) {
                                    panelTongue(shown: objectsBinding, axis: .horizontal, seam: true)
                                }
                                .onPreferenceChange(PaneHeightKey.self) { paneHeights = $0 }
                                .animation(.easeInOut(duration: 0.25), value: inspectorTab)
                        }
                    }
                }
            }
            .ignoresSafeArea(lightsFieldFocused ? .keyboard : [], edges: .bottom)
        }
        .animation(.easeInOut(duration: 0.25), value: showObjectPanel)
    }

    // MARK: iPhone landscape — portrait UX, panel docked on the RIGHT

    // Same components as portrait (sequence strip + viewport + the 5-tab control
    // panel), but laid out horizontally: viewport on the left, the panel on the
    // right edge. Full-screen hides the panel; the divider resizes it.
    @ViewBuilder
    private func iPhoneLandscapeLayout(geo: GeometryProxy) -> some View {
        // Right panel uses the SAME width as the portrait panel — i.e. the
        // device's short edge, which in landscape is geo.size.height — so the
        // control content lays out identically in both orientations. (Full-screen
        // hides it; the nav bar is hidden in landscape so the panel starts at top.)
        let panelW = iosFullScreen ? 0 : geo.size.height
        // The Dynamic-Island inset (≈59pt in landscape; 0 on notch-less devices).
        // The window reports it symmetrically, so which physical side it's on comes
        // from islandOnRight (interface orientation).
        let notch = windowTrailingInset
        let maxTerm = max(140, geo.size.height * 0.33)
        let clampedTermH = iosConsoleHeight(total: geo.size.height)
        let cTerm = consoleBinding.wrappedValue && !iosFullScreen
        let anyTop = !iosFullScreen && (cTerm || engine.sequenceVisible
            || engine.interactionMode == .move || engine.measureMode != nil
            || engine.designMode || engine.predictMode
            || engine.interactionMode == .lights)
        HStack(spacing: 0) {
            // Left: the molecular viewer (+ optional sequence strip), with the
            // toolbar buttons floating over its top edge. The 3D viewport bleeds
            // full to the left screen edge — including UNDER the island when it's on
            // the left — but the floating control pill is nudged inward by the island
            // width so it isn't hidden behind the cutout.
            VStack(spacing: 0) {
                if anyTop {
                    // Rail docked on chrome, centered over the viewport (the tool
                    // pills now live in the inspector header, not over the viewer).
                    topPaneRail(floating: false).background(themeChromeBg)
                    Rectangle().fill(hairlineColor).frame(height: 1)
                    if cTerm {
                        CommandPanel(showInput: !RayMolBuild.iosRestricted).frame(height: clampedTermH)
                        termResizeDivider(maxTerm: maxTerm, current: clampedTermH, total: geo.size.height)
                    }
                    if engine.sequenceVisible {
                        SequencePanel().frame(height: ipadSequenceHeight)
                        Rectangle().fill(hairlineColor).frame(height: 1)
                    }
                    if engine.interactionMode == .move { moveOverlay }
                    else if engine.interactionMode == .lights { lightsBar }
                    else if engine.measureMode != nil { measureOverlay }
                    else if engine.designMode { designModeBar }
                    else if engine.predictMode { predictModeBar }
                }
                viewportView
                    .overlay(alignment: .top) {
                        // Rail centered over the viewport.
                        if !anyTop { topPaneRail(floating: true) }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Open · Save · Export now live in the right inspector panel's header
            // (see inspectorSwitcher) — no longer floating over the viewport.
            // Vertical inspector tongue rides on the seam.
            .overlay(alignment: .trailing) {
                // Only when the inspector is CLOSED (tap to reopen); when open the
                // tongue straddles the seam from the panel side (below). Nudge it in
                // past the Dynamic Island when the island is on the RIGHT, so the
                // full-bleed viewport doesn't hide the tongue behind the cutout.
                // Hidden while the light tools take the slot (#623).
                if !showThemeStudio && !objectsBinding.wrappedValue && !lightsSidePanelShown {
                    panelTongue(shown: objectsBinding, axis: .vertical)
                        .padding(.trailing, islandOnRight ? notch : 0)
                }
            }

            if !iosFullScreen && (lightsSidePanelShown || showThemeStudio || objectsBinding.wrappedValue) {
                // Hairline seam between viewport and inspector; the vertical tongue
                // (above) rides on it.
                Rectangle().fill(hairlineColor).frame(width: 1)
                // The panel column is narrowed by the notch on the island-on-RIGHT
                // side so it ends at the black stripe's left edge; .clipped()
                // guarantees nothing paints past it.
                // Lights mode (#623): the docked light tools take the slot
                // first, whatever the Objects toggle says.
                if lightsSidePanelShown {
                    lightsSidePanel
                        .frame(width: panelW - (islandOnRight ? notch : 0), alignment: .leading)
                        .clipped()
                } else if showThemeStudio {
                    ThemeStudioPanel(onClose: { withAnimation(.easeInOut(duration: 0.2)) { showThemeStudio = false } })
                        .environmentObject(engine)
                        .environmentObject(themeManager)
                        .frame(width: panelW - (islandOnRight ? notch : 0), alignment: .leading)
                        .background(themeChromeBg)
                        .clipped()
                } else {
                    inspectorSwitcher()
                        .frame(width: panelW - (islandOnRight ? notch : 0), alignment: .leading)
                        .background(themeChromeBg)
                        .clipped()
                        // Tongue straddles the seam (centered on the hairline), drawn
                        // on top; overlay AFTER .clipped() so it isn't clipped away.
                        .overlay(alignment: .leading) {
                            panelTongue(shown: objectsBinding, axis: .vertical, seam: true)
                        }
                }

                // Island on the RIGHT: solid black letterbox over the cutout, filling the
                // reserved notch width to the window edge (full height via ignoresSafeArea).
                if islandOnRight && notch > 0 {
                    Color.black
                        .frame(width: notch)
                        .ignoresSafeArea(.container, edges: .all)
                }
            }
        }
        // A light field with the keyboard (#623): the viewport and the side
        // panel keep their size; the panel reads the overlap itself.
        .ignoresSafeArea(lightsFieldFocused ? .keyboard : [], edges: .bottom)
    }

    // Floating tool pills for iPhone (nav bar hidden): Open · Save · Export. Used in
    // the portrait top row (beside the RayMol title) and the landscape inspector
    // header. Measure + Move live in the top rail; no full-screen toggle.
    @ViewBuilder
    private func iosToolPills() -> some View {
        HStack(spacing: 2) {
            Button { showFileImporter = true } label: {
                Image(systemName: "folder").frame(width: 42, height: 34)
            }
            .accessibilityLabel("Open")
            Button { iosSaveSession() } label: {
                Image(systemName: "arrow.down.doc").frame(width: 42, height: 34)
            }
            .accessibilityLabel("Save session")
            Menu { exportMenuContent } label: {
                Image(systemName: "square.and.arrow.up").frame(width: 42, height: 34)
            }
            .accessibilityLabel("Export")
        }
        .tint(TimelineTheme.accent)
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
    }

    // MARK: iPad (regular size class) layout — mac-style stack

    // Mirrors the desktop macOSLayout: a left column with the terminal
    // (CommandPanel) on TOP, the sequence (SequencePanel) directly under it (when
    // visible), then the 3D viewport filling the rest; and a right column holding
    // Objects + Raymond. In LANDSCAPE the right column sits beside the left one
    // (like the Mac). In PORTRAIT the same left stack is kept (terminal + sequence
    // ABOVE the viewport, matching the Mac) with the right column as a narrower
    // trailing strip. Panes are shown/hidden via the toolbar's per-pane menu and
    // the terminal height is drag-resizable.
    @ViewBuilder
    private func iPadMacStyleLayout(geo: GeometryProxy) -> some View {
        let landscape = geo.size.width > geo.size.height
        let rightW: CGFloat = 440                          // landscape side column (roomy for the Movie-tab transport)
        let maxTerm = max(140, geo.size.height * 0.33)
        let clampedTermH = iosConsoleHeight(total: geo.size.height)
        // Effective pane visibility: iPhone landscape uses its minimal-default
        // land* state; iPad uses the show* bools (see consoleBinding etc.).
        let cTerm = consoleBinding.wrappedValue
        let cObj  = objectsBinding.wrappedValue
        let showRight = cObj
        // Portrait bottom-panel height (Objects + Raymond below the viewer),
        // resizable via the same divider/panelFrac the iPhone layout uses.
        let bottomH = min(max(geo.size.height * panelFrac, 220), geo.size.height * 0.55)
        // Any top pane open? The rail docks on chrome above the panes; else it
        // floats over the full-bleed viewport. Move & Measure share the bottom slot.
        let anyTop = cTerm || engine.sequenceVisible
            || engine.interactionMode == .move || engine.measureMode != nil
            || engine.designMode || engine.predictMode
            || engine.interactionMode == .lights

        if landscape {
            // LANDSCAPE (iPad + iPhone landscape): left stack (terminal/sequence/
            // viewport) beside a right side column (Objects + Raymond) — the Mac.
            // iPhone is full-bleed (ignoresSafeArea, for the immersive viewport),
            // so the floating top toolbar overlaps the panels — reserve top space
            // for the side panels there so the toolbar never hides the first
            // object / sequence row (iPad reserves the safe area already).
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if anyTop {
                        // Rail docked on chrome, panes opening under it.
                        topPaneRail(floating: false).background(themeChromeBg)
                        Rectangle().fill(hairlineColor).frame(height: 1)
                        if cTerm {
                            CommandPanel(showInput: !RayMolBuild.iosRestricted).frame(height: clampedTermH)
                            termResizeDivider(maxTerm: maxTerm, current: clampedTermH, total: geo.size.height)
                        }
                        if engine.sequenceVisible {
                            SequencePanel().frame(height: ipadSequenceHeight)
                            Rectangle().fill(hairlineColor).frame(height: 1)
                        }
                        // Move / Measure bar — bottom of the top stack, mutually
                        // exclusive, on matching chrome.
                        if engine.interactionMode == .move { moveOverlay }
                        else if engine.interactionMode == .lights { lightsBar }
                        else if engine.measureMode != nil { measureOverlay }
                        else if engine.designMode { designModeBar }
                        else if engine.predictMode { predictModeBar }
                    }
                    viewportView
                        // Collapsed: the rail floats over the full-bleed viewport.
                        .overlay(alignment: .top) {
                            if !anyTop { topPaneRail(floating: true) }
                        }
                    // Expanded timeline docks full-width under the viewport (the
                    // Movie tab's Expand button toggles engine.timelineMode).
                    if engine.timelineMode {
                        Divider()
                        TimelinePanel()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The vertical inspector tongue floats OVER the viewport's trailing
                // edge (transparent) so the VIEWER fills that space instead of a
                // reserved column — matching the portrait bottom tongue. Hidden while
                // Theme Studio is open (it docks directly with its own divider).
                .overlay(alignment: .trailing) {
                    // Closed → tongue on the viewport's trailing edge (tap to
                    // reopen); open → it straddles the seam via the inspector overlay.
                    if !showThemeStudio && !showRight && !lightsSidePanelShown {
                        panelTongue(shown: objectsBinding, axis: .vertical)
                    }
                }
                // Lights mode on a large phone in landscape (compact height,
                // regular width; #623): the docked light tools take the right
                // column first, whatever the Objects toggle says.
                if lightsSidePanelShown {
                    Rectangle().fill(hairlineColor).frame(width: 1)
                    lightsSidePanel
                        .frame(width: rightW)
                        .clipped()
                } else if showThemeStudio {
                    Divider()
                    ThemeStudioPanel(onClose: { withAnimation(.easeInOut(duration: 0.2)) { showThemeStudio = false } })
                        .environmentObject(engine)
                        .environmentObject(themeManager)
                        .frame(width: rightW)
                        .background(themeChromeBg)
                } else if showRight {
                    Rectangle().fill(hairlineColor).frame(width: 1)
                    inspectorSwitcher()
                        .frame(width: rightW)
                        .background(themeChromeBg)
                        .overlay(alignment: .leading) {
                            panelTongue(shown: objectsBinding, axis: .vertical, seam: true)
                        }
                }
            }
            // A light field with the keyboard (#623, #725): the viewport, the
            // side panel and the float keep their size.
            .ignoresSafeArea(lightsFieldFocused ? .keyboard : [], edges: .bottom)
        } else {
            // PORTRAIT (iPad): console + sequence ABOVE the viewer; Objects +
            // Raymond panel BELOW it (side-by-side, resizable).
            VStack(spacing: 0) {
                if anyTop {
                    // Docked top band: rail centered + Open/Save/Export trailing. The
                    // title is hidden when open, so panes open right under the rail.
                    topPaneRail(floating: false)
                        .overlay(alignment: .trailing) { iosToolPills().padding(.trailing, 8) }
                        .background(themeChromeBg)
                    Rectangle().fill(hairlineColor).frame(height: 1)
                    if cTerm {
                        CommandPanel(showInput: !RayMolBuild.iosRestricted).frame(height: clampedTermH)
                        termResizeDivider(maxTerm: maxTerm, current: clampedTermH, total: geo.size.height)
                    }
                    if engine.sequenceVisible {
                        SequencePanel().frame(height: ipadSequenceHeight)
                        Rectangle().fill(hairlineColor).frame(height: 1)
                    }
                    if engine.interactionMode == .move { moveOverlay }
                    else if engine.interactionMode == .lights { lightsBar }
                    else if engine.measureMode != nil { measureOverlay }
                    else if engine.designMode { designModeBar }
                    else if engine.predictMode { predictModeBar }
                }
                viewportView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Collapsed: the top band floats over the full-bleed viewport —
                    // RayMol (left) + rail (center) + Open/Save/Export (right). The
                    // title disappears once a pane opens (the docked band above).
                    .overlay(alignment: .top) {
                        if !anyTop {
                            topPaneRail(floating: true)
                                .overlay(alignment: .leading) {
                                    Text("RayMol")
                                        .font(.system(size: 26, weight: .bold))
                                        .foregroundColor(themeManager.active.panelText.color)
                                        .padding(.leading, 16)
                                }
                                .overlay(alignment: .trailing) { iosToolPills().padding(.trailing, 8) }
                        }
                    }
                    // Bottom inspector tongue rides the seam (only the chevron pill is
                    // hit-testable; the rest passes touches through to the viewport).
                    .overlay(alignment: .bottom) {
                        if !showThemeStudio && !showRight {
                            panelTongue(shown: objectsBinding, axis: .horizontal)
                        }
                    }
                // NOTE: the expanded timeline dock is LANDSCAPE-only. In portrait the
                // timeline is reached via the inspector's Movie tab (below); the
                // Expand button + nav-bar toggle are disabled here (isPadPortrait) and
                // the dock auto-closes on rotation into portrait.
                if showThemeStudio {
                    resizeDivider(landscape: false, total: geo.size.height)
                    ThemeStudioPanel(onClose: { withAnimation(.easeInOut(duration: 0.2)) { showThemeStudio = false } })
                        .environmentObject(engine)
                        .environmentObject(themeManager)
                        .frame(height: bottomH)
                        .background(themeChromeBg)
                } else if showRight {
                    // Hairline seam between viewport and the bottom inspector; the
                    // horizontal tongue (above) rides on it.
                    Rectangle().fill(hairlineColor).frame(height: 1)
                    inspectorSwitcher(hugContent: true)
                        .frame(height: inspectorPortraitHeight(total: geo.size.height))
                        .background(themeChromeBg)
                        .overlay(alignment: .top) {
                            panelTongue(shown: objectsBinding, axis: .horizontal, seam: true)
                        }
                        .onPreferenceChange(PaneHeightKey.self) { paneHeights = $0 }
                        .animation(.easeInOut(duration: 0.25), value: inspectorTab)
                }
            }
            // A light field with the keyboard (#725): the viewport keeps its size.
            .ignoresSafeArea(lightsFieldFocused ? .keyboard : [], edges: .bottom)
        }
    }

    // Sequence strip height on iPad: 1–5 sequence rows. ruler(11)+residue(~15)
    // per row + scrollbar/padding allowance so the text isn't clipped, sized to
    // the minimum that fully shows the ruler + sequence.
    private var ipadSequenceHeight: CGFloat {
        let rows = min(max(engine.sequences.count, 1), 5)
        return CGFloat(rows) * 30 + 28
    }

    #endif  // ── end of the iOS-only layouts ─────────────────────────────────────

    // MARK: - Shared pane chrome: theme colors + the rail / tongue affordances
    //
    // Everything from here to the next `#if os(iOS)` is SHARED. It was iOS-only
    // until #325 converged the macOS panel controls onto the same rail + tongue —
    // the Console / Sequence / Inspector toolbar toggles are gone, and
    // `macOSLayoutBase` now drives these directly. `designModeBar` and
    // `termResizeDivider` are still iOS-only and keep their own guards below.

    // Themed chrome surfaces (so panels/dividers follow the active theme rather
    // than a hardcoded dark gray — e.g. on the Paper/light theme).
    private var themeChromeBg: Color { themeManager.active.panelBackground.color }
    private var dividerBarColor: Color {
        themeManager.active.panelBackground.blended(with: themeManager.active.panelText, 0.12).color
    }
    private var dividerPillColor: Color { themeManager.active.panelText.color.opacity(0.4) }
    // Thin themed seam between the viewport and docked panels / the inspector.
    private var hairlineColor: Color { themeManager.active.panelText.color.opacity(0.18) }
    // The HORIZONTAL tongue pill (see panelTongue) and the height it occupies
    // once the 1pt padding of its strip is counted. Shared so the iOS camera dock
    // can pad itself above the parked pill instead of being painted over (#474).
    private let tonguePillHeight: CGFloat = 16
    private var parkedTongueHeight: CGFloat { tonguePillHeight + 2 }

    // A small protruding "tongue" handle that shows/hides an adjacent inspector
    // panel. Horizontal (a wide little tab) when the panel docks at the bottom;
    // vertical when it docks on the trailing side. Tapping toggles `shown`; the
    // chevron points the way the panel will move. Stays visible when collapsed so
    // the panel can be pulled back. Used by the iPad layouts and, since #325, by the
    // macOS inspector — there WITHOUT seam:true (see that call site).
    @ViewBuilder
    private func panelTongue(shown: Binding<Bool>, axis: Axis, seam: Bool = false) -> some View {
        let isShown = shown.wrappedValue
        let chevron = axis == .horizontal
            ? (isShown ? "chevron.down" : "chevron.up")
            : (isShown ? "chevron.right" : "chevron.left")
        let tab = Button {
            withAnimation(.easeInOut(duration: 0.25)) { shown.wrappedValue.toggle() }
        } label: {
            Image(systemName: chevron)
                .font(.system(size: 10, weight: .bold))
                // Match the toggle pills exactly: OFF = subtle fill + outline; ON
                // (panel shown) = solid accent fill + white chevron, so the tongue
                // reads as a sibling of the rail pills and lights up when open.
                .foregroundColor(isShown ? .white : themeManager.active.panelText.color.opacity(0.82))
                .frame(width: axis == .horizontal ? 52 : 16,
                       height: axis == .horizontal ? tonguePillHeight : 52)
                .background(
                    Capsule()
                        .fill(isShown ? TimelineTheme.accent : themeManager.active.panelText.color.opacity(0.14))
                        .overlay(Capsule().strokeBorder(isShown ? Color.clear : themeManager.active.panelText.color.opacity(0.5), lineWidth: 1))
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Every call site toggles the side panel (objectsBinding), so the
        // shortcut lives here rather than as a parameter (#361). Live binding on
        // iPadOS; on macOS the View-menu command carries the same constant.
        .keyboardShortcut(AppShortcuts.sidePanel)
        .help("\(isShown ? "Hide" : "Show") the side panel"
              + " (\(AppShortcuts.hint(AppShortcuts.sidePanel)))")
        .accessibilityLabel(isShown ? "Hide panel" : "Show panel")
        // Center the little tab within a thin full-width / full-height strip. Only
        // the chevron pill is hit-testable; the rest of the strip passes touches
        // through to the viewport. `seam` shifts the pill toward the viewport by half
        // its size so — when this tongue is attached to the OPEN inspector's near
        // edge (which paints on top) — the pill is centered ON the hairline seam.
        let strip = Group {
            if axis == .horizontal {
                tab.frame(maxWidth: .infinity).padding(.vertical, 1)
            } else {
                tab.frame(maxHeight: .infinity).padding(.horizontal, 1)
            }
        }
        // iPhone chrome fade (#391): every tongue site, so a Plus/Pro Max in
        // landscape (regular width → the iPad-style layout) fades too; pinned
        // (fully shown) on iPad and macOS.
        return strip.offset(x: seam && axis == .vertical ? -9 : 0,
                            y: seam && axis == .horizontal ? -9 : 0)
            .phoneChromeFade(phoneChromeAppearance)
    }

    #if os(iOS)
    // Design-mode docked bar for the iOS layouts. Resolves to EmptyView when the
    // feature is compiled out, so the mode chain in all four layouts can reference
    // it unconditionally. iPhone (compact width) gets the same overlay panel as
    // iPad for now — Task 11 swaps the compact branch to DesignCompactPanel.
    @ViewBuilder
    private var designModeBar: some View {
        #if RAYMOL_MPNN
        if hSize == .compact {
            DesignCompactPanel(controller: engine.designController,
                               engine: engine,
                               theme: themeManager)
        } else {
            DesignOverlayView(controller: engine.designController,
                              engine: engine,
                              theme: themeManager)
        }
        #else
        EmptyView()
        #endif
    }

    // Predict-mode docked bar for the iOS layouts, the peer of `designModeBar`.
    //
    // Unlike Design, this does NOT branch on `hSize`: PredictCompactPanel serves iPhone
    // and iPad alike, because the wide alternative (`PredictBar`) is macOS-only at the
    // API level — it uses `.toggleStyle(.checkbox)`, which does not exist on iOS — and
    // the compact panel lays out correctly at iPad widths, it is simply roomier than it
    // needs to be. If iPad ever earns a denser form, this is where the branch goes.
    //
    // No `#if` for the feature: prediction compiles on both platforms unconditionally.
    // The runtime gate is PredictAvailability, applied at the Tools menu, so `predictMode`
    // can never be true on a device where this would be unusable.
    @ViewBuilder
    private var predictModeBar: some View {
        PredictCompactPanel(controller: engine.predictController,
                            engine: engine,
                            theme: themeManager)
    }
    #endif

    // The twin-tongue "seam rail" welded to the viewport's TOP edge (iPad). Mirrors
    // the bottom inspector tongue: two labeled pills in FIXED slots — Console (left)
    // + Sequence (right) — each toggling its own pane. Shown = accent fill + chevron
    // up (retract the pane up); hidden = muted outline + chevron down (drop it down).
    // Always drawn, so it's the permanent seam between the top pane-stack and the 3D
    // view — the top mirror of the bottom inspector tongue. iPad + macOS (#325).
    //
    // The pinned toggle rail: Console · Seq · Tools. `floating`
    // (nothing open) wraps the pills in a tight blur capsule that hugs them and floats
    // over the full-bleed viewport; when a panel is open the caller docks the rail on
    // matching panel chrome and passes floating:false (bare pills, no capsule).
    @ViewBuilder
    private func topPaneRail(floating: Bool = true, centered: Bool = true) -> some View {
        let pillRow = HStack(spacing: 8) {
            railTongue(icon: "terminal", label: "Console", shown: consoleBinding,
                       shortcut: AppShortcuts.consolePane)
            // No icon — the word "Seq" IS the label. The old `textformat.abc` glyph
            // rendered as a literal "Abc", so the pill read "Abc Seq". Both pills
            // bind the effective flags (the phone Lights case, #623).
            railTongue(icon: nil, label: "Seq", shown: sequenceBinding,
                       shortcut: AppShortcuts.sequencePane)
            // Move / Measure / Design are mutually-exclusive interaction modes, so
            // they share ONE Tools pill that opens a menu (#304) instead of three
            // toggles — the same consolidation as the Mac toolbar's macToolsMenu,
            // and it buys back rail width that iPhone landscape was already short
            // of (labels drop out there). The per-item inference lock lives in
            // interactionToolItems. macOS shows it here too: #325 moved the Mac's
            // Tools control off the toolbar and into this group, so Console · Seq ·
            // Tools is now ONE pill cluster on both platforms.
            railToolsMenu
        }
        .padding(.horizontal, floating ? 8 : 0)
        .padding(.vertical, floating ? 5 : 6)

        // floating → tight frosted capsule hugging the buttons; docked → bare pills
        // on the caller's chrome band. `centered` false left-aligns the row (iPhone
        // landscape, where the floating tool pills occupy the top-right).
        //
        // NOTE the `.allowsHitTesting(false)` on the rim: it is pure decoration, but
        // as a plain overlay it covers the whole capsule and on macOS it SWALLOWS the
        // clicks meant for the pills underneath — they draw, they report AXPress, and
        // nothing happens (bisected in the VM, #325; the docked rail, which has no
        // rim, was always fine). iOS tolerated it, so the iPad rail never showed the
        // bug. Decorative overlays here must stay out of the hit path.
        let styled = Group {
            if floating {
                pillRow
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12))
                        .allowsHitTesting(false))
            } else {
                pillRow
            }
        }
        return HStack(spacing: 0) {
            if centered { Spacer(minLength: 0) }
            styled
            Spacer(minLength: 0)
        }
    }

    // `icon` is optional: a tongue whose label already names the pane (Seq) shows the
    // word alone rather than pairing it with a redundant glyph.
    // `shortcut` (#361) both registers the key on the pill — the live binding on
    // iPadOS hardware keyboards; on macOS the View-menu command with the same
    // AppShortcuts constant is what fires — and names it in the hover tooltip,
    // the pill's only surface that can show a hint.
    private func railTongue(icon: String?, label: String, shown: Binding<Bool>,
                            shortcut: AppShortcuts? = nil) -> some View {
        let on = shown.wrappedValue
        return Button {
            withAnimation(.easeInOut(duration: 0.25)) { shown.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                }
                // Icon-only in iPhone landscape: the narrow viewport shares its top
                // with the floating Open/Save/Export pills, so labels won't fit. An
                // icon-less tongue keeps its label there — dropping it would leave
                // nothing but a chevron.
                if !isPhoneLandscape || icon == nil {
                    Text(label).font(.system(size: 11, weight: .medium))
                }
                Image(systemName: on ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundColor(on ? .white : themeManager.active.panelText.color.opacity(0.82))
            .padding(.horizontal, 9)
            .frame(height: 16)
            .background(
                Capsule()
                    // OFF = a subtle filled capsule + clear outline so the hidden-pane
                    // pills read against the dark rail (were near-invisible at 0.4 text
                    // on transparent). ON = solid accent fill.
                    .fill(on ? TimelineTheme.accent : themeManager.active.panelText.color.opacity(0.14))
                    .overlay(Capsule().strokeBorder(on ? Color.clear : themeManager.active.panelText.color.opacity(0.5), lineWidth: 1))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut?.shortcut)
        .help("\(on ? "Hide" : "Show") the \(label) pane"
              + (shortcut.map { " (\(AppShortcuts.hint($0)))" } ?? ""))
        .accessibilityIdentifier("rail-\(label.lowercased())")
        .accessibilityLabel("\(label) pane, \(on ? "shown" : "hidden")")
    }

    // The iOS peer of macToolsMenu (#304): the three exclusive interaction modes as
    // one rail pill that opens a menu. Wears the same capsule as railTongue so it
    // sits flush in the pill row, and lights up accent while any mode is active —
    // showing THAT mode's icon and name, so the rail still reads at a glance
    // without opening the menu. Labels drop out in iPhone landscape, as before.
    private var railToolsMenu: some View {
        let active = activeInteractionTool
        let on = active != nil
        return Menu {
            interactionToolItems
        } label: {
            HStack(spacing: 4) {
                Image(systemName: active?.railIcon ?? "wrench.and.screwdriver")
                    .font(.system(size: 10, weight: .semibold))
                if !isPhoneLandscape {
                    Text(active?.name ?? "Tools").font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundColor(on ? .white : themeManager.active.panelText.color.opacity(0.82))
            .padding(.horizontal, 9)
            .frame(height: 16)
            .background(
                Capsule()
                    .fill(on ? TimelineTheme.accent : themeManager.active.panelText.color.opacity(0.14))
                    .overlay(Capsule().strokeBorder(on ? Color.clear : themeManager.active.panelText.color.opacity(0.5), lineWidth: 1))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Inherited from the retired macOS toolbar pill: on the Mac this is a real
        // tooltip naming the tools this build has. No-op on iOS.
        .help(toolsMenuHelp)
        .accessibilityLabel(active.map { "Tools, \($0.name) mode on" } ?? "Tools")
    }

    // (Removed: railToggle. Its only callers were the Move / Measure / Design pills,
    // now folded into railToolsMenu — see #304.)

    #if os(iOS)  // ── back to the iOS-only layouts ────────────────────────────────

    // Horizontal drag handle under the terminal that resizes its height. Dragging
    // down grows the terminal; committed on release. Clamped to [60, maxTerm].
    @ViewBuilder
    private func termResizeDivider(maxTerm: CGFloat, current: CGFloat,
                                   total: CGFloat) -> some View {
        ZStack {
            dividerBarColor
            RoundedRectangle(cornerRadius: 2)
                .fill(dividerPillColor)
                .frame(width: 44, height: 4)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 20)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { v in
                    // First drag of the session: adopt the height currently on
                    // screen (seeded from the persisted fraction) as the anchor,
                    // otherwise the pane would jump to 0 + translation.
                    if termH <= 0 { termH = current; committedTermH = current }
                    termH = min(max(committedTermH + v.translation.height,
                                    PanelLayout.iosMinConsoleHeight), maxTerm)
                }
                .onEnded { _ in
                    committedTermH = termH
                    // Persist the new share (#332). Stored as a fraction of the
                    // screen so it survives a rotation or a different device.
                    if let f = PanelLayout.consoleFrac(height: termH, windowHeight: total) {
                        consoleFrac = Double(f)
                    }
                }
        )
    }

    // (Removed: iosMeasureToolbar / iosMoveToolbar. Both were already DEAD before
    // #304 — nothing referenced them, because the only `.toolbar` in this file is
    // the macOS one. iOS enters these modes from the rail, now railToolsMenu.)

    // The 3D viewport — primary in every orientation. Carries the empty-state CTA
    // and a persistent "?" gesture-legend button.
    // True while a cold-launch session restore is showing its last-scene
    // snapshot — suppresses the empty "open a file" state during the reload.
    private var hasRestoreSnapshot: Bool {
        #if os(iOS)
        return engine.restoreSnapshot != nil
        #else
        return false
        #endif
    }

    // (sceneButtonsOverlay moved above, outside #if os(iOS), so macOS can use it.)

    private var viewportView: some View {
        MetalViewport()
            // Test-only (PYMOL_UITEST=1, #623): the element the Lights UI
            // tests pinch and twist on; nothing otherwise.
            .modifier(LightsUITestViewportIdentifier())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Attached here (not the giant body chain) to keep that expression
            // under the Swift type-checker's complexity limit.
            .alert("No movie to export", isPresented: $showNoMovieAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("There’s no animation yet. Open the Movie tab, pick a motion (e.g. Camera → Roll) and tap Build & Play — then Export Movie will render it.")
            }
            // #385: the previous cold-launch restore never finished (the app was
            // killed or crashed mid-restore). Offer to start empty instead of
            // retrying the same restore blindly on every launch.
            // The setter ignores SwiftUI's dismissals: only the two buttons
            // (or a file open) retire the prompt. Otherwise a layout swap (iPhone
            // rotation) that tears down this alert's host would drop the prompt
            // unanswered, and the next background would delete the session.
            .alert("Start with an empty session?", isPresented: Binding(
                get: { engine.interruptedRestorePrompt },
                set: { _ in })) {
                Button("Start Empty", role: .destructive) { engine.startEmptyAfterInterruptedRestore() }
                Button("Try Again") { engine.retryInterruptedRestore() }
            } message: {
                Text("RayMol closed before your last session finished restoring. It may be too large to restore on this device. Start Empty discards the saved session.")
            }
            // The light gizmo (#622): early, so every overlay below (the side
            // column, the buttons, the readouts) draws above it. One site for
            // the four layouts, full screen included.
            .overlay { if engine.interactionMode == .lights { lightGizmoOverlay } }
            .overlay { if engine.objects.isEmpty && !showThemeStudio && !hasRestoreSnapshot { emptyStateView } }
            // Debug bullseye (PYMOL_BULLSEYE=1): draws the gizmo hit-test targets +
            // a cursor bullseye so click↔selection mismatches are visible on screen.
            .overlay {
                if PyMOLEngine.bullseyeEnabled && engine.interactionMode == .move {
                    GizmoBullseyeOverlay(gizmo: engine.gizmo,
                                         cursorNDC: engine.bullseyeCursorNDC,
                                         hovered: engine.hoveredHandle)
                }
            }
            // Cold-launch restore: cover the viewport with the last-scene snapshot
            // until the reloaded session has presented (see restoreAutosaveIfAvailable).
            // The engine clears it inside withAnimation, which drives this
            // transition. Deliberately NO `.animation(value:)` on the viewport
            // chain: that animated the viewport's own launch-time frame changes
            // too, so the snapshot grew in from a small top-left rect and lagged
            // the settling layout (#480). The snapshot is captured at the
            // viewport's aspect, so fill == fit in the normal case.
            .overlay {
                #if os(iOS)
                if let snap = engine.restoreSnapshot {
                    Image(uiImage: snap)
                        .resizable().scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped().allowsHitTesting(false)
                        .transition(.opacity)
                }
                #endif
            }
            // Box Select rubber band (#358) — see the macOS site for why this one
            // is SwiftUI and the Move gizmo is not.
            .overlay {
                if engine.interactionMode == .boxSelect {
                    BoxSelectRectOverlay(rect: engine.boxRect,
                                         accent: themeManager.active.accent.color,
                                         onClose: { engine.endBoxSelection() })
                }
            }
            // (The Move-mode gizmo is a 3D CGO object rendered in the Metal scene
            // by metal_move.py; no SwiftUI overlay is needed.)
            // (The floating viewport transport was removed: movie playback lives in
            // the Movie tab, and multi-state model stepping lives in the Object panel.)
            // Opt-in glanceable scene buttons (Scenes tab → "Show scene buttons
            // in viewport"). Sits above the transport when a timeline is present.
            .overlay(alignment: .bottomLeading) {
                bottomLeadingViewportChrome
                    .padding(.leading, 12)
                    // Sit clear ABOVE the floating transport (only present when a
                    // movie exists and we're NOT in timeline mode).
                    .padding(.bottom, 12)
                    // Its height, for the Lights float to keep clear (#623).
                    .reportsViewportChrome(\.bottomLeading, shown: bottomLeadingChromeShown)
            }
            // Camera control dock: a bottom-docked icon strip (one control open at
            // a time). Same component on iPhone / iPad. Drag down or tap the chip
            // to dismiss. Sits ABOVE the parked inspector tongue when there is one
            // (cameraDockBottomPad) so the pill can't overlap the icon row (#474).
            .overlay(alignment: .bottom) {
                if showCameraPanel && !engine.objects.isEmpty {
                    CameraDock(engine: engine, onClose: { withAnimation(.easeOut(duration: 0.22)) { showCameraPanel = false } })
                        .padding(.horizontal, 10)
                        .padding(.bottom, cameraDockBottomPad)
                        // Its height while open, for the Lights float (#623).
                        .reportsViewportChrome(\.dock)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .gesture(DragGesture().onEnded { v in
                            if v.translation.height > 40 {
                                withAnimation(.easeOut(duration: 0.22)) { showCameraPanel = false }
                            }
                        })
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Button { showGestureLegend = true } label: {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white.opacity(0.5))
                        .padding(12)
                }
                .accessibilityLabel("Gesture help")
                // Keep the help button clear of the floating transport (timeline mode
                // docks the panel elsewhere, so the viewport is clear then).
                .padding(.bottom, 0)
            }
            // Live hover readout (issue #359). iOS only ever populates this from a
            // trackpad / Apple Pencil hover (UIHoverGestureRecognizer never fires
            // for a finger), so pure-touch use never sees the chip. Pushed clear
            // of the floating top rail, which owns the same corner.
            .overlay(alignment: .topTrailing) {
                hoverReadoutOverlay.padding(.top, 44)
            }
            // The bottom chrome's heights (the camera button, an open dock),
            // which the Lights float keeps clear of.
            .onPreferenceChange(ViewportChromeHeightsKey.self) { heights in
                if heights != viewportChrome { viewportChrome = heights }
            }
            // Lights mode on iPad (#623): the floating orbit card in its corner
            // and the inspector at the top-trailing corner, after the gizmo
            // site so the cards sit above the gizmo. One site covers the iOS
            // layouts; the bar docks in the top stack above the viewport, and
            // the hover readout above never fills in Lights mode. Phones dock
            // the tools beside the viewport instead (the sheet, the side
            // panel), so this shows only for the float placement.
            .overlay {
                if engine.interactionMode == .lights && !iosFullScreen && lightsPlacement == .floating {
                    lightsFloatingTools
                }
            }
            // Test-only hook (PYMOL_UITEST=1): surface the live selection size
            // so XCUITest can assert tap-to-select / clear behavior. Invisible
            // and non-interactive; absent in normal runs.
            .overlay(alignment: .topLeading) {
                if ProcessInfo.processInfo.environment["PYMOL_UITEST"] == "1" {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: "\(engine.selectedResidueKeys.count)")
                            .accessibilityIdentifier("selectionCount")
                            .opacity(0.02)
                            .allowsHitTesting(false)
                        // The Lights state and a camera hash (#623's
                        // LightsGestureUITests); only in Lights mode.
                        if LightsUITestProbe.enabled && engine.interactionMode == .lights {
                            LightsUITestProbe(controller: engine.lightsController,
                                              view: { [weak engine = engine] in engine?.captureView() })
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay { busyOverlay }
            // iPhone chrome fade (#391): a viewport gesture edge or tap restarts
            // the idle clock; a camera / panel toggle, a structure loading or
            // VoiceOver turning off counts as interaction too; the task bumps the
            // fade clock at the idle deadline so the controls dim on time.
            .onReceive(NotificationCenter.default.publisher(for: .raymolViewportActivity)) { note in
                noteChromeInteraction(gestureActive: note.userInfo?["gestureActive"] as? Bool ?? false)
            }
            .onChange(of: showCameraPanel) { _, _ in noteChromeInteraction() }
            .onChange(of: objectsBinding.wrappedValue) { _, _ in noteChromeInteraction() }
            .onChange(of: engine.objects.count) { _, _ in noteChromeInteraction() }
            .onChange(of: voiceOverEnabled) { _, _ in noteChromeInteraction() }
            // A fresh viewport (an orientation change swaps layouts and rebuilds
            // the MTKView mid-gesture) or a return from the background can miss a
            // gesture's end edge: start shown with no gesture in progress.
            .onAppear { noteChromeInteraction(gestureActive: false) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                noteChromeInteraction(gestureActive: false)
            }
            .task(id: chromeLastInteraction) {
                // Re-checked after each sleep, so the dim lands even if a wake-up
                // comes early.
                while let deadline = PhoneChromeFade.nextChange(
                    now: ProcessInfo.processInfo.systemUptime, lastInteraction: chromeLastInteraction,
                    gestureActive: chromeGestureActive, pinned: phoneChromePinned) {
                    let wait = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    if Task.isCancelled { return }
                    chromeFadeNow = ProcessInfo.processInfo.systemUptime
                }
            }
    }

    // The floating transport. iPhone (compact): a rounded peek that expands in
    // place. iPad (regular): a full-width pinned bar. Floated above the home
    // indicator so it stays tappable on full-bleed layouts.
    private var transportOverlay: some View {
        let compact = hSize == .compact
        return TransportBar(
            compactPeek: compact && !transportExpanded,
            onToggleExpand: compact ? { withAnimation(.easeInOut(duration: 0.2)) { transportExpanded.toggle() } } : nil
        )
        .clipShape(RoundedRectangle(cornerRadius: compact ? 16 : 0))
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 16 : 0)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(compact ? 0.4 : 0), radius: 8, y: 2)
        .padding(.horizontal, compact ? 8 : 0)
        .padding(.bottom, compact ? 28 : 14)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    // Draggable splitter between viewport and panel. Drag toward the viewport
    // (up in portrait / left in landscape) grows the panel; committed on release.
    @ViewBuilder
    private func resizeDivider(landscape: Bool, total: CGFloat) -> some View {
        ZStack {
            dividerBarColor
            RoundedRectangle(cornerRadius: 2)
                .fill(dividerPillColor)
                .frame(width: landscape ? 4 : 44, height: landscape ? 44 : 4)
        }
        .frame(width: landscape ? 16 : nil, height: landscape ? nil : 20)
        .frame(maxWidth: landscape ? nil : .infinity, maxHeight: landscape ? .infinity : nil)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .updating($dividerDragging) { _, state, _ in
                    state = true
                }
                .onChanged { v in
                    // Freeze the Metal drawable for the duration of the drag so the
                    // renderer doesn't reallocate all offscreen targets every frame
                    // (the choppy/OOM cause). The panel + viewport frame still
                    // resize live (cheap SwiftUI); the viewport content just scales
                    // until release, when one reshape snaps it crisp.
                    engine.suppressDrawableResize = true
                    dividerFroze = true
                    let d = landscape ? -v.translation.width : -v.translation.height
                    // Bottom panel can grow to near-full (0.92) so content like AI
                    // Chat can use all the space; the iPad side column stays ≤0.45.
                    panelFrac = min(max(committedFrac + d / total, 0.12), landscape ? 0.45 : 0.92)
                }
                .onEnded { _ in
                    committedFrac = panelFrac
                    if engine.expandedDetail == nil {
                        collapsedFrac = panelFrac
                        // Only the user's own size is remembered across launches —
                        // never the temporary auto-grow an expanded detail forces
                        // (#332), which is why this rides the same guard.
                        storedPanelFrac = Double(panelFrac)
                    }
                    // Resume live drawable sizing → exactly one reshape at the final size.
                    engine.suppressDrawableResize = false
                    dividerFroze = false
                }
        )
        // A cancelled drag never reaches onEnded; the gesture state's reset does.
        .onChange(of: dividerDragging) { dragging in
            if !dragging { releaseDividerFreeze() }
        }
        // A rotation can remove the divider (and its onChange) mid-drag, so
        // release on the way out too, as the macOS inspector seam does.
        .onDisappear { releaseDividerFreeze() }
    }

    // End a divider drag that onEnded did not: release the drawable freeze it
    // set and snap the panel back to its last committed size (#724).
    private func releaseDividerFreeze() {
        guard dividerFroze else { return }
        dividerFroze = false
        engine.suppressDrawableResize = false
        if panelFrac != committedFrac { panelFrac = committedFrac }
    }

    // MARK: Gesture legend / first-run coaching

    private struct GestureHint: Identifiable {
        let id = UUID(); let icon: String; let title: String; let detail: String
    }
    private var gestureHints: [GestureHint] { [
        .init(icon: "hand.draw", title: "Rotate", detail: "Drag · one finger"),
        .init(icon: "hand.point.up.left", title: "Pan", detail: "Drag · two fingers"),
        .init(icon: "arrow.up.left.and.arrow.down.right.circle", title: "Zoom", detail: "Pinch"),
        .init(icon: "arrow.clockwise", title: "Roll", detail: "Twist · two fingers"),
        .init(icon: "scissors", title: "Clip / slab", detail: "Drag · three fingers"),
        .init(icon: "hand.tap", title: "Select atom", detail: "Tap"),
        .init(icon: "hand.point.up.braille", title: "Menu", detail: "Long-press"),
    ] }

    private var gestureLegendCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Touch gestures").font(.headline)
            ForEach(gestureHints) { h in
                HStack(spacing: 10) {
                    Image(systemName: h.icon)
                        .frame(width: 24).foregroundStyle(.tint)
                    Text(h.title).fontWeight(.medium)
                        .frame(width: 78, alignment: .leading)
                    Text(h.detail).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .font(.subheadline)
            }
        }
    }

    private var gestureCoachOverlay: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
                .onTapGesture { gestureCoachSeen = true }
            VStack(spacing: 18) {
                gestureLegendCard
                Button("Got it") { gestureCoachSeen = true }
                    .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .frame(maxWidth: 440)
            .padding()
        }
    }

    // First-run / empty state: a black viewport gives no guidance, so overlay a
    // centered call-to-action when nothing is loaded. (ContentUnavailableView is
    // iOS 17+; this is a hand-rolled equivalent for the iOS 16 target.)
    private var emptyStateView: some View {
        emptyStateContent(
            title: "No structure loaded",
            onOpen: { showFileImporter = true },
            onFetch: { fetchID = ""; showFetch = true }
        )
    }


    private func iosFetch() {
        let id = fetchID.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "'", with: "")
        guard !id.isEmpty else { return }
        engine.fetchStructure(id: id)
    }

    // Open a molecule/session from Files. PyMOL load infers the format from the
    // extension; common molecular types are listed (plus .data so anything is
    // selectable). The picked file is security-scoped, so copy it to a temp path
    // (no spaces) and load via runCommand (which also runs the surface-clip
    // auto-widen and .pse view handling).
    @State private var showFileImporter = false

    private var iosImportTypes: [UTType] {
        let exts = ["pdb", "ent", "cif", "mmcif", "mcif", "sdf", "mol", "mol2",
                    "xyz", "pdbqt", "pqr", "mae", "pse", "ccp4", "mrc", "map",
                    "dx", "mtz", "fasta", "pir"]
        return exts.compactMap { UTType(filenameExtension: $0) } + [.data]
    }

    private func iosHandleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.isEmpty ? "pdb" : url.pathExtension
        let safe = FileManager.default.temporaryDirectory
            .appendingPathComponent("import_\(UUID().uuidString.prefix(8)).\(ext)")
        try? FileManager.default.removeItem(at: safe)
        guard (try? FileManager.default.copyItem(at: url, to: safe)) != nil else { return }
        let raw = url.deletingPathExtension().lastPathComponent
        var name = String(raw.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        if name.isEmpty { name = "mol" }
        engine.loadStructure(path: safe.path, name: name)
        // Track an opened .pse as the current document, so the Analysis Notes
        // store rebinds and surfaces the notes embedded in THAT session; a
        // non-.pse structure clears it. Without this the panel keeps the
        // previous note and stages it back over the opened session's payload.
        // Published after loadStructure, like macOpenFile / loadOpenedFile.
        engine.currentSessionURL = (ext.lowercased() == "pse") ? url : nil
    }

    // iPad export/share menu (the macOS Export menu lives in the window toolbar;
    // iPadOSLayout has its own NavigationStack toolbar). Renders the Metal frame
    // to a temp PNG/PSE via the shared engine, then copies to the pasteboard or
    // hands off to the system share sheet (Save to Files / Mail / AirDrop / …).
    // Primary entry into Timeline (movie studio) mode on iOS/iPadOS. Persistent
    // top-bar toggle, tinted when active; works before any movie exists.
    // Active when the timeline is showing: iPhone = the Movie tab is selected
    // (the tab bar navigates); iPad/desktop = the docked timelineMode is on.
    private var timelineToggleActive: Bool {
        hSize == .compact ? (selectedTab == 2) : engine.timelineMode
    }

    private var iosTimelineToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            // iPhone only: jumps to the Movie tab. On iPad the timeline lives in the
            // inspector's Movie tab (its Expand button opens the landscape dock), so
            // there is no top-bar clapperboard — the top-right is Console/Sequence/Export.
            if hSize == .compact {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedTab = (selectedTab == 2) ? 1 : 2   // Movie tab hosts the timeline
                    }
                } label: {
                    Image(systemName: timelineToggleActive ? "clapperboard.fill" : "clapperboard")
                }
                .accessibilityLabel("Movie timeline")
                .tint(timelineToggleActive ? TimelineTheme.accent : nil)
            }
        }
    }

    // The Export menu's items — surfaced by iosToolPills() (Export button).
    @ViewBuilder private var exportMenuContent: some View {
        Menu {
            Button("Current View Size") { iosShareImage(scale: 1) }
            Button("2× View") { iosShareImage(scale: 2) }
            // 4K is memory-heavy (esp. ray-traced); skip it on iPhone where the
            // smaller RAM budget makes the export likely to be jettisoned.
            if hSize != .compact {
                Button("4K · 3840 × 2160") { iosShareImage(size: CGSize(width: 3840, height: 2160)) }
            }
        } label: {
            Label("Share Image", systemImage: "photo")
        }
        Button { iosCopyImage() } label: {
            Label("Copy Image", systemImage: "doc.on.clipboard")
        }
        // Export the authored movie; stays tappable even with no movie so it can
        // explain what's missing rather than silently doing nothing.
        Button {
            if engine.playback.frameCount <= 1 { showNoMovieAlert = true }
            else { showExportSheet = true }
        } label: {
            Label("Export Movie…", systemImage: "film")
        }
        #if os(iOS)
        if #available(iOS 16.4, *) {
            Menu { renderOptionToggles } label: {
                Label("Render Options", systemImage: "slider.horizontal.3")
            }
            .menuActionDismissBehavior(.disabled)
        } else {
            renderOptionToggles
        }
        #else
        renderOptionToggles
        #endif
        Divider()
        Menu {
            Button("PDB (.pdb)") { beginSaveStructure(ext: "pdb") }
            Button("mmCIF (.cif)") { beginSaveStructure(ext: "cif") }
            Button("SDF (.sdf)") { beginSaveStructure(ext: "sdf") }
            Button("MOL (.mol)") { beginSaveStructure(ext: "mol") }
            Button("MOL2 (.mol2)") { beginSaveStructure(ext: "mol2") }
            Button("XYZ (.xyz)") { beginSaveStructure(ext: "xyz") }
            Button("PQR (.pqr)") { beginSaveStructure(ext: "pqr") }
            Divider()
            Button("VRML (.wrl)") { beginSaveStructure(ext: "wrl") }
            Button("POV-Ray (.pov)") { beginSaveStructure(ext: "pov") }
        } label: {
            Label("Share Structure", systemImage: "atom")
        }
        Button { iosShareSession() } label: {
            Label("Share Session (.pse)", systemImage: "doc.text")
        }
    }

    // Write the chosen objects (everything by default) to a structure/3D file in
    // the requested format and hand it to the share sheet. cmd.save infers the
    // format from the extension.
    private func iosShareStructure(ext: String, choice: SaveStructureChoice) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RayMol_structure.\(ext)")
        try? FileManager.default.removeItem(at: url)
        guard let code = SaveStructureSelection.saveCommand(path: url.path, choice: choice) else { return }
        engine.runPython(code)
        if FileManager.default.fileExists(atPath: url.path) { presentShareSheet(url) }
    }

    // MARK: iPad export helpers

    private func iosExportWH(scale: CGFloat) -> (Int, Int) {
        var s = engine.viewportPixelSize
        if s.width < 1 || s.height < 1 { s = CGSize(width: 1600, height: 1200) }
        return (Int((s.width * scale).rounded()), Int((s.height * scale).rounded()))
    }

    // Renders the export PNG through runHeavy so the "Calculating…" overlay shows
    // during the (slow, ray-traced) render, then delivers the file URL on the
    // main thread via `done` (nil if it didn't write).
    private func iosRenderPNG(width: Int, height: Int, done: @escaping (URL?) -> Void) {
        guard width > 0, height > 0 else { done(nil); return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RayMol.png")
        try? FileManager.default.removeItem(at: url)
        engine.runHeavy("Rendering image…") {
            // Both opaque and transparent go through the METAL offscreen path (same
            // as macOS renderExportPNG): it honors ray_opaque_background (transparent
            // => the post chain rewrites alpha from coverage) and runs the full post
            // chain — including depth-of-field. The old transparent branch used the
            // CPU ray-tracer, which is slow and drops every Metal post-effect (DOF,
            // outline, tone-map). rtFlag still selects hardware-RT AO/shadows.
            engine.runCommand(BackgroundOpacity.command(transparent: exportTransparent))
            engine.renderHiResPNG(url.path, width: width, height: height,
                                  rayTraced: exportRayTraced ? 1 : 0)
            done(FileManager.default.fileExists(atPath: url.path) ? url : nil)
        }
    }

    private func iosShareImage(scale: CGFloat) {
        let (w, h) = iosExportWH(scale: scale)
        iosRenderPNG(width: w, height: h) { url in if let url { presentShareSheet(url) } }
    }

    private func iosShareImage(size: CGSize) {
        iosRenderPNG(width: Int(size.width), height: Int(size.height)) { url in
            if let url { presentShareSheet(url) }
        }
    }

    private func iosCopyImage() {
        let (w, h) = iosExportWH(scale: 2)
        iosRenderPNG(width: w, height: h) { url in
            if let url, let img = UIImage(contentsOfFile: url.path) {
                UIPasteboard.general.image = img
            }
        }
    }

    private func iosShareSession() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RayMol.pse")
        notes.flush()
        engine.runPython("from pymol import cmd as _c; _c.save(r'''\(url.path)''')")
        if FileManager.default.fileExists(atPath: url.path) {
            presentShareSheet(url)
        }
    }

    // Dedicated Save: write the session .pse to a temp file, then present the
    // system document picker in export mode so the user can save it into Files /
    // iCloud. Distinct from Share (which routes through the activity sheet).
    private func iosSaveSession() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RayMol.pse")
        try? FileManager.default.removeItem(at: url)
        notes.flush()
        engine.runPython("from pymol import cmd as _c\n_c.save(r'''\(url.path)''')")
        guard FileManager.default.fileExists(atPath: url.path),
              let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.keyWindow?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        if let pop = picker.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY,
                                    width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        top.present(picker, animated: true)
    }

    // Present a UIActivityViewController from the top-most VC, anchored centered
    // (iPad requires a popover source or it throws). Avoids hosting the activity
    // controller inside a SwiftUI .sheet (which crashes without a source view).
    private func presentShareSheet(_ url: URL) {
        presentShareSheet([url])
    }

    private func presentShareSheet(_ urls: [URL]) {
        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.keyWindow?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let av = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let pop = av.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY,
                                    width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        top.present(av, animated: true)
    }
    #endif

    // The expanded-timeline dock's Expand button is disabled only in iPad portrait
    // (a landscape-only, iOS concept); always enabled on macOS. Declared outside the
    // iOS #if so the shared inspectorSwitcher can read it on both platforms.
    private var expandDockDisabled: Bool {
        #if os(iOS)
        return isPadPortrait
        #else
        return false
        #endif
    }

    // MARK: Regular-layout inspector switcher (iPad + macOS)
    //
    // The desktop/iPad right inspector mirrors the iPhone bottom tabs as a
    // segmented switcher: Objects · Scenes · Movie · Notes · Display. (Console is the
    // left terminal; Settings → the Display render card.) Each segment swaps in
    // an existing shared view — nothing is rebuilt. Works by touch (iPad) and
    // pointer (macOS); macOS menubar items are additive accelerators.
    @ViewBuilder
    private func inspectorSwitcher(hugContent: Bool = false) -> some View {
        VStack(spacing: 0) {
            #if os(iOS)
            // LANDSCAPE only: RayMol heads the right inspector panel, with Open/Save/
            // Export aligned on the same row (nav bar is hidden, so this is their
            // home — iPhone AND iPad). In portrait the title lives in the top band.
            if !interfacePortrait {
                HStack {
                    Text("RayMol")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(themeManager.active.panelText.color)
                    Spacer(minLength: 0)
                    iosToolPills()
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            #endif
            Picker("", selection: $inspectorTab) {
                ForEach(InspectorTab.allCases) { tab in
                    #if os(iOS)
                    if hSize == .compact {
                        Image(systemName: tab.systemImage)
                            .accessibilityLabel(tab.rawValue)
                            .tag(tab)
                    } else {
                        Label(tab.rawValue, systemImage: tab.systemImage).tag(tab)
                    }
                    #else
                    Label(tab.rawValue, systemImage: tab.systemImage).tag(tab)
                    #endif
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
            HStack(spacing: 8) {
                Text(inspectorTab.blurb)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                // Clear selection + selection mode — here (shared chrome) so both
                // are reachable from every tab.
                ClearSelectionButton()
                SelectionModeMenu()
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            Divider()
            // Model playback (Object-panel controls) is for inspecting an ensemble;
            // entering the Movie tab means authoring, so stop any inspection playback.
            switch inspectorTab {
            case .objects:
                ObjectPanel()
            case .scenes:
                ScenesPane(showViewportButtons: $showSceneButtons,
                           onOpenMovie: { inspectorTab = .movie })
            case .movie:
                // The right-panel timeline mimics the iPhone Movie tab; its Expand
                // button toggles the full-width bottom dock (engine.timelineMode) —
                // landscape-only, so it's disabled in iPad portrait (isPadPortrait).
                // forceCompact → the narrow iPhone-style layout that fits the column.
                let movie = TimelinePanel(showsDone: false,
                              onExpand: { withAnimation(.easeInOut(duration: 0.2)) { engine.timelineMode.toggle() } },
                              forceCompact: true,
                              expandDisabled: expandDockDisabled)
                if hugContent {
                    // Portrait bottom dock: hug intrinsic height + report it so the
                    // panel wraps tightly (matches the iPhone Movie tab spacing).
                    movie
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .top)
                        .reportPaneHeight(2)
                        .background(TimelineTheme.bar)
                } else {
                    // Landscape side column: fill the column height (top-aligned) so
                    // the area below the compact panel isn't transparent (desktop
                    // showing through) — the panel otherwise hugs its content.
                    movie
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .background(TimelineTheme.bar)
                }
            case .notes:
                NotesInspectorView()
            case .display:
                // The SCENE render card (bg/lighting/effects/ray); its
                // "All settings…" opens the shared searchable SettingsSheet. Theme
                // Studio lives here too (moved off the toolbar → matches iOS, where
                // Themes is under Settings).
                ScrollView {
                    VStack(spacing: 14) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { showThemeStudio = true }
                        } label: {
                            Label("Theme Studio…", systemImage: "paintpalette")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        #if os(iOS)
                        // Reset / escape-hatch actions, re-homed here from the old
                        // iPhone Settings tab (recenter, reset effects, clear session).
                        // iOS-only: macOS reaches these from its menu bar, and
                        // showClearSessionConfirm is an iOS-only @State.
                        Menu {
                            Button { engine.runCommand("reset") } label: {
                                Label("Reset view", systemImage: "arrow.counterclockwise")
                            }
                            Button { engine.resetEffects() } label: {
                                Label("Reset effects", systemImage: "circle.lefthalf.filled")
                            }
                            Divider()
                            Button(role: .destructive) { showClearSessionConfirm = true } label: {
                                Label("Clear session…", systemImage: "trash")
                            }
                        } label: {
                            Label("Reset…", systemImage: "arrow.counterclockwise.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        #endif
                        SceneCard()
                        // Version footer. The only place a TestFlight tester can
                        // see WHICH beta they are on: betas share their marketing
                        // version with the release they were cut from (App Store
                        // Connect rejects a "-betaN" suffix in the version), so
                        // "1.9.1" alone is ambiguous and "1.9.1-beta27" is not.
                        AppVersionFooter()
                    }
                    .padding(12)
                }
            }
        }
        // Shared panel background so every tab (Objects / Scenes / Movie / Display)
        // matches. ObjectPanel/TimelinePanel paint their own opaque background on
        // top; the Scenes/Display ScrollViews are transparent, so without this they
        // fell through to the window's default chrome (a mismatched dark gray).
        .background(themeManager.active.panelBackground.color)
        // Auto-stop model/movie playback when entering the Movie tab or expanding
        // the timeline dock (you're authoring now, not inspecting the ensemble).
        .onChange(of: inspectorTab) { tab in
            if tab == .movie { engine.pause(); engine.stopAllObjectStates(releasing: true) }
        }
        .onChange(of: engine.timelineMode) { on in
            if on { engine.pause(); engine.stopAllObjectStates(releasing: true) }
        }
    }

    // MARK: - Toolbar

    // Always-available Open/Fetch (the empty-state CTA disappears once a
    // structure is loaded, so this keeps file-open reachable at all times).
    // macOS-only: references the NSOpenPanel/fetch-alert helpers, which don't
    // exist on iOS (iOS uses iosToolPills() + .fileImporter).
    #if os(macOS)
    private var macOpenToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Menu {
                Button {
                    macOpenFile()
                } label: { Label("Open File…", systemImage: "folder") }
                .keyboardShortcut(AppShortcuts.openFile)
                Button {
                    macFetchID = ""; showMacFetch = true
                } label: { Label("Fetch from PDB…", systemImage: "arrow.down.circle") }
            } label: {
                Label("Open", systemImage: "folder")
            }
            .help("Open a structure file or fetch from the PDB")
        }
    }
    #endif

    // (Removed: macMovieToolbar. Timeline/movie mode is entered from the Movie
    // menu / ⌥⌘M. The toolbar button rendered as an unlabeled circle and toggled
    // movie mode unexpectedly, so it was removed.)

    /// The active exclusive interaction mode, if any. Drives each platform's Tools
    /// control so the active mode stays legible without opening the menu — the
    /// affordance the separate toggle buttons/pills used to provide.
    /// At most one can be active: the engine's setters clear the others.
    ///
    /// Two icons because the platforms already disagreed and consolidating is not a
    /// licence to restyle: the Mac toolbar used filled variants and a `flask` for
    /// Design, the iOS rail used outline variants and `wand.and.stars`.
    private var activeInteractionTool: (name: String, macIcon: String, railIcon: String)? {
        if engine.interactionMode == .move { return ("Move", "move.3d", "move.3d") }
        if engine.measureMode != nil { return ("Measure", "ruler.fill", "ruler") }
        if engine.interactionMode == .lights { return ("Lights", "lightbulb.fill", "lightbulb") }
        #if RAYMOL_MPNN
        if engine.designMode { return ("Design", "flask.fill", "wand.and.stars") }
        #endif
        if engine.predictMode { return ("Predict", "atom", "atom") }
        #if os(macOS)
        if engine.binderDesignMode {
            // The TOOL's name. The generated chain is still a "designed backbone"
            // everywhere it is described -- see BinderDesignBar's header.
            return ("Binder Design", "wand.and.stars", "wand.and.stars")
        }
        #endif
        return nil
    }

    /// The Move / Measure / Lights / Design / Predict menu items, shared by the macOS toolbar menu and
    /// the iOS rail menu so the two cannot drift. Each item toggles — choosing the
    /// active mode leaves it, which is what the standalone buttons/pills did — and
    /// marks itself with a `checkmark` Label when active, matching SelectionModeMenu.
    ///
    /// `isDesignLocked` sits on the ITEMS, not the enclosing menu, so the menu still
    /// opens mid-inference and shows which mode is active.
    @ViewBuilder
    private var interactionToolItems: some View {
        // Every row carries its AppShortcuts binding (#360), which is what makes
        // the shortcut render right-aligned in the row — the menu doubles as the
        // shortcut cheat sheet. On macOS the real menu-bar command with the SAME
        // constant is what fires reliably (see PyMOLApp.macCommands); on iPadOS
        // the row registration is the live one and surfaces in the ⌘-hold HUD.
        Button {
            engine.setInteractionMode(engine.interactionMode == .move ? .viewing : .move)
        } label: {
            if engine.interactionMode == .move {
                Label("Move", systemImage: "checkmark")
            } else {
                Text("Move")
            }
        }
        .disabled(isDesignLocked)
        .keyboardShortcut(AppShortcuts.moveTool)

        // (Box Select is deliberately absent: its control is the lasso toggle in
        // the Selections panel header, which both enters the mode and shows that
        // it is on. A second entry point here would be a second thing to find.)
        Button {
            engine.setMeasureMode(engine.measureMode == nil ? .distance : nil)
        } label: {
            if engine.measureMode != nil {
                Label("Measure", systemImage: "checkmark")
            } else {
                Text("Measure")
            }
        }
        .disabled(isDesignLocked)
        .keyboardShortcut(AppShortcuts.measureTool)

        // Lights (#619): raises the Lights bar. ⌃L since #873 (PyMOL's CTRL-L
        // ligand zoom moved to CTRL-G).
        Button {
            engine.setInteractionMode(engine.interactionMode == .lights ? .viewing : .lights)
        } label: {
            if engine.interactionMode == .lights {
                Label("Lights", systemImage: "checkmark")
            } else {
                Text("Lights")
            }
        }
        .disabled(isDesignLocked)
        .keyboardShortcut(AppShortcuts.lightsTool)

        #if RAYMOL_MPNN
        // Also gated on DesignAvailability: Design needs a minimum iOS version, and
        // the rail hid the pill outright when unsupported rather than showing a dead
        // control. Keep that — an item you can never enable is worse in a menu.
        if DesignAvailability.isSupported {
            Button {
                engine.setDesignMode(!engine.designMode)
            } label: {
                if engine.designMode {
                    Label("Design", systemImage: "checkmark")
                } else {
                    Text("Design")
                }
            }
            .disabled(isDesignLocked)
            .keyboardShortcut(AppShortcuts.designTool)
        }
        #endif
        // Gated on PredictAvailability for the same reason Design is gated on
        // DesignAvailability: on iOS the tool needs 18+ and cannot run in the Simulator
        // at all, and an item you can never enable is worse in a menu than no item.
        // Always true on macOS.
        if PredictAvailability.isSupported {
            Button {
                engine.setPredictMode(!engine.predictMode)
            } label: {
                if engine.predictMode {
                    Label("Predict", systemImage: "checkmark")
                } else {
                    Text("Predict")
                }
            }
            .disabled(isDesignLocked)
            .keyboardShortcut(AppShortcuts.predictTool)
        }
        #if os(macOS)
        // Backbone design (#342). macOS only, because RFD3Kit is: one design against a
        // full-length target peaks near half a 36 GiB Mac.
        //
        // A toggling MODE with a docked bar, exactly like every item above -- it takes a
        // selection plus options and a Run button, which is the shape Predict already has.
        // Experimental — shown only when RAYMOL_EXPERIMENTAL_BINDER_DESIGN is set.
        if AppShortcuts.binderDesignTool.isAvailable {
        Button {
            engine.setBinderDesignMode(!engine.binderDesignMode)
        } label: {
            if engine.binderDesignMode {
                Label("Binder Design", systemImage: "checkmark")
            } else {
                Text("Binder Design")
            }
        }
        .disabled(isDesignLocked)
        // The same constant the Binder Design menu command registers (#360). This row
        // is where the ⌃B hint the user READS comes from -- every other tool here
        // carried one and this did not, so it was the only item in the picker with no
        // shortcut shown beside it.
        .keyboardShortcut(AppShortcuts.binderDesignTool)
        }
        #endif
    }

    /// Tooltip for the Tools menu. Names only the tools this build actually has —
    /// Design is absent from non-MPNN builds, and Predict from an iOS device that
    /// PredictAvailability rules out, so neither may be advertised there. Built by
    /// appending rather than as fixed strings so the two conditions compose; the
    /// hardcoded variants this replaced could not express "MPNN but no Predict".
    private var toolsMenuHelp: String {
        // Shortcut hints come from the same AppShortcuts constants the rows
        // register (#360), so the tooltip cannot drift from the menu.
        var parts = ["Move objects (\(AppShortcuts.hint(AppShortcuts.moveTool)))",
                     "Measure distances (\(AppShortcuts.hint(AppShortcuts.measureTool)))",
                     "Light the scene (\(AppShortcuts.hint(AppShortcuts.lightsTool)))"]
        #if RAYMOL_MPNN
        if DesignAvailability.isSupported {
            parts.append("Design with MPNN (\(AppShortcuts.hint(AppShortcuts.designTool)))")
        }
        #endif
        if PredictAvailability.isSupported {
            parts.append("Predict structures (\(AppShortcuts.hint(AppShortcuts.predictTool)))")
        }
        #if os(macOS)
        if PyMOLEngine.binderDesignExperimentalEnabled {
            parts.append("Binder Design (\(AppShortcuts.hint(AppShortcuts.binderDesignTool)))")
        }
        #endif
        let tools = parts.joined(separator: " · ")
        guard let active = activeInteractionTool else { return "Tools: \(tools)" }
        return "\(active.name) mode is active — Tools: \(tools)"
    }

    // (Removed: macToolsMenu + toolsPill — the toolbar's Tools cluster from #304/#323.
    // #325 moved Tools into the pane rail so Console · Seq · Tools read as one button
    // group on macOS just as they do on iPhone/iPad; railToolsMenu is the single
    // implementation now, and it inherited this control's toolsMenuHelp tooltip.
    // ⌃M / ⌃D still toggle Move / Design from the Mouse and Design menus.)

    // Timeline (movie studio) mode is entered from the Movie menu (⌥⌘M) and the
    // docked transport — there is no toolbar button for it (removed: its icon read
    // as an empty slot in the trailing cluster).

    // (Removed: panelToggles — the Console / Sequence / Inspector toolbar toggles,
    // and seqGlyph, the lettered "Seq" icon that existed only for the middle one.
    // #325 converged all three onto the iOS affordances: Console + Seq are rail
    // pills (topPaneRail), the Inspector is an edge tongue (panelTongue). The rail
    // is always on screen — floating over the viewport when every pane is closed —
    // so nothing became unreachable.)

    // MARK: - Export menu (macOS)

    #if os(macOS)
    private var exportMenu: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Menu {
                    Button("Current View Size") { saveImage(size: exportSize(scale: 1)) }
                    Button("2× View") { saveImage(size: exportSize(scale: 2)) }
                    Button("4K · 3840 × 2160") {
                        saveImage(size: CGSize(width: 3840, height: 2160))
                    }
                    Divider()
                    Button("Custom…") { showCustomSizeSheet = true }
                } label: {
                    Label("Save Image", systemImage: "photo")
                }
                // ⌘C lives on the File-menu command (raymolCopyImage) so the
                // shortcut fires reliably; this toolbar button is for discoverability.
                Button {
                    copyImageToClipboard()
                } label: {
                    Label("Copy Image to Clipboard", systemImage: "doc.on.clipboard")
                }
                // Render options in a submenu whose toggles DON'T dismiss the
                // menu (flip both before exporting). dismiss-disabled is iOS-only.
                #if os(iOS)
                if #available(iOS 16.4, *) {
                    Menu {
                        renderOptionToggles
                    } label: {
                        Label("Render Options", systemImage: "slider.horizontal.3")
                    }
                    .menuActionDismissBehavior(.disabled)
                } else {
                    renderOptionToggles
                }
                #else
                renderOptionToggles
                #endif

                Divider()

                // Per-format structure submenu (mirrors the mobile export menu).
                Menu {
                    Button("PDB (.pdb)") { beginSaveStructure(ext: "pdb") }
                    Button("mmCIF (.cif)") { beginSaveStructure(ext: "cif") }
                    Button("SDF (.sdf)") { beginSaveStructure(ext: "sdf") }
                    Button("MOL (.mol)") { beginSaveStructure(ext: "mol") }
                    Button("MOL2 (.mol2)") { beginSaveStructure(ext: "mol2") }
                    Button("XYZ (.xyz)") { beginSaveStructure(ext: "xyz") }
                    Button("PQR (.pqr)") { beginSaveStructure(ext: "pqr") }
                    Divider()
                    Button("VRML (.wrl)") { beginSaveStructure(ext: "wrl") }
                    Button("POV-Ray (.pov)") { beginSaveStructure(ext: "pov") }
                } label: {
                    Label("Save Structure", systemImage: "atom")
                }
                Button {
                    saveSession()
                } label: {
                    Label("Save Session (.pse)…", systemImage: "doc.text")
                }
                Menu {
                    Button("Image…") { shareImage() }
                    Button("Session…") { shareSession() }
                } label: {
                    Label("Share", systemImage: "paperplane")
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Save / share an image or session")
        }
    }

    private var customSizeSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Custom Image Size").font(.headline)
            HStack(spacing: 8) {
                Text("Width")
                TextField("Width", text: $customWidth).frame(width: 70)
                Text("×").foregroundStyle(.secondary)
                Text("Height")
                TextField("Height", text: $customHeight).frame(width: 70)
                Text("px").foregroundStyle(.secondary)
            }
            Toggle("Ray-traced (AO + shadows)", isOn: $exportRayTraced)
            HStack {
                Spacer()
                Button("Cancel") { showCustomSizeSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save…") {
                    let w = Int(customWidth) ?? 0, h = Int(customHeight) ?? 0
                    showCustomSizeSheet = false
                    guard w > 0, h > 0 else { return }
                    // Defer past the sheet dismissal before opening the modal save panel.
                    DispatchQueue.main.async {
                        saveImage(size: CGSize(width: w, height: h))
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    // Current viewport size in backing pixels × scale (falls back to 1600×1200
    // before the first frame establishes a drawable size).
    private func exportSize(scale: CGFloat) -> CGSize {
        var s = engine.viewportPixelSize
        if s.width < 1 || s.height < 1 { s = CGSize(width: 1600, height: 1200) }
        return CGSize(width: s.width * scale, height: s.height * scale)
    }

    private var rtFlag: Int { exportRayTraced ? 1 : 0 }

    // Render a PNG to `path` via the Metal fast path. `ray_opaque_background`
    // selects an opaque vs transparent background: when transparent, the
    // offscreen post chain rewrites alpha from depth (background → cut out), so a
    // straight-alpha PNG is produced without falling back to the slow CPU
    // ray-tracer. `rtFlag` still selects hardware-RT AO/shadows for the export.
    // Renders through runHeavy so the "Calculating…" overlay shows; `done` runs
    // on the main thread once written.
    private func renderExportPNG(_ path: String, _ w: Int, _ h: Int,
                                 done: @escaping () -> Void = {}) {
        engine.runHeavy("Rendering image…") {
            engine.runCommand(BackgroundOpacity.command(transparent: exportTransparent))
            engine.renderHiResPNG(path, width: w, height: h, rayTraced: rtFlag)
            done()
        }
    }

    private func saveImage(size: CGSize) {
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        guard w > 0, h > 0 else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "render.png"
        panel.canCreateDirectories = true
        panel.title = "Save Image (\(w) × \(h))"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        renderExportPNG(url.path, w, h)
    }

    private func copyImageToClipboard() {
        let size = exportSize(scale: 2)
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        let tmp = (NSTemporaryDirectory() as NSString).appendingPathComponent("pymol_clip.png")
        renderExportPNG(tmp, w, h) {
            guard let img = NSImage(contentsOfFile: tmp) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([img])
        }
    }

    // ⌘S: overwrite the currently-open .pse with no panel. Falls back to Save As
    // when no document is tracked (never-saved session, or a non-.pse was opened).
    private func saveSession() {
        if let url = engine.currentSessionURL {
            notes.sessionDidSave(to: url)
            engine.saveSession(to: url)
        } else {
            saveSessionAs()
        }
    }

    // ⇧⌘S: always show the Save panel, prefilled from the tracked document when
    // there is one, then save to the chosen URL and make it the open document.
    private func saveSessionAs() {
        let panel = NSSavePanel()
        if let pse = UTType(filenameExtension: "pse") { panel.allowedContentTypes = [pse] }
        if let current = engine.currentSessionURL {
            panel.directoryURL = current.deletingLastPathComponent()
            panel.nameFieldStringValue = current.lastPathComponent
        } else {
            panel.nameFieldStringValue = "session.pse"
        }
        panel.canCreateDirectories = true
        panel.title = "Save Session"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        notes.sessionDidSave(to: url)
        engine.saveSession(to: url)
    }

    // Save the chosen objects (everything by default) to a molecular or 3D file.
    // cmd.save infers the format from the extension; the user types the extension
    // (.pdb/.cif/.mol2/.sdf/.xyz/.mae/.pqr molecular, or .wrl/.pov 3D — glTF/COLLADA/STL
    // aren't available on this libxml-off / NO_OPENGL build).
    private func saveStructure(ext: String, choice: SaveStructureChoice) {
        let panel = NSSavePanel()
        if let t = UTType(filenameExtension: ext) { panel.allowedContentTypes = [t] }
        panel.allowsOtherFileTypes = true
        panel.nameFieldStringValue = "structure.\(ext)"
        panel.canCreateDirectories = true
        panel.title = "Save Structure (.\(ext))"
        guard panel.runModal() == .OK, let url = panel.url,
              let code = SaveStructureSelection.saveCommand(path: url.path, choice: choice)
        else { return }
        engine.runPython(code)
    }

    private func shareImage() {
        let size = exportSize(scale: 2)
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        let tmp = (NSTemporaryDirectory() as NSString).appendingPathComponent("pymol_share.png")
        renderExportPNG(tmp, w, h) { presentShare(forFileAt: tmp) }
    }

    private func shareSession() {
        let tmp = (NSTemporaryDirectory() as NSString).appendingPathComponent("pymol_share.pse")
        notes.flush()
        engine.runPython("from pymol import cmd as _c; _c.save(r'''\(tmp)''')")
        let sessionURL = URL(fileURLWithPath: tmp)
        presentShare(items: [sessionURL])
    }

    private func presentShare(forFileAt path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        presentShare(items: [URL(fileURLWithPath: path)])
    }

    private func presentShare(items: [URL]) {
        guard !items.isEmpty else { return }
        guard let window = NSApp.keyWindow, let anchor = window.contentView else { return }
        let picker = NSSharingServicePicker(items: items)
        picker.show(relativeTo: .zero, of: anchor, preferredEdge: .minY)
    }
    #endif

    // MARK: - Save Structure object picker (#220, shared)

    /// Entry point for every Save Structure / Share Structure menu item. Opens the
    /// object picker when there is a real choice to make; otherwise saves straight
    /// away, exactly as it always did.
    private func beginSaveStructure(ext: String) {
        guard SaveStructureSelection.supportsSelection(ext: ext),
              let candidates = SaveStructureCandidates.query(engine: engine),
              candidates.needsPicker
        else {
            performSaveStructure(ext: ext, choice: .everything)
            return
        }
        saveStructureRequest = SaveStructureRequest(ext: ext, candidates: candidates)
    }

    private func performSaveStructure(ext: String, choice: SaveStructureChoice) {
        #if os(macOS)
        saveStructure(ext: ext, choice: choice)
        #else
        iosShareStructure(ext: ext, choice: choice)
        #endif
    }

    // MARK: - Measurement overlay (shared)

    // A thin bar over the top of the viewport while measure mode is active:
    // pick the measurement type, see the live prompt/result, clear, or exit.
    // Pick-debug: a cyan crosshair + ring at the exact pixel of the last click,
    // overlaid on the viewport (same top-down coordinate space as the MTKView).
    // Lets a screenshot directly compare where the user clicked vs where the pink
    // selection square rendered. Only present when PYMOL_PICKDEBUG is set.
    @ViewBuilder
    private var debugClickMarker: some View {
        if PyMOLEngine.debugPickEnabled, let p = engine.debugClickPoint {
            ZStack {
                Circle().stroke(Color.cyan, lineWidth: 1.5).frame(width: 22, height: 22)
                Rectangle().fill(Color.cyan).frame(width: 1.5, height: 14)
                Rectangle().fill(Color.cyan).frame(width: 14, height: 1.5)
            }
            .position(p)
            .allowsHitTesting(false)
        }
    }

    private var measureOverlay: some View {
        HStack(spacing: 10) {
            Picker("", selection: Binding(
                get: { engine.measureMode ?? .distance },
                set: { engine.setMeasureMode($0) })) {
                Text("Distance").tag(MeasureKind.distance)
                Text("Angle").tag(MeasureKind.angle)
                Text("Dihedral").tag(MeasureKind.dihedral)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 240)
            Text(engine.measureStatus)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(themeManager.active.panelText.color)
                .lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            Button { engine.clearMeasurements() } label: {
                Image(systemName: "trash").foregroundColor(themeManager.active.panelText.color)
            }.buttonStyle(.plain).help("Delete all measurements")
            Button { engine.setMeasureMode(nil) } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(themeManager.active.panelText.color.opacity(0.6))
            }.buttonStyle(.plain).accessibilityLabel("Exit measure mode")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(themeManager.active.panelBackground.color)
        .tint(themeManager.active.accent.color)
    }

    // Move-mode overlay bar (mirrors measureOverlay): Move/Rotate tool toggle,
    // active-object dropdown, live readout, reset, exit.
    private var moveOverlay: some View {
        HStack(spacing: 10) {
            Image(systemName: "move.3d")
                .foregroundColor(themeManager.active.accent.color)
            Menu {
                let names = engine.objects.filter { !$0.isSelection }.map { $0.name }
                if names.isEmpty {
                    Text("No objects loaded")
                } else {
                    ForEach(names, id: \.self) { n in
                        Button {
                            engine.setActiveMoveObject(n)
                        } label: {
                            if engine.activeMoveObject == n {
                                Label(n, systemImage: "checkmark")
                            } else {
                                Text(n)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "scope")
                    Text(engine.activeMoveObject ?? "Tap an object")
                        .lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(themeManager.active.panelText.color)
            }

            // Adjust-frame controls: the toggle (macOS: also hold Shift) makes the
            // gizmo grey out and its controls re-anchor the frame (origin + tilt)
            // instead of moving the structure; reset snaps the frame back to the
            // automatic molecular center.
            Button { engine.adjustFrameToggle.toggle() } label: {
                Image(systemName: "gyroscope")
                    .foregroundColor(engine.adjustFrameActive
                        ? themeManager.active.accent.color
                        : themeManager.active.panelText.color)
            }
            .buttonStyle(.plain)
            .disabled(engine.activeMoveObject == nil)
            .help("Adjust the gizmo frame — drag to set its origin & tilt (or hold Shift). Moves the gizmo, not the structure.")

            Button { engine.resetGizmoFrame() } label: {
                Image(systemName: "arrow.counterclockwise")
                    .foregroundColor(themeManager.active.panelText.color)
            }
            .buttonStyle(.plain)
            .disabled(engine.activeMoveObject == nil)
            .help("Reset the gizmo frame to the automatic center")

            Spacer(minLength: 0)

            Button { engine.resetActiveMovePosition() } label: {
                Image(systemName: "arrow.uturn.backward")
                    .foregroundColor(themeManager.active.panelText.color)
            }
            .buttonStyle(.plain)
            .disabled(engine.activeMoveObject == nil)
            .help("Reset this object's position")

            Button { engine.setInteractionMode(.viewing) } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(themeManager.active.panelText.color.opacity(0.6))
            }.buttonStyle(.plain).accessibilityLabel("Exit move mode")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(themeManager.active.panelBackground.color)
        .tint(themeManager.active.accent.color)
    }

    // Lights-mode bar (#619): the chips (or, in phone portrait, on macOS and
    // on the iPad float, the light menu, #885, #889) and rig actions of LightsBar, styled like
    // the bars above. On macOS and the iPad float its Atmosphere button opens
    // the popover (#889).
    // Every placement (the macOS top overlay, the four iOS top stacks) names
    // only this property, so ContentView's type-checker load stays flat.
    // Done = leave the mode keeping the edits (Esc does the same).
    private var lightsBar: some View {
        LightsBar(controller: engine.lightsController,
                  style: lightsStyle,
                  onAtmosphere: lightsAtmosphereEntry,
                  atmospherePopover: LightsBarState.atmosphereOpensPopover(placement: lightsPlacement),
                  atmospherePopoverStartsOpen: lightsAtmosphereExpandOverride,
                  onFieldFocus: { lightsFieldFocused = $0 },
                  lightMenu: LightsBarState.showsLightMenu(placement: lightsPlacement),
                  onEditLight: lightsEditLightEntry,
                  onDone: { engine.setInteractionMode(.viewing) })
    }

    // The phone portrait light menu's "Edit light…" entry on the Lights bar
    // (#885): opens the bottom sheet at its expanded height, on the light's
    // rows (an earlier Atmosphere reveal is dropped). nil outside
    // `.bottomSheet` (where the bar shows the chips instead).
    private var lightsEditLightEntry: (() -> Void)? {
        guard LightsPortraitTools.showsMenu(placement: lightsPlacement) else { return nil }
        return {
            LightsPortraitTools.editLight(detent: &lightsSheetDetent, editorOpen: &lightsEditorOpen,
                                          revealRequest: &lightsAtmosphereRevealRequest,
                                          generation: &lightsEditorGeneration)
        }
    }

    // The phone's Atmosphere entry on the Lights bar (#795): haze and dust
    // are scene-wide, so the entry sits with the other rig-wide controls,
    // not in the selected light's header. It asks the phone sheet or side
    // panel to reveal its Atmosphere section (LightsSheet's
    // atmosphereRevealRequest), opening the portrait sheet first (#885). nil
    // on macOS and the iPad float, whose bar opens the Atmosphere popover
    // itself (#889).
    private var lightsAtmosphereEntry: (() -> Void)? {
        guard !LightsBarState.atmosphereOpensPopover(placement: lightsPlacement) else { return nil }
        let placement = lightsPlacement
        return {
            LightsPortraitTools.revealAtmosphere(placement: placement, editorOpen: &lightsEditorOpen,
                                                 revealRequest: &lightsAtmosphereRevealRequest)
        }
    }

    // The Lights tools' colours (the bar, the side column), from the theme.
    private var lightsStyle: LightsBarStyle {
        LightsBarStyle(accent: themeManager.active.accent.color,
                       text: themeManager.active.panelText.color,
                       background: themeManager.active.panelBackground.color)
    }

    #if os(macOS)
    // The Lights side column (#620, #621): the orbit view above the selected
    // light's inspector, placed by macLightsOverlay (iOS places the cards by
    // size class instead, #623). The inspector's Shadows hint reads the
    // scene's Shadows switch from the scene poll (~500 ms, also in Lights
    // mode) and its Turn On button sets it.
    private var lightsSideColumn: some View {
        LightsSideColumn(controller: engine.lightsController,
                         style: lightsStyle,
                         inspectorStartsCollapsed: lightsInspectorStartsCollapsed,
                         sceneShadowsOn: engine.sceneShadowsOn,
                         onEnableSceneShadows: { engine.enableSceneShadows() })
    }
    #endif

    // The in-scene light gizmo (#622): a Canvas over the viewport (never scene
    // geometry), with the selected light's Shadow chip. Placed on MetalViewport
    // by macViewport and viewportView, each naming only this property. The
    // chip's Shadows hint reads the scene poll's Shadows switch and its Turn On
    // sets it, as the inspector's do; grid_mode (the poll's) shows the gizmo
    // in the cell under the pointer (#697).
    // While the phone sheet snaps (#623) the viewport reshapes once at the
    // end with its drawable frozen meanwhile, so the gizmo fades out for that
    // snap and returns after the one reshape.
    private var lightGizmoOverlay: some View {
        LightGizmoOverlay(controller: engine.lightsController,
                          ui: engine.lightGizmoUI,
                          style: lightsStyle,
                          gridMode: engine.lightGizmoGridMode,
                          sceneShadowsOn: engine.sceneShadowsOn,
                          onEnableSceneShadows: { engine.enableSceneShadows() })
            .opacity(lightsSheetMoving ? 0 : 1)
    }

    // The inspector card starts collapsed to its header in the iPad float
    // (#623), so the default three_point knobs stay free (the DEBUG `expand`
    // token expands it); expanded on macOS. Phones show no card (the sheet
    // and the side panel show its header and rows). Seeded each time the
    // mode opens, never persisted.
    private var lightsInspectorStartsCollapsed: Bool {
        #if os(iOS)
        return lightsPlacement == .floating && !lightsInspectorExpandOverride
        #else
        return false
        #endif
    }

    // MARK: Phone light tools (#623)

    #if os(iOS)
    // The phone sheet's two heights for its room (the viewport plus the
    // sheet's slot under the Lights bar, the keyboard ignored), from the
    // measured header and rows (LightsSheetModel: the scene keeps 180 pt).
    private func lightsSheetHeights(room: CGSize) -> LightsSheetHeights {
        let content = LightsSheetModel.expandedContent(header: lightsSheetHeader, rows: lightsSheetRows,
                                                       bottomInset: windowBottomInset, width: room.width)
        return LightsSheetModel.layout(room: room.height, header: lightsSheetHeader,
                                       bottomInset: windowBottomInset, expandedContent: content)
    }

    // The two-height bottom sheet docked under the phone portrait viewport
    // while the full editor is open (#623, #885). Its edits go through the
    // controller's typed API (no Python per tick); a grabber drag moves it
    // over the viewport without resizing it, and the release snaps once with
    // the drawable frozen (setLightsSheetMoving).
    private func lightsSheet(room: CGSize) -> some View {
        LightsSheet(controller: engine.lightsController, style: lightsStyle, placement: .bottom,
                    detent: $lightsSheetDetent, heights: lightsSheetHeights(room: room),
                    bottomInset: windowBottomInset, sceneShadowsOn: engine.sceneShadowsOn,
                    onEnableSceneShadows: { engine.enableSceneShadows() },
                    onMoving: { setLightsSheetMoving($0) },
                    onFieldFocus: { lightsFieldFocused = $0 },
                    atmosphereRevealRequest: lightsAtmosphereRevealRequest,
                    onClose: { lightsEditorOpen = false })
            .id(lightsEditorGeneration)
            .onPreferenceChange(LightsSheetHeaderHeightKey.self) { noteLightsSheetHeader($0) }
            .onPreferenceChange(LightsSheetRowsHeightKey.self) { measured in
                if measured > 0, abs(measured - lightsSheetRows) > 0.5 { lightsSheetRows = measured }
            }
            .onAppear { lightsRoom = room }
            .onChange(of: room) { _, newRoom in lightsRoom = newRoom }
    }

    // The same tools in the trailing panel slot on compact height (every
    // iPhone in landscape): the header and the pinned canvases above the
    // scrolling rows, clear of the home indicator.
    private var lightsSidePanel: some View {
        LightsSheet(controller: engine.lightsController, style: lightsStyle, placement: .side,
                    detent: .constant(.expanded),
                    heights: LightsSheetHeights(compact: 0, expanded: 0, compactContent: 0),
                    sceneShadowsOn: engine.sceneShadowsOn,
                    onEnableSceneShadows: { engine.enableSceneShadows() },
                    onFieldFocus: { lightsFieldFocused = $0 },
                    atmosphereRevealRequest: lightsAtmosphereRevealRequest)
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { lightsSideSize = g.size }
                    .onChange(of: g.size) { _, size in lightsSideSize = size }
            })
            .onPreferenceChange(LightsSheetHeaderHeightKey.self) { noteLightsSheetHeader($0) }
            .padding(.bottom, windowBottomInset)
            .background(lightsStyle.background)
    }

    private func noteLightsSheetHeader(_ measured: CGFloat) {
        if measured > 0, abs(measured - lightsSheetHeader) > 0.5 { lightsSheetHeader = measured }
    }

    // The iPad float (#623): the orbit card in its corner, its header the
    // grip (a release snaps it to the nearest corner, which is remembered),
    // and the inspector at the top-trailing corner, clear of the help
    // button, the camera button and an open CameraDock. Its edits go through
    // the cards' own paths (no Python per tick).
    private var lightsFloatingTools: some View {
        LightsFloatingTools(controller: engine.lightsController, style: lightsStyle,
                            corner: lightsOrbitCornerBinding, chrome: viewportChrome,
                            inspectorStartsCollapsed: lightsInspectorStartsCollapsed,
                            sceneShadowsOn: engine.sceneShadowsOn,
                            onEnableSceneShadows: { engine.enableSceneShadows() },
                            onFrames: { frames in
                                if frames != lightsFloatFrames { lightsFloatFrames = frames }
                            },
                            onFieldFocus: { lightsFieldFocused = $0 })
            .onDisappear { lightsFloatFrames = nil }
    }
    #endif

    // The float's corner: the DEBUG override for this run, else the stored
    // one. A move during an overridden run stays in the override (nothing
    // stored); otherwise it is remembered.
    private var lightsOrbitCorner: LightsFloatCorner {
        lightsOrbitCornerOverride ?? LightsFloatCorner.stored(lightsOrbitCornerStored)
    }

    private var lightsOrbitCornerBinding: Binding<LightsFloatCorner> {
        Binding(get: { lightsOrbitCorner }, set: { corner in
            if lightsOrbitCornerOverride != nil {
                lightsOrbitCornerOverride = corner
            } else {
                lightsOrbitCornerStored = corner.rawValue
            }
        })
    }

    // The sheet's snap (true before, false in its completion): the drawable
    // is frozen for the snap's one reshape and the gizmo fades. Only a change
    // is written, so a sheet's safety reset never clears another freeze (the
    // resize dividers').
    private func setLightsSheetMoving(_ moving: Bool) {
        guard moving != lightsSheetMoving else { return }
        lightsSheetMoving = moving
        engine.suppressDrawableResize = moving
    }

    // Safety net beside the sheet's own onDisappear: leaving the mode or a
    // placement change never leaves the drawable frozen, the gizmo faded or
    // the keyboard rule on.
    private func endLightsSheetMotion() {
        setLightsSheetMoving(false)
        if lightsFieldFocused { lightsFieldFocused = false }
    }

    // Each mode change (entry and exit) reseeds the phone tools' view state:
    // the panes give way again, the portrait sheet starts closed (opened
    // expanded under the DEBUG `expand` or `air`, #885), and no motion or
    // keyboard rule outlives the mode.
    private func lightsModeChanged(_ mode: InteractionMode) {
        lightsShowsConsole = false
        lightsShowsSequence = false
        endLightsSheetMotion()
        lightsSheetDetent = mode == .lights ? lightsSheetSeed : .compact
        lightsEditorOpen = mode == .lights && (lightsInspectorExpandOverride || lightsAtmosphereExpandOverride)
        // One reveal per entry under the DEBUG `air` token (0 otherwise).
        lightsAtmosphereRevealRequest = mode == .lights && lightsAtmosphereExpandOverride ? 1 : 0
    }

    private var lightsSheetSeed: LightsSheetDetent {
        lightsInspectorExpandOverride || lightsAtmosphereExpandOverride ? .expanded : .compact
    }

    // The placement as last laid out (lightsPlacementSeen on iOS), for the
    // hook's closures.
    private var lightsLivePlacement: LightsToolsPlacement {
        #if os(iOS)
        return lightsPlacementSeen
        #else
        return .column
        #endif
    }

    // The orbit canvases' sizes where the tools are now, for the DEBUG orbit
    // tokens (LightsSheetModel.activeCanvases).
    private var lightsOrbitSizes: (plan: CGSize, arc: CGSize) {
        #if os(iOS)
        return LightsSheetModel.activeCanvases(placement: lightsLivePlacement, detent: lightsSheetDetent,
                                               heights: lightsSheetHeights(room: lightsRoom), room: lightsRoom,
                                               header: lightsSheetHeader, bottomInset: windowBottomInset,
                                               sideSize: lightsSideSize)
        #else
        return (LightsOrbitMetrics.planSize, LightsOrbitMetrics.arcSize)
        #endif
    }

    // The tools= and touch= fields of the PYMOL_AUTOLIGHTS log lines
    // (`menu` while the portrait sheet is closed, #885; `sheet:air` /
    // `side:air` while the phone shows the air alone).
    private func lightsToolsFields(detent: LightsSheetDetent) -> String {
        let airOnly = LightsSheet.showsAirOnly(engine.lightsController)
        return "tools=\(LightsSheetState.toolsSummary(placement: lightsLivePlacement, detent: detent, corner: lightsOrbitCorner, airOnly: airOnly, editorOpen: lightsEditorOpen)) "
            + "touch=\(Int(LightsTouch.minimumTarget))"
    }

    #if os(iOS)
    // The resets above, and the DEBUG LightsLayout line, observing the one
    // iOS layout site.
    @ViewBuilder
    private func observingLightsLayout<Content: View>(_ content: Content) -> some View {
        let observed = content
            .onChange(of: engine.interactionMode) { _, mode in lightsModeChanged(mode) }
            .onChange(of: lightsPlacement, initial: true) { old, placement in
                lightsPlacementSeen = placement
                if old != placement { endLightsSheetMotion() }
            }
            .onChange(of: lightsPlacement) {
                // A rotation builds a new sheet, which would act on the
                // reveal the last bar tap asked for (#795; the DEBUG `air`
                // token keeps its own).
                if !lightsAtmosphereExpandOverride { lightsAtmosphereRevealRequest = 0 }
            }
        #if DEBUG
        observed.onChange(of: lightsLayoutLogKey) { _, key in logLightsLayout(key) }
        #else
        observed
        #endif
    }
    #endif

    #if os(iOS) && DEBUG
    // What the DEBUG LightsLayout line reports, so it logs on each change.
    private struct LightsLayoutLogKey: Equatable {
        var tools: String
        var sheet: Int?
        var panes: String
        var room: CGSize
        /// The float's cards (iPad): what covered= checks the knobs against.
        var float: LightsFloatLayout.Frames? = nil
    }

    private var lightsLayoutLogKey: LightsLayoutLogKey? {
        guard engine.interactionMode == .lights, !iosFullScreen else { return nil }
        // With no light the phone shows the air alone (#726), at the compact
        // height whatever the detent; in portrait the sheet shows only while
        // the full editor is open (#885).
        let airOnly = LightsSheet.showsAirOnly(engine.lightsController)
        let tools = LightsSheetState.toolsSummary(placement: lightsPlacement, detent: lightsSheetDetent,
                                                  corner: lightsOrbitCorner, airOnly: airOnly,
                                                  editorOpen: lightsEditorOpen)
        if phoneLightsDocked {
            // Not before the sheet (or its zero-height placeholder) has reported its room.
            guard lightsRoom.height > 0 else { return nil }
            let heights = lightsSheetHeights(room: lightsRoom)
            let sheet: CGFloat = lightsEditorOpen
                ? (airOnly ? LightsSheetModel.airOnlyFrame(heights: heights).slot
                   : heights.height(lightsSheetDetent))
                : 0
            let panes = LightsPaneRule.summary(console: consoleBinding.wrappedValue,
                                               sequence: sequenceBinding.wrappedValue)
            return LightsLayoutLogKey(tools: tools, sheet: Int(sheet.rounded()), panes: panes, room: lightsRoom)
        }
        if lightsPlacement == .sidePanel {
            // Not before the side panel has reported its size.
            guard lightsSideSize.height > 0 else { return nil }
            return LightsLayoutLogKey(tools: tools, sheet: nil, panes: "n/a", room: lightsSideSize)
        }
        if lightsPlacement == .floating {
            // Not before the float has laid its cards out.
            guard let frames = lightsFloatFrames else { return nil }
            return LightsLayoutLogKey(tools: tools, sheet: nil, panes: "n/a", room: .zero, float: frames)
        }
        return LightsLayoutLogKey(tools: tools, sheet: nil, panes: "n/a", room: .zero)
    }

    // `LightsLayout: tools=sheet:compact scene=393x377 sheet=286 panes=hidden
    // covered=none touch=44`, logged after the layout settles (past the
    // 0.22 s snap): the scene is the viewport's size as the gizmo overlay
    // measured it, `sheet` the committed slot (the compact height for the
    // air-only `sheet:air`), and `covered` the lights whose
    // knob (with its whole touch target) lies under a floating card
    // (LightsFloatLayout.coveredKnobs; docked tools cover nothing). The
    // float adds its cards' frames: `card=`, `inspector=` and `atmosphere=`
    // (x,y,wxh; 0,0,0x0 for a card not drawn).
    private func logLightsLayout(_ key: LightsLayoutLogKey?) {
        guard let key else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            MainActor.assumeIsolated {
                let scene = engine.lightGizmoUI.viewSize ?? .zero
                let sheet = key.sheet.map { String($0) } ?? "n/a"
                var covered: [String] = []
                if let frames = lightsFloatFrames ?? key.float {
                    covered = LightsFloatLayout.coveredKnobs(layout: engine.lightGizmoLayout(viewSize: scene),
                                                             frames: frames.all)
                }
                let cards = (lightsFloatFrames ?? key.float).map { f in
                    " card=\(Int(f.card.minX)),\(Int(f.card.minY)),\(Int(f.card.width))x\(Int(f.card.height))"
                        + " inspector=\(Int(f.inspector.minX)),\(Int(f.inspector.minY)),\(Int(f.inspector.width))x\(Int(f.inspector.height))"
                } ?? ""
                NSLog("LightsLayout: tools=\(key.tools) scene=\(Int(scene.width.rounded()))x\(Int(scene.height.rounded())) sheet=\(sheet) panes=\(key.panes) covered=\(LightsFloatLayout.coveredSummary(covered))\(cards) touch=\(Int(LightsTouch.minimumTarget))")
            }
        }
    }
    #endif

    /// Test affordance: PYMOL_AUTOLIGHTS=<1|light name> enters Lights mode after
    /// 4.0 s (after PYMOL_AUTOMOVE's 3.8 s; PYMOL_AUTOLOAD and PYMOL_AUTOCMD run
    /// during engine init, before it) and, unless the value is 1, selects that
    /// light, so the bar can be screenshotted without a tap. The NSLog line lets
    /// a simulator console prove the state: `inspector=` is the inspector's
    /// summary, `plan=` the orbit view's (LightsOrbitState.summary),
    /// `gizmo=` the gizmo's (LightGizmoState.summary), so one run shows the
    /// three tools agree, and `air=` the Atmosphere card's
    /// (AtmosphereCardState.summary, #726; `none` outside Lights mode).
    ///
    /// Both lines end with `tools=<sheet:compact|sheet:expanded|sheet:air|
    /// side|side:air|float:<tl|tr|bl|br>|column> touch=<minimum target>`
    /// (#623, #726): where the tools are (`:air`: the phone's air-only sheet,
    /// no light).
    ///
    /// Debug builds also read PYMOL_AUTOLIGHTS_EDIT='<token>;...' (see
    /// LightsAutoEdit): `expand` opens the phone sheet expanded (the iPad
    /// inspector expanded), `air` expands the Atmosphere card (macOS, iPad)
    /// or opens the phone sheet expanded and revealed at its Atmosphere
    /// section, `corner:<tl|tr|bl|br>` puts the iPad float in
    /// that corner for this run (nothing stored), and 0.5 s after entry the edits run through the
    /// inspector's controller calls and the orbit view's gestures (`tap:`,
    /// `plan:`, `square:`, `arc:`, `pinch:`, at the canvases on screen) and the gizmo's (`knob:`, `flip:`,
    /// `outer:`, `inner:`, `aimat:`, `wheel:`, `kpinch:`, `hl:`, `gshadow:`,
    /// with the overlay's size and the engine's picker) and the Atmosphere
    /// card's (`haze:`, `dust:`, `dust_size:`, `dust_speed:`, `scatter:`,
    /// `airon:`), logged as
    /// `PYMOL_AUTOLIGHTS_EDIT: orbit=120 -> ok; ...` with the inspector's, the
    /// orbit view's and the gizmo's state after them.
    private func autoEnterLightsModeFromEnv() {
        let env = ProcessInfo.processInfo.environment
        guard let value = env["PYMOL_AUTOLIGHTS"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            #if DEBUG
            let edits = LightsAutoEdit.parse(env["PYMOL_AUTOLIGHTS_EDIT"] ?? "")
            if edits.expands { lightsInspectorExpandOverride = true }
            if edits.revealsAir { lightsAtmosphereExpandOverride = true }
            if let corner = edits.corner { lightsOrbitCornerOverride = corner }
            let seed: LightsSheetDetent = edits.expands || edits.revealsAir ? .expanded : .compact
            lightsEditorOpen = edits.expands || edits.revealsAir
            #else
            let seed = LightsSheetDetent.compact
            lightsEditorOpen = false
            #endif
            engine.setInteractionMode(.lights)
            MainActor.assumeIsolated {
                // The sheet is seeded on entry (lightsModeChanged); this line
                // runs before that change lands, so it names the seed.
                let tools = lightsToolsFields(detent: seed)
                let lights = engine.lightsController
                if !value.isEmpty && value != "1" { lights.select(name: value) }
                let names = (lights.rig?.lights ?? []).map(\.name).joined(separator: ",")
                let inspector = LightsInspectorState(lights, sceneShadowsOn: engine.sceneShadowsOn)?
                    .summary ?? "none"
                let plan = LightsOrbitState(lights)?.summary ?? "none"
                let gizmo = LightGizmoState(lights, sceneShadowsOn: engine.sceneShadowsOn)?.summary ?? "none"
                let air = AtmosphereCardState(lights)?.summary ?? "none"
                NSLog("PYMOL_AUTOLIGHTS: active=\(lights.isActive) lights=\(names) selected=\(lights.selection.name ?? "none") inspector=\(inspector) plan=\(plan) gizmo=\(gizmo) air=\(air) \(tools)")
            }
            #if DEBUG
            guard !edits.tokens.isEmpty || !edits.rejected.isEmpty else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated {
                    let lights = engine.lightsController
                    // Gizmo gestures run with the overlay's own size (noview
                    // before it appears) and the engine's picker.
                    let context = GizmoAutoContext(viewSize: engine.lightGizmoUI.viewSize,
                                                   picker: engine.lightGizmoPicker,
                                                   gridMode: engine.lightGizmoGridMode,
                                                   sceneShadowsOn: engine.sceneShadowsOn)
                    // The orbit tokens lay out at the canvases on screen
                    // (the sheet's, the side panel's or the card's).
                    let sizes = lightsOrbitSizes
                    var entries = LightsAutoEdit.apply(edits.tokens, to: lights, gizmo: context,
                                                       orbitPlanSize: sizes.plan, orbitArcSize: sizes.arc)
                    entries += edits.rejected.map { "\($0) -> rejected" }
                    let inspector = LightsInspectorState(lights, sceneShadowsOn: engine.sceneShadowsOn)?
                        .summary ?? "none"
                    let plan = LightsOrbitState(lights)?.summary ?? "none"
                    let gizmo = LightGizmoState(lights, sceneShadowsOn: engine.sceneShadowsOn)?.summary ?? "none"
                    let air = AtmosphereCardState(lights)?.summary ?? "none"
                    let tools = lightsToolsFields(detent: lightsSheetDetent)
                    NSLog("PYMOL_AUTOLIGHTS_EDIT: \(entries.joined(separator: "; ")) inspector=\(inspector) plan=\(plan) gizmo=\(gizmo) air=\(air) \(tools)")
                }
            }
            #endif
        }
    }

    // MARK: - Initialization

    // iPhone chrome fade (#391): what the camera button and the panel tongue
    // look like right now. Always fully shown off the iPhone (iPad, macOS), with
    // VoiceOver on, or while the camera dock is open.
    private var phoneChromeAppearance: PhoneChromeFade.Appearance {
        PhoneChromeFade.appearance(now: chromeFadeNow, lastInteraction: chromeLastInteraction,
                                   gestureActive: chromeGestureActive, pinned: phoneChromePinned)
    }

    private var phoneChromePinned: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom != .phone || voiceOverEnabled || showCameraPanel
        #else
        return true
        #endif
    }

    // Restart the idle clock (any touch / gesture edge / chrome toggle).
    private func noteChromeInteraction(gestureActive: Bool? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        if let gestureActive { chromeGestureActive = gestureActive }
        chromeLastInteraction = now
        chromeFadeNow = now
    }

    // Bottom-left viewport shortcut to the Camera overlay.
    private var cameraButton: some View {
        Button { withAnimation(.easeOut(duration: 0.22)) { showCameraPanel.toggle() } } label: {
            Image(systemName: "camera")
                .font(.system(size: 20))
                // Frosted disc (like the mouse-legend button / toolbars) so the chip
                // stays visible on any viewport background. The old translucent-white
                // fill vanished against bright, busy scenes (e.g. dense orange sticks).
                .foregroundStyle(showCameraPanel ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                .frame(width: 46, height: 46)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(showCameraPanel ? 0.5 : 0.18), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Camera settings")
        .accessibilityIdentifier("camera")
        .phoneChromeFade(phoneChromeAppearance)
    }

    // The bottom-left chrome draws something (scene buttons or the camera
    // button); empty, it reports no height to the Lights float (#623).
    private var bottomLeadingChromeShown: Bool {
        (showSceneButtons && !engine.sceneNames.isEmpty) || !engine.objects.isEmpty
    }

    // Bottom-left viewport chrome: optional scene buttons stacked above the camera
    // shortcut, with the selection-mode chip (#937) beside it. Extracted into its
    // own property so ContentView.body stays within the Swift type-checker's
    // complexity budget. The chip is shorter than the camera disc, so the row
    // keeps the height the Lights float already plans for (#623).
    @ViewBuilder
    private var bottomLeadingViewportChrome: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showSceneButtons && !engine.sceneNames.isEmpty {
                sceneButtonsOverlay
            }
            if !engine.objects.isEmpty {
                HStack(spacing: 8) {
                    cameraButton
                    if selectionModeChipShown {
                        SelectionModeChip(compact: selectionModeChipCompact)
                            .phoneChromeFade(phoneChromeAppearance)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: selectionModeChipShown)
            }
        }
    }

    // The chip shows only while a click/tap in the viewport selects: plain
    // viewing. Move, Box Select, Measure, Lights and Design each give clicks
    // their own meaning (and Lights/Design put their own tools in this corner).
    private var selectionModeChipShown: Bool {
        engine.interactionMode == .viewing && engine.measureMode == nil && !engine.designMode
    }

    // iPhone drops the "Selecting:" prefix: the bottom-left corner shares a
    // narrow viewport with the panel tongue and gesture-help button.
    private var selectionModeChipCompact: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    private func initializeEngine() {
        guard !engine.isReady else { return }
        let resourcePath = Bundle.main.resourcePath ?? ""
        engine.initialize(resourcePath: resourcePath)
    }

    // Auto-present the Theme studio on the very first launch (first-run theming).
    // Deferred so the engine/window is up before the panel animates in. On
    // iPhone portrait the bottom region is collapsed by default, so un-collapse
    // it too or the inline studio won't be visible.
    // Test affordance (PYMOL_AUTOTHEME=Classic|Paper|Sunset|Dawn): select a built-in
    // preset by name on launch so the screenshot harness can verify each look.
    private func autoSelectThemeFromEnv() {
        guard let name = ProcessInfo.processInfo.environment["PYMOL_AUTOTHEME"] else { return }
        guard let t = themeManager.presets.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { themeManager.select(t, engine: engine) }
    }

    private func maybePresentFirstBootTheme() {
        // Dev/testing: suppress the first-boot theme picker so automated launches
        // land straight in the app (e.g. to screenshot a mode). Doesn't persist
        // the first-boot flag, so a normal launch still shows it once.
        // PYMOL_SKIP_FIRSTBOOT_THEME=1.
        if ProcessInfo.processInfo.environment["PYMOL_SKIP_FIRSTBOOT_THEME"] != nil { return }
        guard themeManager.firstBoot else { return }
        // Test affordance: suppress the one-time first-boot Theme Studio so a
        // screenshot/UI test that drives another sheet (e.g. What's New) isn't
        // fighting a second modal for the presentation slot. Still mark it done.
        if ProcessInfo.processInfo.environment["PYMOL_SKIP_FIRSTBOOT_THEME"] != nil {
            themeManager.markFirstBootDone()
            return
        }
        themeManager.markFirstBootDone()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            withAnimation(.easeInOut(duration: 0.2)) {
                #if os(iOS)
                panelCollapsed = false   // iPhone-portrait bottom region is collapsed by default
                #endif
                showThemeStudio = true
            }
        }
    }

    // Push the persisted theme's molecular/viewport defaults into PyMOL once the
    // engine is ready (chrome already reflects it via @Published `active`). When a
    // session is being restored/opened at this launch, SKIP the theme's render
    // toggles (metal_outline/raytrace/shadows) — the loaded .pse owns that state,
    // and re-asserting the theme here would clobber it (the theme apply fires on
    // the isReady onChange, i.e. AFTER the synchronous autosave restore).
    private func applyPersistedTheme() {
        let plan = engine.launchThemePlan
        themeManager.apply(engine: engine, applyRenderToggles: plan.applyRenderToggles)
        // Outline is off by default in RayMol 1.6.1 and no theme enables it.
        // Force it off on launch — independent of the theme's render-toggle
        // suppression AND of the (historically flaky) compiled core default —
        // so a stale core / cached theme can never surface an outline the user
        // didn't ask for. Users can still enable it live (Display ▸ Effects);
        // this only governs the default at launch. Skipped on a scripted launch
        // (#671): the engine forced it before PYMOL_AUTOCMD ran, so the
        // script's own value, if any, wins.
        if plan.forceOutlineOff {
            engine.runCommand("set metal_outline, 0")
        }
        // Load ~/.raymolrc(.py) LAST, after the theme defaults above, so a
        // user's startup script can override them (e.g. a custom bg_color) —
        // matching vanilla PyMOL, where .pymolrc runs after all built-in
        // defaults are set. macOS-only (RayMol#225 left iOS as an open
        // question): there is no user-visible ~ on iOS to author an rc file in.
        #if os(macOS)
        loadRaymolrcOrOfferMigration()
        #endif
    }

    // This native app never goes through pymol.invocation's CLI argument
    // parsing, so a pre-existing ~/.pymolrc(.py) is otherwise silently
    // ignored (RayMol#225). The first time no ~/.raymolrc(.py) exists yet
    // and a ~/.pymolrc(.py) is found, ask before importing it rather than
    // copying it silently — the user may not want an old config carried
    // over, or may not recognize ~/.raymolrc if we create it behind their
    // back. Skips the prompt (and loads immediately) once either file
    // exists or the user has already answered once (~/.raymolrc.skip).
    //
    // macOS-only, for two reasons: homeDirectoryForCurrentUser is unavailable
    // on iOS, and more fundamentally a dotfile in ~ is a desktop concept —
    // iOS's ~ is the app container, which the user can neither see nor write
    // to, so an iOS build could only ever no-op here. RayMol#225 explicitly
    // left "whether iOS needs an equivalent (likely app-container-relative)"
    // as an open question; it is deliberately still open.
    #if os(macOS)
    private func loadRaymolrcOrOfferMigration() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let hasRaymolrc = fm.fileExists(atPath: home + "/.raymolrc.py")
            || fm.fileExists(atPath: home + "/.raymolrc")
        let alreadyAsked = fm.fileExists(atPath: home + "/.raymolrc.skip")
        let hasPymolrc = fm.fileExists(atPath: home + "/.pymolrc.py")
            || fm.fileExists(atPath: home + "/.pymolrc")
        if !hasRaymolrc && !alreadyAsked && hasPymolrc {
            showRaymolrcMigrationPrompt = true
            return
        }
        loadRaymolrcAndAudit()
    }

    private func confirmRaymolrcMigration() {
        loadRaymolrcAndAudit(migrateFirst: true)
    }

    // ~/.raymolrc may bind a key RayMol also uses as a menu shortcut; the audit
    // says so once, right after the script runs (#258). ⌃D only exists in
    // RAYMOL_MPNN builds, so tell the audit whether the Design menu is present
    // rather than making Python guess.
    private func loadRaymolrcAndAudit(migrateFirst: Bool = false) {
        #if RAYMOL_MPNN
        let hasDesign = "True"
        #else
        let hasDesign = "False"
        #endif
        // Load first in its own call so a stale raymol_keys import can never
        // abort the rc load (#258 review note).
        let migrate = migrateFirst ? "_raymolrc.migrate(); " : ""
        engine.runPython(
            "from pymol import raymolrc as _raymolrc; "
            + migrate
            + "_raymolrc.load()")
        // The ALT-/CTSH- note (#261) depends on the View-menu toggle, so pass it.
        let viewportKeys = UserDefaults.standard.bool(
            forKey: KeyRouting.viewportKeysWhileTypingKey) ? "True" : "False"
        engine.runPython(
            "from pymol import raymol_keys as _raymol_keys; "
            + "_raymol_keys.audit_shadowed(has_design=\(hasDesign)); "
            + "_raymol_keys.audit_viewport_keys(toggle_on=\(viewportKeys))")
    }

    private func declineRaymolrcMigration() {
        engine.runPython("from pymol import raymolrc as _raymolrc; _raymolrc.decline_migration()")
    }

    private var raymolrcMigrationAlertText: Text {
        Text("RayMol found an existing ~/.pymolrc and can copy it to ~/.raymolrc, RayMol's own startup script, so your customizations still run here.")
    }
    #endif
}

// MARK: - Save Structure object picker (#220)

/// What a Save Structure should write, decided in the picker.
enum SaveStructureChoice: Equatable {
    /// Every object: the original `cmd.save(path)` with no selection argument.
    case everything
    /// A PyMOL selection expression naming just the chosen objects.
    case subset(String)
    /// Nothing is chosen. Never saved; the picker disables its confirm button.
    case nothing
}

/// Pure helpers behind the picker: which formats it applies to, how a set of ticks
/// becomes a selection expression, and the Python that saves it. Kept free of the
/// engine so they can be unit tested.
enum SaveStructureSelection {
    /// VRML and POV-Ray export the rendered scene, not a selection, so a picker would
    /// offer a choice the file ignores.
    static func supportsSelection(ext: String) -> Bool {
        !["wrl", "pov"].contains(ext.lowercased())
    }

    /// MOL holds one molecule: several chosen objects are merged into it. (XYZ and the
    /// other multi-entry formats write one record per object.)
    static func mergesObjects(ext: String) -> Bool {
        ext.lowercased() == "mol"
    }

    /// Names the `%name` selector can carry: the characters PyMOL's own name
    /// validation allows (`ObjectMakeValidName`: letters, digits and `+ - . ^ _`).
    /// It only keeps a stray odd name from breaking the generated expression.
    static func isSelectorSafe(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
                || "_.-+^".unicodeScalars.contains($0)
        }
    }

    /// The choice for the ticked objects. Each name is written as `%name`, the
    /// explicit object/selection reference, so names that start with a digit, or that
    /// hold `+`, `-` or `.`, are not read as operators or atom keywords.
    /// - Every object ticked gives `.everything` (the historical `cmd.save(path)`),
    ///   whether or not `sele` is also ticked, since `sele` is a subset of them.
    /// - Order follows `allObjects`, not the order of ticking, so the result is stable.
    static func choice(selectedObjects: Set<String>, allObjects: [String],
                       includeSelection: Bool) -> SaveStructureChoice {
        let chosen = allObjects.filter { selectedObjects.contains($0) }
        if !allObjects.isEmpty && chosen.count == allObjects.count { return .everything }
        var parts = chosen.map { "%" + $0 }
        if includeSelection { parts.append("%sele") }
        return parts.isEmpty ? .nothing : .subset(parts.joined(separator: " or "))
    }

    /// A Python string literal for `value`. The destination path is user-typed in the
    /// save panel and may hold quotes or backslashes, so it must not be interpolated raw.
    static func pythonLiteral(_ value: String) -> String {
        "'" + value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r") + "'"
    }

    /// The Python that writes `path`, or nil for `.nothing`.
    static func saveCommand(path: String, choice: SaveStructureChoice) -> String? {
        let head = "from pymol import cmd as _c\n"
        switch choice {
        case .nothing:
            return nil
        case .everything:
            return head + "_c.save(\(pythonLiteral(path)))"
        case .subset(let expression):
            return head + "_c.save(\(pythonLiteral(path)), \(pythonLiteral(expression)))"
        }
    }
}

/// What the picker can offer: the molecular objects (no measurements, CGO, maps or
/// groups) and whether `sele` currently holds atoms.
struct SaveStructureCandidates: Equatable {
    var objects: [String]
    var hasSelection: Bool

    /// With only one thing to save there is nothing to choose; skip the modal.
    var needsPicker: Bool { objects.count + (hasSelection ? 1 : 0) > 1 }

    /// Parses the JSON the query script writes. Returns nil if it is unusable, and the
    /// caller then saves everything, as before the picker existed.
    static func parse(_ data: Data) -> SaveStructureCandidates? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let names = json["objects"] as? [String] else { return nil }
        return SaveStructureCandidates(
            objects: names.filter(SaveStructureSelection.isSelectorSafe),
            hasSelection: (json["sele"] as? Bool) ?? false)
    }

    /// Asks the core. `runPython` is synchronous, so the file is written by the time it
    /// returns. Nil when the core is not up.
    static func query(engine: PyMOLEngine) -> SaveStructureCandidates? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("raymol_save_candidates_\(ProcessInfo.processInfo.processIdentifier).json")
        try? FileManager.default.removeItem(at: url)
        defer { try? FileManager.default.removeItem(at: url) }
        engine.runPython("""
        import json
        from pymol import cmd as _c
        _o = [n for n in (_c.get_names('public_objects') or []) if _c.get_type(n) == 'object:molecule']
        try:
            _s = 'sele' in (_c.get_names('selections') or []) and _c.count_atoms('sele') > 0
        except Exception:
            _s = False
        open(\(SaveStructureSelection.pythonLiteral(url.path)), 'w').write(json.dumps({'objects': _o, 'sele': bool(_s)}))
        """)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return parse(data)
    }
}

struct SaveStructureRequest: Identifiable {
    let id = UUID()
    let ext: String
    let candidates: SaveStructureCandidates
}

/// The modal: a checklist of the molecular objects (all ticked), an optional row for
/// the active selection, Select All / None, and a Save button that stays disabled
/// until something is ticked.
struct SaveStructurePicker: View {
    let request: SaveStructureRequest
    let onCancel: () -> Void
    let onConfirm: (SaveStructureChoice) -> Void

    @State private var selected: Set<String>
    @State private var includeSelection = false

    init(request: SaveStructureRequest, onCancel: @escaping () -> Void,
         onConfirm: @escaping (SaveStructureChoice) -> Void) {
        self.request = request
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        _selected = State(initialValue: Set(request.candidates.objects))
    }

    private var choice: SaveStructureChoice {
        SaveStructureSelection.choice(selectedObjects: selected,
                                      allObjects: request.candidates.objects,
                                      includeSelection: includeSelection)
    }

    private var checkedCount: Int { selected.count + (includeSelection ? 1 : 0) }

    private func row(_ title: String, isOn: Binding<Bool>) -> some View {
        Button { isOn.wrappedValue.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: isOn.wrappedValue ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Color.secondary)
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save Structure (.\(request.ext))").font(.headline)
            Text("Choose the objects to include in the file.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Select All") {
                    selected = Set(request.candidates.objects)
                    includeSelection = request.candidates.hasSelection
                }
                Button("None") { selected = []; includeSelection = false }
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(request.candidates.objects, id: \.self) { name in
                        row(name, isOn: Binding(
                            get: { selected.contains(name) },
                            set: { on in
                                if on { selected.insert(name) } else { selected.remove(name) }
                            }))
                    }
                    if request.candidates.hasSelection {
                        Divider()
                        row("Current selection (sele)", isOn: $includeSelection)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 280)
            if SaveStructureSelection.mergesObjects(ext: request.ext) && checkedCount > 1 {
                Text(".\(request.ext) files hold a single molecule, so the chosen objects will be merged into one.")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save…") { onConfirm(choice) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice == .nothing)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 380)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}

// MARK: - UI-test probe (#623)

/// Test-only (PYMOL_UITEST=1): the Lights state and the camera as one line of
/// text, identifier `lightsProbe`, for the iOS UI tests (LightsGestureUITests)
/// to tell a light edit from a camera move under real recognizers. Nearly
/// transparent and never hit-testable; ContentView builds it only under
/// PYMOL_UITEST=1, so a normal launch never runs it. It reads the rig mirror
/// and the camera (PyMOLBridge_GetView, a C++ read) four times a second:
/// no Python, no write.
struct LightsUITestProbe: View {
    static let identifier = "lightsProbe"
    /// The Metal viewport's identifier under PYMOL_UITEST=1.
    static let viewportIdentifier = "raymol.viewport"
    /// PYMOL_UITEST=1, read once per launch.
    static let enabled = ProcessInfo.processInfo.environment["PYMOL_UITEST"] == "1"

    @ObservedObject var controller: LightsController
    /// The live camera's 25-float view (PyMOLEngine.captureView).
    let view: () -> [Float]?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let line = Self.line(rig: controller.rig, selected: controller.selectedLight?.name,
                                 projection: controller.eye.projection, view: view())
            Text(verbatim: line)
                .font(.system(size: 4))
                .lineLimit(1)
                .accessibilityLabel(line)
                .accessibilityIdentifier(Self.identifier)
                .opacity(0.02)
                .allowsHitTesting(false)
        }
    }

    /// `sel=<name> radius=<r> orbit=<o> pitch=<p> beam=<b> cam=<hash>
    /// rig=<name>:<o>/<p>/<r>/<b>,...`: the selected light's placement and
    /// beam, a hash of the camera, and every light in rig order. Without a
    /// selected light the light fields are left out; `cam=none` without a
    /// camera. Pure.
    static func line(rig: LightRigSnapshot?, selected: String?,
                     projection: LightCameraProjection?, view: [Float]?) -> String {
        var fields: [String] = []
        let lights = rig?.lights ?? []
        if let selected, let light = lights.first(where: { $0.name == selected }) {
            fields.append("sel=\(light.name)")
            fields.append("radius=" + String(format: "%.2f", light.radius))
            fields.append("orbit=" + String(format: "%.1f", light.orbit))
            fields.append("pitch=" + String(format: "%.1f", light.pitch))
            fields.append("beam=" + String(format: "%.1f", light.beam))
        } else {
            fields.append("sel=none")
        }
        fields.append("cam=" + cameraHash(projection: projection, view: view))
        let summary = lights.map { light in
            light.name + ":" + String(format: "%.1f/%.1f/%.2f/%.1f",
                                      light.orbit, light.pitch, light.radius, light.beam)
        }
        fields.append("rig=" + (summary.isEmpty ? "none" : summary.joined(separator: ",")))
        return fields.joined(separator: " ")
    }

    /// FNV-1a (32 bit, hex) over the published LightCameraProjection and the
    /// 25-float view, each value rounded to 1e-3. The projection alone
    /// carries no rotation (a one-finger rotate or a twist leaves it as it
    /// was), so the view's rotation and position are hashed with it. "none"
    /// without a view. Deterministic across launches. Pure.
    static func cameraHash(projection: LightCameraProjection?, view: [Float]?) -> String {
        guard let view, !view.isEmpty else { return "none" }
        var values: [Double] = []
        if let projection {
            values += [projection.orthoscopic ? 1 : 0, projection.fovDegrees,
                       projection.cameraDistance, projection.letterboxAspect]
        }
        values += view.map(Double.init)
        var hash: UInt32 = 2_166_136_261
        for value in values {
            let rounded = value.isFinite ? Int64((value * 1000).rounded()) : Int64.min
            withUnsafeBytes(of: rounded.littleEndian) { bytes in
                for byte in bytes {
                    hash ^= UInt32(byte)
                    hash = hash &* 16_777_619
                }
            }
        }
        return String(format: "%08x", hash)
    }
}

/// The viewport's identifier under PYMOL_UITEST=1 (#623), as one accessibility
/// element; a normal launch leaves the viewport untouched.
struct LightsUITestViewportIdentifier: ViewModifier {
    var enabled: Bool = LightsUITestProbe.enabled

    func body(content: Content) -> some View {
        if enabled {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier(LightsUITestProbe.viewportIdentifier)
        } else {
            content
        }
    }
}

#if RAYMOL_MPNN
// MARK: – Design feature constants

/// Pinned-residue accent color: warm gold/orange, visually distinct from the
/// hover (subtle neutral grey) and the standard accent. Used in the 2-row
/// sequence strip column (Feature 11) and the residue badge chip.
private let designPinnedColor = Color(red: 0.98, green: 0.60, blue: 0.10)

// MARK: – 2-row Design Sequence Strip (Features 10 + 11)

/// Compact horizontally-scrollable strip, one column per residue of the focus
/// object's residue list.
///   Top row:    parent (native) 1-letter code in MPNN alphabet order.
///   Bottom row: edited 1-letter code in the accent color when the residue has
///               been mutated (differs from the native aa), blank otherwise.
///
/// Hover on a column calls the controller's shared setHovered(chain:resi:) /
/// clearHover() path — the same setters the 3D viewport hover uses — so the
/// propensity pills, the residue badge, and the hover sidechain sticks all
/// react identically to hovering here vs. mousing over the structure.
///
/// Tapping a column calls tapResidue(residueIndex:), the same action as a
/// viewport click, so the strip and the structure always agree.
///
/// Feature 11: the PINNED column gets a persistent gold/orange border + fill;
/// the HOVERED column gets a transient subtle-grey fill.
// Internal (not private) so DesignCompactPanel.swift can reference it.
struct DesignSequenceStripView: View {
    @ObservedObject var controller: DesignController
    @ObservedObject var theme: ThemeManager

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 1) {
                seqCols
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 4)
    }

    // Extracted @ViewBuilder so the ForEach body is not nested inside the
    // ScrollView closure — avoids the Swift type-checker "reasonable time" limit.
    @ViewBuilder
    private var seqCols: some View {
        ForEach(Array(controller.focusResidues.enumerated()), id: \.offset) { i, res in
            seqColumn(index: i, residue: res)
        }
    }

    @ViewBuilder
    private func seqColumn(index i: Int, residue: DesignResidue) -> some View {
        let alpha     = DesignColor.mpnnAlphabet
        let editedAA  = i < controller.editedSequence.count
                            ? controller.editedSequence[i] : residue.aa
        let isPinned  = controller.pinnedResidueIndex == i
        let isHovered = controller.hoveredResidueIndex == i
        let parent    = residue.aa >= 0 && residue.aa < alpha.count
                            ? alpha[residue.aa] : "?"
        let isEdit    = editedAA != residue.aa
        let edited    = (isEdit && editedAA >= 0 && editedAA < alpha.count)
                            ? alpha[editedAA] : ""

        VStack(spacing: 0) {
            // Top row: parent (native) AA
            Text(parent)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(isPinned
                    ? designPinnedColor
                    : theme.active.panelText.color.opacity(0.80))
                .frame(width: 14, height: 14, alignment: .center)
            // Bottom row: edited AA in accent color, or blank when unmutated
            Text(isEdit ? edited : "")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(theme.active.accent.color)
                .frame(width: 14, height: 14, alignment: .center)
        }
        .frame(width: 14)
        .padding(.vertical, 1)
        .background(
            isPinned  ? designPinnedColor.opacity(0.18)
          : isHovered ? theme.active.panelText.color.opacity(0.10)
          : Color.clear,
            in: RoundedRectangle(cornerRadius: 2)
        )
        .overlay(
            isPinned
                ? RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(designPinnedColor, lineWidth: 1.0)
                : nil
        )
        .overlay(alignment: .bottom) {
            if controller.selectedResidueIndices.contains(i) {
                Rectangle()
                    .fill(theme.active.accent.color)
                    .frame(height: 2)
            }
        }
        // Keep the column 14 pt wide visually. Grow the hit target vertically only:
        // a horizontal inset (the original approach) made each column's contentShape
        // overlap its neighbour's glyph, causing the front-to-back HStack hit-test
        // to route taps on the right half of column i to residue i+1. Vertical-only
        // growth via .padding(.vertical) stays within the 14 pt frame width and does
        // not shift any horizontal neighbour. The transparent padding is clipped by
        // the ScrollView so it never changes the strip's visible appearance.
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                controller.setHovered(chain: residue.chain, resi: residue.resi)
            } else {
                controller.clearHover()
            }
        }
        // A plain tap toggles this position in 'sele' — the same gesture, and the
        // same meaning, as a click in the viewport or in normal mode.
        .onTapGesture {
            controller.tapResidue(residueIndex: i)
        }
        .help({
            var tip = residue.chain.isEmpty ? residue.resi : "\(residue.chain)/\(residue.resi)"
            if !residue.resn.isEmpty { tip += " \(residue.resn)" }
            if isEdit { tip += " → \(edited)" }
            return tip
        }())
    }
}

// MARK: – Region-redesign strip (Phase 2c)

// Redesign/Revert + "Redesigning region…" spinner. Its own View struct so
// @ObservedObject re-renders on region-state @Published changes.
private struct DesignRegionStripView: View {
    @ObservedObject var controller: DesignController
    @ObservedObject var theme: ThemeManager

    var body: some View {
        Group {
            if controller.isRedesigning {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text("Redesigning region…")
                        .font(.system(size: 11))
                        .foregroundColor(theme.active.panelText.color.opacity(0.7))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            } else {
                controls
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            // The region field (#371). 'sele' is STILL the one region — the field
            // writes it rather than keeping a rival of its own — so clicking residues
            // and typing an expression are two ways into one pipeline, and the scope
            // button goes back to reading whatever is selected right now.
            SelectionInputField(
                placeholder: "sele",
                text: $controller.selectionText,
                identifier: "design.selection",
                scope: { controller.useCurrentSelection() },
                width: 130,
                apply: { controller.applySelection() })
            if !controller.regionModeActive {
                Text("or click 2 or more residues")
                    .font(.system(size: 11))
                    .foregroundColor(theme.active.panelText.color.opacity(0.5))
            }
            if controller.seleResiduesOffFocus > 0 {
                Text("+\(controller.seleResiduesOffFocus) off-structure")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(theme.active.panelText.color.opacity(0.5))
                    .help("Selected residues on other structures. Design only ever "
                          + "works on the focused structure, so these are ignored.")
            }
            if controller.regionModeActive {
                stripDivider
                Text("palette \(controller.paletteAllowed.filter { $0 < 20 }.count)/20")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(theme.active.panelText.color.opacity(0.5))
                stripDivider
                temperatureControl
                stripDivider
                redesignButton
            }
            if controller.redesignSnapshot != nil {
                stripDivider
                Button { controller.revertRedesign() } label: {
                    Text("Revert redesign")
                        .font(.system(size: 11))
                        .foregroundColor(theme.active.panelText.color.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Undo the last region redesign (keeps earlier manual edits)")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    // Prominent call-to-action: solid accent fill + icon so it clearly invites a click.
    private var redesignButton: some View {
        let disabled = controller.paletteAllowed.filter { $0 < 20 }.isEmpty
        return Button { controller.redesignSelection() } label: {
            HStack(spacing: 4) {
                Image(systemName: "wand.and.stars").font(.system(size: 10, weight: .semibold))
                Text("Redesign selection · \(controller.selectedResidueIndices.count) res")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(disabled ? theme.active.panelText.color.opacity(0.25)
                                 : theme.active.accent.color,
                        in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help("Redesign the selected residues; the rest of the sequence is held fixed")
    }

    // Sampling-temperature slider: 0 = greedy (most likely), higher = more diverse.
    private var temperatureControl: some View {
        HStack(spacing: 5) {
            Text("temp").font(.system(size: 10, design: .monospaced))
                .foregroundColor(theme.active.panelText.color.opacity(0.5))
            Slider(value: $controller.designTemperature, in: 0...1)
                .frame(width: 72)
                .controlSize(.mini)
            Text(String(format: "%.2f", controller.designTemperature))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(theme.active.panelText.color.opacity(0.65))
                .frame(width: 26, alignment: .leading)
        }
        .help("Sampling temperature: 0 = most likely (greedy), higher = more variation each run")
    }

    private var stripDivider: some View {
        Rectangle().fill(theme.active.panelText.color.opacity(0.2)).frame(width: 0.5, height: 14)
    }
}

// MARK: – Edit-session strip

// Edit-session strip: Auto-repack toggle, needs-repack indicator, compare toggle,
// Keep/Discard, and a readout. Extracted into a dedicated View struct so
// @ObservedObject controller re-renders on every @Published change from the
// edit session (editing, editCount, repackDirty, isRepacking, compareEnabled).
private struct DesignEditStripView: View {
    @ObservedObject var controller: DesignController
    @ObservedObject var theme: ThemeManager

    var body: some View {
        Group {
            if controller.isRepacking {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text("Repacking sidechains…")
                        .font(.system(size: 11))
                        .foregroundColor(theme.active.panelText.color.opacity(0.7))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            } else {
                editControls
            }
        }
    }

    private var editControls: some View {
        HStack(spacing: 8) {
            // ── Auto-repack (always available — a preference for future edits) ──
            Toggle(isOn: $controller.autoRepack) {
                Text("Auto-repack")
                    .font(.system(size: 11))
                    .foregroundColor(theme.active.panelText.color.opacity(0.8))
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Automatically repack sidechains after each mutation")

            stripDivider

            // ── Needs-repack indicator + button (disabled until edits are dirty) ──
            Button { controller.repackNow() } label: { repackBadge }
                .buttonStyle(.plain)
                .disabled(!controller.repackDirty || controller.isRepacking)
                .help("Repack sidechains to optimize the current sequence")

            stripDivider

            // ── Sidechains toggle (works on the focused object, edit or not) ──
            Toggle(isOn: Binding(
                get: { controller.showSidechains },
                set: { controller.setShowSidechains($0) }
            )) {
                Text("Sidechains")
                    .font(.system(size: 11))
                    .foregroundColor(theme.active.panelText.color.opacity(0.8))
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Show all sidechain sticks (carbons colored by confidence, heteroatoms by element)")

            // ── Compare (needs a working copy — only during an edit session) ──
            if controller.editing {
                stripDivider
                Toggle(isOn: Binding(
                    get: { controller.compareEnabled },
                    set: { controller.setCompare($0) }
                )) {
                    Text("Compare")
                        .font(.system(size: 11))
                        .foregroundColor(theme.active.panelText.color.opacity(0.8))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("Show original structure alongside the edited working copy")

                // Side-by-side toggle (visible + enabled only when compare is on).
                if controller.compareEnabled {
                    stripDivider
                    Toggle(isOn: Binding(
                        get: { controller.sideBySide },
                        set: { controller.setSideBySide($0) }
                    )) {
                        Text("Side-by-side")
                            .font(.system(size: 11))
                            .foregroundColor(theme.active.panelText.color.opacity(0.8))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help("Grid view: original and design shown in separate panels with own colors (off = overlap, grey ghost)")
                }
            }

            Spacer(minLength: 0)

            // ── Session-only: edit-count readout + Keep / Discard ─────────────
            if controller.editing {
                if let name = controller.workingObject {
                    Text("\(name) · \(controller.editCount) \(controller.editCount == 1 ? "edit" : "edits")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(theme.active.panelText.color.opacity(0.45))
                        .lineLimit(1)
                    stripDivider
                }

                Button {
                    Task { await controller.keepEditsAwait() }
                } label: {
                    Text("Keep")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(theme.active.accent.color.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 5))
                        .foregroundColor(theme.active.accent.color)
                }
                .buttonStyle(.plain)

                Button { controller.discardEdits() } label: {
                    Text("Discard")
                        .font(.system(size: 11))
                        .foregroundColor(theme.active.panelText.color.opacity(0.55))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    // Needs-repack pill: accented when dirty (shows edit count), dim otherwise.
    private var repackBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 10))
            Text(controller.repackDirty
                 ? "Repack (\(controller.editCount))"
                 : "Repack")
                .font(.system(size: 11))
        }
        .foregroundColor(controller.repackDirty
                         ? theme.active.accent.color
                         : theme.active.panelText.color.opacity(0.4))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(controller.repackDirty
                    ? theme.active.accent.color.opacity(0.12) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5))
    }

    private var stripDivider: some View {
        Rectangle()
            .fill(theme.active.panelText.color.opacity(0.2))
            .frame(width: 0.5, height: 14)
    }
}

// Error banner for Design mode. `errorText` was previously written in six places
// in DesignController and read nowhere, so every Design failure was silent —
// including a missing weight pack, which is the first thing that goes wrong on a
// new platform. Tap or wait to dismiss.
#if RAYMOL_MPNN
struct DesignErrorBanner: View {
    @ObservedObject var controller: DesignController
    @ObservedObject var theme: ThemeManager

    var body: some View {
        if let text = controller.errorText {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                Text(text)
                    .font(.system(size: 11))
                    .lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.red.opacity(0.85))
            .contentShape(Rectangle())
            .onTapGesture { controller.clearError() }
            .task(id: text) {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                controller.clearError()
            }
            .accessibilityLabel("Design error: \(text). Tap to dismiss.")
        }
    }
}
#endif

// MARK: – Propensity / palette pill row (shared by macOS/iPad overlay and iPhone compact panel)

/// Scrollable row of 20 amino-acid pills shown below the sequence strip.
///
/// In region mode (controller.regionModeActive == true) each pill is an
/// active/inactive toggle that adds or removes an amino acid from the redesign
/// palette — tapping a pill calls controller.togglePalette(_:).
///
/// In hover/pin mode each pill shows the model's propensity for that amino acid
/// at the active residue; tapping calls applyMutationAwait to commit the mutation.
/// When no residue is active every pill renders greyed/disabled so the row
/// stays in the layout without appearing and disappearing.
///
/// Extracted from DesignOverlayView so DesignCompactPanel (iPhone) can reuse it
/// without duplicating the logic. DesignOverlayView now delegates to this struct.
struct DesignPillRow: View {
    @ObservedObject var controller: DesignController
    @ObservedObject var theme: ThemeManager

    var body: some View {
        if controller.regionModeActive {
            paletteRow()
        } else {
            propensityScrollRow()
        }
    }

    // MARK: – Propensity row

    private func propensityScrollRow() -> some View {
        let ap = controller.activePropensity
        let rowMax = ap?.propensities.max() ?? 1.0
        let activeIndex = controller.activeResidueIndex
        let currentAA: Int = {
            if let idx = activeIndex, controller.editing,
               idx < controller.editedSequence.count {
                return controller.editedSequence[idx]
            }
            return ap?.nativeAA ?? -1
        }()
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(0..<20, id: \.self) { i in
                    let hasVal = ap != nil && i < (ap?.propensities.count ?? 0)
                    Button {
                        if let idx = activeIndex {
                            Task { await controller.applyMutationAwait(residueIndex: idx, aa: i) }
                        }
                    } label: {
                        aaPill(index: i,
                               propensity: hasVal ? ap!.propensities[i] : 0,
                               isCurrent: ap != nil && i == currentAA,
                               rowMax: rowMax,
                               enabled: ap != nil)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 5)
    }

    private func aaPill(index: Int,
                        propensity: Float,
                        isCurrent: Bool,
                        rowMax: Float,
                        enabled: Bool) -> some View {
        let letter = index < DesignColor.mpnnAlphabet.count
            ? DesignColor.mpnnAlphabet[index] : "?"
        let intensity = (enabled && rowMax > 0) ? Double(propensity / rowMax) : 0.0
        let showCurrent = enabled && isCurrent
        let pillBG: Color = !enabled
            ? theme.active.panelText.color.opacity(0.04)
            : (showCurrent
                ? theme.active.accent.color
                : theme.active.panelText.color.opacity(0.04 + intensity * 0.22))
        let pillFG: Color = !enabled
            ? theme.active.panelText.color.opacity(0.28)
            : (showCurrent
                ? .white
                : theme.active.panelText.color.opacity(0.6 + intensity * 0.4))
        let valueText: String = {
            if !enabled { return ".0" }
            let s = String(format: "%.2f", propensity)
            return s.hasPrefix("0") ? String(s.dropFirst()) : s
        }()
        return VStack(spacing: 1) {
            Text(letter)
                .font(.system(size: 11,
                              weight: showCurrent ? .bold : .regular,
                              design: .monospaced))
            Text(valueText)
                .font(.system(size: 9, design: .monospaced))
        }
        .foregroundColor(pillFG)
        .frame(width: 30, height: 36)
        .background(pillBG, in: RoundedRectangle(cornerRadius: 5))
        .overlay(
            showCurrent
                ? RoundedRectangle(cornerRadius: 5)
                    .stroke(theme.active.accent.color, lineWidth: 1.5)
                : nil
        )
    }

    // MARK: – Palette row (region mode)

    private func paletteRow() -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(0..<20, id: \.self) { i in
                    Button { controller.togglePalette(i) } label: {
                        palettePill(index: i, active: controller.paletteAllowed.contains(i))
                    }
                    .buttonStyle(.plain)
                    .help(controller.paletteAllowed.contains(i)
                          ? "Allowed during redesign — click to exclude"
                          : "Excluded from redesign — click to allow")
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 5)
    }

    private func palettePill(index i: Int, active: Bool) -> some View {
        let letter = i < DesignColor.mpnnAlphabet.count ? DesignColor.mpnnAlphabet[i] : "?"
        return Text(letter)
            .font(.system(size: 12, weight: active ? .bold : .regular, design: .monospaced))
            .foregroundColor(active ? .white : theme.active.panelText.color.opacity(0.32))
            .frame(width: 30, height: 36)
            .background(active
                        ? theme.active.accent.color.opacity(0.85)
                        : theme.active.panelText.color.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5)
                .stroke(active ? theme.active.accent.color : Color.clear, lineWidth: 1))
    }
}

// Design mode overlay bar (mirrors measureOverlay/moveOverlay): focus-object name,
// coloring meaning segmented control, legend gradient, scoring progress, ? help.
// Extracted into a dedicated View struct so @ObservedObject controller: DesignController
// causes re-renders on every @Published change (colorMeaning, isScoring, focusObject,
// legendDomain) — ContentView itself never re-renders for nested-OO changes.
private struct DesignOverlayView: View {
    @ObservedObject var controller: DesignController
    @ObservedObject var engine: PyMOLEngine
    @ObservedObject var theme: ThemeManager
    @State private var showModeHelp = false

    var body: some View {
        VStack(spacing: 0) {
            // ── Error banner (only when something failed) ───────────────
            DesignErrorBanner(controller: controller, theme: theme)
            // ── Main control strip ──────────────────────────────────────
            HStack(spacing: 10) {
                targetField
                if let s = controller.sequenceScore {
                    Text(String(format: "score %.2f", s))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(theme.active.panelText.color.opacity(0.55))
                        .help("Mean per-residue native-fit log-probability (higher = better fit)")
                }
                residueIndicator
                if controller.isScoring || controller.isRescoring {
                    ProgressView().scaleEffect(0.7)
                }
                Spacer(minLength: 0)
                meaningPicker
                legendBar
                    .help("Per-residue confidence; domain shown at the ends")
                helpButton
                Button {
                    engine.setDesignMode(false)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(theme.active.panelText.color.opacity(0.6))
                }.buttonStyle(.plain).accessibilityLabel("Exit design mode")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            // ── 2-row sequence strip (Feature 10) ────────────────────────────
            // Shown once residues are available; hidden until first focus completes.
            if !controller.focusResidues.isEmpty {
                Divider().opacity(0.3)
                DesignSequenceStripView(controller: controller, theme: theme)
            }
            // ── Propensity / palette pill row (always present; greyed when no
            //    residue is hovered/pinned so it no longer flickers in and out) ─
            Divider().opacity(0.3)
            DesignPillRow(controller: controller, theme: theme)
            // ── Region-redesign strip (Phase 2c) ─────────────────────────────
            if !controller.focusResidues.isEmpty {
                Divider().opacity(0.3)
                DesignRegionStripView(controller: controller, theme: theme)
            }
            // ── Control strip (always visible once an object is focused; the
            //    session-only controls inside it appear when editing begins) ──
            if !controller.focusResidues.isEmpty {
                Divider().opacity(0.3)
                DesignEditStripView(controller: controller, theme: theme)
            }
        }
        .background(theme.active.panelBackground.color)
        .tint(theme.active.accent.color)
    }

    // Active-residue indicator, shown just to the right of the object name:
    // the residue label (e.g. "A/96 PHE") plus a pin glyph when the residue is
    // pinned. Pinned = gold/orange special color (Feature 11); hover-only = neutral.
    // Empty when nothing is hovered or pinned (no layout jump).
    private var residueIndicator: some View {
        Group {
            if let ap = controller.activePropensity {
                let pinned = controller.pinnedResidueIndex != nil
                HStack(spacing: 4) {
                    if pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundColor(designPinnedColor)
                    }
                    Text(ap.label)
                        .lineLimit(1)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(pinned
                            ? designPinnedColor
                            : theme.active.panelText.color.opacity(0.85))
                }
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(pinned
                    ? designPinnedColor.opacity(0.12)
                    : theme.active.panelText.color.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    // The target field (#371). Was a dropdown and nothing else, which left Design
    // the one inference tool with no typed input: a selection expression — a named
    // selection, 'polymer and chain A', '1abc and chain B' — had no way in at all.
    // Now it is the same text-box-plus-dropdown Predict and Design Backbone use: type
    // a target, or let the dropdown fill the box with a loaded object. Clicking a
    // structure in the viewport still focuses it, and the field follows.
    private var targetField: some View {
        HStack(spacing: 4) {
            Image(systemName: "atom")
                .foregroundColor(theme.active.accent.color)
            SelectionInputField(
                placeholder: "target selection",
                text: $controller.targetText,
                identifier: "design.target",
                objects: controller.allObjects,
                current: controller.focusObject,
                width: 150,
                apply: { controller.applyTarget() })
        }
    }

    // Two-button toggle visually equivalent to a segmented control but with per-mode
    // .help() tooltips — Picker(.segmented) doesn't reliably surface per-segment
    // tooltips on macOS since the control draws its own chrome.
    private var meaningPicker: some View {
        HStack(spacing: 1) {
            Button { controller.setMeaning(.nativeFit) } label: {
                Text(DesignColorMeaning.nativeFit.label)
                    .font(.system(size: 13))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                    .background(controller.colorMeaning == .nativeFit
                        ? theme.active.accent.color.opacity(0.25)
                        : Color.clear)
                    .cornerRadius(5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Native-fit: the model's log-probability for each residue's current amino acid given the rest of the structure (leave-one-out). Low = the model disfavors this residue here — a candidate to mutate.")

            Button { controller.setMeaning(.certainty) } label: {
                Text(DesignColorMeaning.certainty.label)
                    .font(.system(size: 13))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                    .background(controller.colorMeaning == .certainty
                        ? theme.active.accent.color.opacity(0.25)
                        : Color.clear)
                    .cornerRadius(5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Certainty: how strongly the model prefers a single amino acid at each position (1 − normalized entropy of its prediction). High = structurally constrained; low = many residues plausible.")
        }
        .background(theme.active.panelBackground.color.opacity(0.6))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.active.panelText.color.opacity(0.2), lineWidth: 0.5))
        .cornerRadius(7)
        .frame(maxWidth: 180)
    }

    private var legendBar: some View {
        Group {
            if let dom = controller.legendDomain {
                HStack(spacing: 4) {
                    Text(String(format: "%.1f", dom.lowerBound))
                        .font(.system(size: 10)).foregroundColor(theme.active.panelText.color.opacity(0.7))
                    LinearGradient(
                        colors: controller.colorMeaning == .nativeFit
                            ? [.red, .white, .blue]
                            : [.blue, .white, .red],
                        startPoint: .leading, endPoint: .trailing)
                    .frame(width: 60, height: 10)
                    .cornerRadius(3)
                    Text(String(format: "%.1f", dom.upperBound))
                        .font(.system(size: 10)).foregroundColor(theme.active.panelText.color.opacity(0.7))
                }
            }
        }
    }

    // "?" button that pops a brief description of both coloring modes — click-triggered,
    // reliable on macOS (hover .help() is inconsistent across system versions).
    private var helpButton: some View {
        Button { showModeHelp.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .foregroundColor(theme.active.panelText.color.opacity(0.6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Design mode help")
        .popover(isPresented: $showModeHelp) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Native fit")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Log-probability of each residue's current amino acid given the rest of the structure (leave-one-out). Low = the model would rather mutate it.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Certainty")
                        .font(.system(size: 13, weight: .semibold))
                    Text("How strongly the model prefers a single amino acid at that position (1 − normalized entropy). High = structurally constrained; low = many plausible.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(width: 260)
            .presentationCompactAdaptation(.popover)
        }
    }

}
#endif

#if RAYMOL_MPNN
// Input-blocking overlay for Design-mode inference (redesign / repack).
//
// This MUST be its own View holding the controller as @ObservedObject.
// ContentView observes only `engine`, and DesignController is a NESTED
// ObservableObject — its @Published changes do NOT re-render the parent. Driving
// the overlay from ContentView left it on screen after the work had finished
// (flag already false), blocking input until some unrelated engine change
// happened to force a redraw.
private struct DesignBusyOverlayView: View {
    @ObservedObject var controller: DesignController

    var body: some View {
        if let label = controller.designBusyLabel {
            CalculatingOverlay(label: label)
        }
    }
}
#endif

// Dimmed scrim + centered card shown while a long PyMOL op runs. The scrim
// captures hits so no conflicting command can be issued mid-operation (which
// also keeps the selectively-backgrounded heavy ops correctly ordered).
struct CalculatingOverlay: View {
    let label: String
    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .contentShape(Rectangle())   // swallow taps/clicks while busy
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text(label.isEmpty ? "Calculating…" : label)
                    .font(.headline)
                    .foregroundStyle(.white)
            }
            .padding(28)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

/// The Box Select rubber band (#358): the rectangle, its eight grab handles, a
/// dim wash over everything outside it, and the ✕ that leaves the tool.
///
/// Everything except the ✕ is chrome — `allowsHitTesting(false)` — because the
/// drag routing lives in MetalViewport, which hit-tests the SAME rectangle in
/// NDC (BoxRect.edges). Two hit-testers over one rectangle would be two chances
/// to disagree; here the SwiftUI layer only draws. The ✕ is the one exception,
/// and it sits OUTSIDE the frame so it can't swallow the corner resize handle.
struct BoxSelectRectOverlay: View {
    let rect: BoxRect?
    let accent: Color
    var onClose: () -> Void = {}

    /// How far outside the top-right corner the ✕ sits, in points.
    private let closeInset: CGFloat = 13

    var body: some View {
        GeometryReader { geo in
            if let rect = rect {
                let r = rect.inPoints(geo.size)
                ZStack {
                    Group {
                        // Even-odd fill of (whole viewport + box) = everything but the box.
                        Path { p in
                            p.addRect(CGRect(origin: .zero, size: geo.size))
                            p.addRect(r)
                        }
                        .fill(Color.black.opacity(0.22), style: FillStyle(eoFill: true))

                        Path { $0.addRect(r) }
                            .stroke(accent, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))

                        ForEach(Array(Self.handleCenters(r).enumerated()), id: \.offset) { _, c in
                            Circle()
                                .fill(accent)
                                .frame(width: 8, height: 8)
                                .position(c)
                        }
                    }
                    .allowsHitTesting(false)

                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color.white, accent)
                    }
                    .buttonStyle(.plain)
                    .position(x: r.maxX + closeInset, y: r.minY - closeInset)
                    .help("Close Box Select — the selection stays (Esc)")
                    .accessibilityLabel("Close box select")
                }
            }
        }
    }

    /// The eight resize handles: every corner and edge midpoint (the centre is
    /// the translate area, which needs no dot).
    static func handleCenters(_ r: CGRect) -> [CGPoint] {
        [r.minX, r.midX, r.maxX].flatMap { x in
            [r.minY, r.midY, r.maxY].map { CGPoint(x: x, y: $0) }
        }
        .filter { !($0.x == r.midX && $0.y == r.midY) }
    }
}
