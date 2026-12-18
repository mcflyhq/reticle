import AppKit
import ApplicationServices
import CoreFoundation
import CoreGraphics
import Foundation
import QuartzCore
import ReticleCore
import ReticleInspect

@MainActor
public final class OverlayCoordinator {
    public let store: AnnotationStore
    public let clipCache: ClipCache
    public let pipeline: TargetPipeline
    public let exporter: PasteboardExporter

    public var onShowOnboardingRequested: (() -> Void)?
    public var onSessionStateChanged: (() -> Void)?

    public private(set) var isActive: Bool = false
    public var isPassThrough: Bool {
        mode == .cursor
    }
    public var isCapturingInput: Bool {
        isActive && !isPassThrough
    }
    public private(set) var liveCanvasScrolledSinceCapture: Bool = false
    public var activeTargetWindowBounds: RectF? {
        session?.surface.windowBounds ?? bootstrap?.surface.windowBounds
    }
    public var hasActiveMouseTap: Bool {
        hasWorkingMouseTap
    }
    var hasWorkingMouseTap: Bool {
        guard let tap = mouseEventTap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }
    // Setup can open just after dismissal, when bootstrap has been released.
    private(set) var lastLiveCaptureDeclined = false
    public private(set) var bootstrap: CaptureSessionBootstrap? {
        didSet {
            if bootstrap?.captureError == .userDeclined { lastLiveCaptureDeclined = true }
            else if bootstrap?.frozenImage != nil { lastLiveCaptureDeclined = false }
            projectionRevision &+= 1
            hoverQueue.invalidate()
        }
    }
    public private(set) var session: AnnotationSession? {
        didSet {
            projectionRevision &+= 1
            if oldValue?.id != session?.id { removalHistory.removeAll() }
        }
    }
    public private(set) var currentFrameID: String? {
        didSet { projectionRevision &+= 1 }
    }
    public private(set) var mode: OverlayMode = .element {
        didSet {
            projectionRevision &+= 1
            if mode != oldValue { hoverQueue.invalidate() }
        }
    }
    private static let markerColorDefaultsKey = "ReticleMarkerColor"
    private static let clearAfterCopyDefaultsKey = "ReticleClearAfterCopy"
    private static let clickMarkerToDeleteDefaultsKey = "ReticleClickMarkerToDelete"
    private static let singleKeyShortcutsDefaultsKey = "ReticleSingleKeyShortcuts"

    private struct RelayLeafEntry {
        var anchor: LiveAXAnchor
        var baseContentShift: CGPoint
        var lastLiveFrame: RectF
    }

    private struct AnnotationLiveAnchorState {
        var directAnchor: LiveAXAnchor?
        var captureContentShift: CGPoint = .zero
        var viewport: RectF?
        var tracking: TargetPipeline.DirectAnchorTrackingState = .init()
        var scrollAreaID: String? = nil
        var captureScrollOffset: CGPoint? = nil
        var captureScrollAreaOrigin: CGPoint? = nil
    }

    @MainActor
    private final class PinRemoval {
        let pins: RemovedPins
        let anchors: [String: AnnotationLiveAnchorState]
        var committed: RemovedPins?
        var unsaved: [UncommittedPin] = []

        init(pins: RemovedPins, anchors: [String: AnnotationLiveAnchorState]) {
            self.pins = pins
            self.anchors = anchors
            self.committed = pins
        }
    }

    private var removalHistory: [PinRemoval] = []
    private var pendingEdits: [String: Int] = [:]
    var canUndoRemoval: Bool {
        guard let removal = removalHistory.last else { return false }
        return isActive && removal.pins.sessionID == session?.id
    }

    var undoRemovalTitle: String {
        if let pins = removalHistory.last?.pins.annotations, pins.count == 1 {
            return "Undo Remove Pin #\(pins[0].pinNumber)"
        }
        return "Undo Remove Pins"
    }

    private struct WindowScrollState {
        var contentShift: CGPoint = .zero
        var viewport: RectF?
        var relayPool: [RelayLeafEntry] = []
        var anchorsByAnnotationID: [String: AnnotationLiveAnchorState] = [:]
        var frameContentShifts: [String: CGPoint] = [:]
        var scrollAreaHandlesByID: [String: AXInspector.LiveScrollAreaHandle] = [:]
        var scrollMetricsByID: [String: AXInspector.ScrollAreaMetrics] = [:]
        var hasConfirmedHorizontalScroll: Bool = false
    }

    private struct MultiSelectedEntry {
        var element: TargetElementMeta
        var captureShift: CGPoint
    }

    public private(set) var layoutIntent: LayoutIntent = .feedback
    public private(set) var frozen: Bool = false {
        didSet { projectionRevision &+= 1 }
    }
    public private(set) var markersHidden: Bool = false {
        didSet { projectionRevision &+= 1 }
    }
    public private(set) var verbosity: OutputVerbosity = .standard
    public private(set) var markerColor: MarkerColor = .blue
    public private(set) var clearAfterCopy: Bool = false
    var copyablePinCount: Int {
        session?.annotations.reduce(0) { $0 + ($1.status == .dismissed ? 0 : 1) } ?? 0
    }
    public private(set) var clickMarkerToDelete: Bool = false
    public private(set) var singleKeyShortcutsEnabled: Bool = true
    public private(set) var hoveredElement: TargetElementMeta?
    public private(set) var hoveredPinAnnotationID: String?
    private var multiSelectedEntries: [MultiSelectedEntry] = []
    public var multiSelectedElements: [TargetElementMeta] {
        multiSelectedEntries.map { entry in
            let dx = Double(currentContentShift.x - entry.captureShift.x)
            let dy = Double(currentContentShift.y - entry.captureShift.y)
            guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return entry.element }
            var copy = entry.element
            copy.screenRect = TargetPipeline.offsetRect(entry.element.screenRect, dx: dx, dy: dy)
            return copy
        }
    }
    public private(set) var activeAnnotationID: String?
    public private(set) var pendingDraft: AnnotationDraft? {
        didSet { projectionRevision &+= 1 }
    }
    public private(set) var pendingDraftPinNumber: Int?
    var hasUnsubmittedInput: Bool {
        pendingDraft != nil || !multiSelectedEntries.isEmpty ||
            (activeAnnotationID != nil && popoverPanel?.hasUnsubmittedInput == true)
    }
    public private(set) var statusBannerMessage: String?
    public private(set) var statusBannerTone: BannerTone = .neutral

    private var pendingDraftAnchorsByToken: [UUID: AnnotationLiveAnchorState] = [:] {
        didSet { projectionRevision &+= 1 }
    }
    private var pendingDraftCaptureShift: CGPoint = .zero
    private var lastScrollLocationCG: CGPoint? = nil
    private var liveAnchorsByAnnotationID: [String: AnnotationLiveAnchorState] = [:] {
        didSet { projectionRevision &+= 1 }
    }
    private var currentContentShift: CGPoint = .zero {
        didSet { projectionRevision &+= 1 }
    }
    private var activeScrollViewport: RectF? {
        didSet { projectionRevision &+= 1 }
    }
    private var scrollRelayPool: [RelayLeafEntry] = []
    private var scrollAreaHandlesByID: [String: AXInspector.LiveScrollAreaHandle] = [:]
    private var liveScrollMetricsByID: [String: AXInspector.ScrollAreaMetrics] = [:] {
        didSet { projectionRevision &+= 1 }
    }
    private var frameContentShifts: [String: CGPoint] = [:] {
        didSet { projectionRevision &+= 1 }
    }
    private var scrollStateByWindowKey: [String: WindowScrollState] = [:]
    private var scrollEventGeneration: UInt64 = 0
    private var hasConfirmedHorizontalScroll: Bool = false
    private var lastWheelDeltaY: CGFloat = 0
    private var bootstrapWarmUpShift: CGPoint = .zero
    // Frame numbers start again at 1 in each session. Never borrow pixels from
    // a previous window just because both sessions contain "frame_1".
    private var recentFrameImages: [(sessionID: String, frameID: String, image: SendableCGImage)] = []
    private var isPollingBrowserTab: Bool = false
    private var browserTabPollWorkItem: DispatchWorkItem?
    private var hoverQueue = HoverInspectionQueue()
    private var frontmostExternalPID: Int32? {
        didSet { projectionRevision &+= 1 }
    }
    private var isSwallowingRightClickPin: Bool = false
    private var lastLiveAXSyncTime: CFAbsoluteTime = 0
    private var lastWheelScrollUptime: TimeInterval = 0
    private var lastPixelDriftCheckUptime: TimeInterval = 0
    private var liveAXSyncWorkItems: [DispatchWorkItem] = []
    private var streamingAXSyncWorkItem: DispatchWorkItem?
    private var isSyncingLiveAX: Bool = false

    private var projectionRevision: UInt64 = 0
    private var cachedProjectionRevision: UInt64 = .max
    private var cachedProjectedAnnotations: [ProjectedCanvasAnnotation] = []
    private var cachedOnScreenWindows: [FrontmostWindowInfo] = []
    private var isRefreshingOnScreenWindows: Bool = false
    private var draftEnrichmentID: UUID?
    private var draftEnrichmentTask: Task<Void, Never>?
    private var pendingSavedAnnotationIDByDraftID: [UUID: String] = [:]
    private var persistenceChainTask: Task<Void, Never>?
    private var persistenceChainToken: UInt64 = 0
    private var latestSubmission: (session: String, pin: String)?
    private var inactiveCopy: Task<LastCopyResult, Never>?
    private var imageCacheTask: Task<Void, Never>?
    private var frameJobs: [FrameImageCache] = []
    private var uncommittedPins: [UncommittedPin] = [] {
        didSet { onUnsavedPinCountChanged?(uncommittedPins.count) }
    }
    var onUnsavedPinCountChanged: ((Int) -> Void)?
    var unsavedPinCount: Int { uncommittedPins.count }
    var unsavedNotes: String { uncommittedPins.map(\.notes).joined(separator: "\n\n") }

    private var sessionPersistedInStore: Bool = false
    private var hasUnpersistedSessionChanges: Bool = false
    private var lastKnownEventSeq: UInt64 = 0
    // macOS can finish a capture after the user has dismissed the overlay or
    // switched windows. Only the latest transition can publish a new surface.
    private var captureGeneration: UInt64 = 0
    private var isActivating = false

    private func beginCaptureTransition() -> UInt64 {
        captureGeneration &+= 1
        cancelCaptureWork()
        isActivating = true
        return captureGeneration
    }

    private func finishCaptureTransition(_ generation: UInt64) {
        if generation == captureGeneration { isActivating = false }
    }
    private var toastDismissWorkItem: DispatchWorkItem?
    private var pendingDraftContextID: UUID?
    private var pendingDraftFrameID: String?
    private let nearbyText = DraftNearbyText()

    private func cancelCaptureWork() {
        cancelViewportDriftCapture()
        draftEnrichmentTask?.cancel()
        draftEnrichmentTask = nil
        draftEnrichmentID = nil
        nearbyText.cancelAll()
        pendingDraftContextID = nil
        pendingDraftAnchorsByToken.removeAll()
        pendingSavedAnnotationIDByDraftID.removeAll()
    }

    private var sessionCacheByWindowKey: [String: AnnotationSession] = [:]
    private var frameSignaturesBySession: [String: [String: [UInt8]]] = [:]
    private var nextFrameNumberBySession: [String: Int] = [:]
    private var workspaceActivationObserver: NSObjectProtocol?
    private var workspaceSpaceObserver: NSObjectProtocol?
    private var pendingWindowSwitchWorkItem: DispatchWorkItem?
    private var suppressWorkspaceSwitchUntil: CFAbsoluteTime = 0
    private var suppressPopoverCloseReactivationUntil: CFAbsoluteTime = 0
    private var isTransientShieldAppFrontmost: Bool = false

    private var overlayPanel: OverlayCanvasPanel?
    private var toolbarPanel: ToolbarPanel?
    private var popoverPanel: PopoverComposerPanel?
    var isComposerVisible: Bool { popoverPanel?.isPresented == true }

    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var liveWheelMonitor: Any?
    private enum WheelSource { case contact, wheel, option }
    private struct WheelHandoff {
        var source: WheelSource
        let timer: Timer
        var deadline: TimeInterval
        let pointer: CGPoint
    }
    private var wheelHandoff: WheelHandoff?
    // Distinguish an unseen gesture from one assigned to another window.
    private enum WheelTarget {
        case pending, outside, inside(CGPoint)
    }
    private var wheelTarget = WheelTarget.pending
    private var showedWheelHint = false
    private var mouseEventTap: CFMachPort?
    private var inputAccess: OverlayInputAccess?
    private var lastInputCheck: CFTimeInterval = 0
    private var tapIncludesKeys = false
    private var mouseEventRunLoopSource: CFRunLoopSource?
    private var isTapTrackingPointer: Bool = false
    private var liveViewportWatchTimer: Timer?
    private var viewportDriftTask: Task<Void, Never>?

    // Live Store Sync (Directory DispatchSource + Darwin notification + stat fallback)
    private var dirMonitorFD: Int32 = -1
    private var dirDispatchSource: DispatchSourceFileSystemObject?
    private var syncDebounceWorkItem: DispatchWorkItem?
    private var darwinObserverRegistered: Bool = false
    private var darwinToken: UInt = 0
    private var lastObservedStoreMTimeSec: Int = 0
    private var lastObservedStoreMTimeNSec: Int = 0
    private var lastObservedStoreSize: off_t = -1

    private nonisolated static let darwinLock = NSLock()
    private nonisolated(unsafe) static var activeCoordinators: [UInt: WeakCoordinatorRef] = [:]

    private final class WeakCoordinatorRef: @unchecked Sendable {
        weak var coordinator: OverlayCoordinator?
        init(_ coordinator: OverlayCoordinator) {
            self.coordinator = coordinator
        }
    }

    public init(
        store: AnnotationStore = AnnotationStore(),
        clipCache: ClipCache = ClipCache(),
        pipeline: TargetPipeline = TargetPipeline(),
        pasteboard: NSPasteboard = .general
    ) {
        self.store = store
        self.clipCache = clipCache
        self.pipeline = pipeline
        self.exporter = PasteboardExporter(store: store, clipCache: clipCache, pasteboard: pasteboard)
        let defaults = UserDefaults.standard
        if let rawColor = defaults.string(forKey: Self.markerColorDefaultsKey),
           let savedColor = MarkerColor(rawValue: rawColor) {
            self.markerColor = savedColor
        }
        self.clearAfterCopy = defaults.bool(forKey: Self.clearAfterCopyDefaultsKey)
        self.clickMarkerToDelete = defaults.bool(forKey: Self.clickMarkerToDeleteDefaultsKey)
        if defaults.object(forKey: Self.singleKeyShortcutsDefaultsKey) != nil {
            self.singleKeyShortcutsEnabled = defaults.bool(forKey: Self.singleKeyShortcutsDefaultsKey)
        }
        self.exporter.markerColor = self.markerColor
        self.darwinToken = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        Self.darwinLock.lock()
        Self.activeCoordinators[darwinToken] = WeakCoordinatorRef(self)
        Self.darwinLock.unlock()
    }

    deinit {
        let token = darwinToken
        Self.darwinLock.lock()
        Self.activeCoordinators.removeValue(forKey: token)
        Self.darwinLock.unlock()
    }

    // MARK: - Overlay Lifecycle

    public func toggleOverlay() {
        if isActive || isActivating {
            dismissOverlay()
        } else {
            Task { @MainActor [weak self] in
                await self?.activateOverlay(targetAppName: nil, freeze: false, verbosity: nil)
            }
        }
    }

    public func activateOverlay(
        targetAppName: String? = nil,
        freeze: Bool = false,
        verbosity: OutputVerbosity? = nil
    ) async {
        guard !isActivating else { return }
        lastLiveCaptureDeclined = false
        let generation = beginCaptureTransition()
        defer { finishCaptureTransition(generation) }

        if let verbosity {
            self.verbosity = verbosity
        }

        // Hide any existing overlay/toolbar before capture so our own chrome never appears in the snapshot.
        if isActive {
            popoverPanel?.closeComposer()
            overlayPanel?.orderOut(nil)
            toolbarPanel?.prepareForDismissal()
        }

        let excludePID = ProcessInfo.processInfo.processIdentifier
        let cursorAppKit = NSEvent.mouseLocation

        // Capture BEFORE presenting any overlay and WITHOUT calling NSApp.activate(ignoringOtherApps:).
        var capture = await pipeline.activateCaptureSession(
            excludePID: excludePID,
            targetAppName: targetAppName,
            cursorLocationAppKit: cursorAppKit,
            captureScreen: true
        )
        guard generation == captureGeneration, !Task.isCancelled else { return }

        let access = OverlayInputAccess()
        capture.permissions = access.updating(capture.permissions)
        self.bootstrap = capture
        self.cachedOnScreenWindows = capture.onScreenWindows
        self.frontmostExternalPID = capture.surface.pid
        self.isTransientShieldAppFrontmost = false
        self.frozen = freeze && (capture.frozenImage != nil)
        self.markersHidden = false
        self.liveCanvasScrolledSinceCapture = false
        self.isTapTrackingPointer = false
        self.isSwallowingRightClickPin = false
        self.hoveredElement = nil
        self.hoveredPinAnnotationID = nil
        self.multiSelectedEntries = []
        self.activeAnnotationID = nil
        self.pendingDraft = nil
        self.pendingDraftPinNumber = nil
        self.pendingDraftAnchorsByToken.removeAll()
        self.resetScrollTrackingState(viewport: capture.warmUp?.webArea?.frame ?? capture.surface.windowBounds)
        self.scrollStateByWindowKey.removeAll()
        self.bootstrapWarmUpShift = .zero
        cancelLiveAXSyncWorkItems()

        if !capture.permissions.accessibility {
            self.mode = .region
        } else {
            self.mode = .element
        }
        let baseBanner = basePermissionBanner(for: capture.permissions)
        setPersistentBanner(baseBanner.message, tone: baseBanner.tone)

        let initialSnapshot = try? store.readSnapshot()
        let activeSession: AnnotationSession
        if var resumed = initialSnapshot.flatMap({ SessionSyncPolicy.findResumableSession(in: $0.sessions, matching: capture.surface) }) {
            applySurface(capture.surface, to: &resumed)
            resumed.frozen = self.frozen
            resumed.imageOriginPoints = PointF(x: capture.imageOriginPoints.x, y: capture.imageOriginPoints.y)
            self.currentFrameID = registerCaptureFrame(from: capture, into: &resumed)
            activeSession = applyingUnsavedEdits(to: resumed)
            self.sessionPersistedInStore = true
            self.hasUnpersistedSessionChanges = false
        } else {
            let newSessionID = AnnotationSession.makeID()
            var newSession = AnnotationSession(
                id: newSessionID,
                title: AnnotationSession.deriveTitle(from: capture.surface),
                surface: capture.surface,
                compositeImagePath: nil,
                rawFreezeImagePath: nil,
                imageOriginPoints: PointF(x: capture.imageOriginPoints.x, y: capture.imageOriginPoints.y),
                annotations: [],
                frozen: self.frozen
            )
            self.currentFrameID = registerCaptureFrame(from: capture, into: &newSession)
            activeSession = newSession
            self.sessionPersistedInStore = false
            self.hasUnpersistedSessionChanges = false
        }
        self.session = activeSession
        self.lastKnownEventSeq = initialSnapshot?.lastEventSeq ?? 0
        if !self.frozen {
            self.bootstrap?.frozenImage = nil
        }

        self.isActive = true
        self.sessionCacheByWindowKey[windowSessionKey(for: activeSession.surface)] = activeSession
        inputAccess = access
        lastInputCheck = CACurrentMediaTime()
        installMouseEventTap(access: access)
        presentOverlayWindows(for: capture, keepToolbarPosition: false, makeCanvasKey: self.frozen && !isPassThrough)
        installKeyMonitors(access: access)
        installWorkspaceObservers()
        installLiveViewportWatcher()
        startStoreSync()

        syncUIState()
        seedScrollRelayPool(for: capture)
        onSessionStateChanged?()
    }

    public func dismissOverlay() {
        captureGeneration &+= 1
        isActivating = false
        guard isActive else { return }

        self.isActive = false
        self.liveCanvasScrolledSinceCapture = false
        inputAccess = nil
        removeLiveWheelMonitor()
        removeMouseEventTap()
        removeLiveViewportWatcher()

        pendingWindowSwitchWorkItem?.cancel()
        pendingWindowSwitchWorkItem = nil
        cancelCaptureWork()
        removeWorkspaceObservers()

        let oldPopover = popoverPanel
        let oldToolbar = toolbarPanel
        let oldOverlay = overlayPanel
        popoverPanel = nil
        toolbarPanel = nil
        overlayPanel = nil

        oldPopover?.onClosed = nil
        oldPopover?.closeComposer()
        oldToolbar?.prepareForDismissal()
        oldOverlay?.orderOut(nil)

        DispatchQueue.main.async {
            withExtendedLifetime((oldPopover, oldToolbar, oldOverlay)) {}
        }

        removeKeyMonitors()
        stopStoreSync()

        if let session, hasUnpersistedSessionChanges { persistSessionContext(session) }

        self.sessionCacheByWindowKey.removeAll()
        self.frameSignaturesBySession.removeAll()
        self.nextFrameNumberBySession.removeAll()
        self.recentFrameImages.removeAll()
        self.browserTabPollWorkItem?.cancel()
        self.browserTabPollWorkItem = nil
        self.isPollingBrowserTab = false
        hoverQueue.invalidate()
        self.resetScrollTrackingState(viewport: nil)
        self.scrollStateByWindowKey.removeAll()
        self.pendingDraftAnchorsByToken.removeAll()
        self.frontmostExternalPID = nil
        self.isTransientShieldAppFrontmost = false
        self.isSwallowingRightClickPin = false
        cancelLiveAXSyncWorkItems()
        self.currentFrameID = nil
        self.sessionPersistedInStore = false
        self.hasUnpersistedSessionChanges = false
        self.hoveredElement = nil
        self.hoveredPinAnnotationID = nil
        self.multiSelectedEntries = []
        self.activeAnnotationID = nil
        self.pendingDraft = nil
        self.pendingDraftPinNumber = nil
        self.bootstrap = nil
        self.session = nil
        setPersistentBanner(nil, tone: .neutral)
        onSessionStateChanged?()
    }

    public func openPermissionsFromOverlay() {
        guard !hasUnsubmittedInput else {
            showTransientBanner("Finish or cancel your edit first", tone: .neutral)
            syncUIState()
            return
        }
        dismissOverlay()
        onShowOnboardingRequested?()
    }

    // MARK: - Window Switching & Space Following

    public func availableTargetWindows() -> [FrontmostWindowInfo] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return ScreenCapture.onScreenWindows(excludingPID: selfPID).filter { win in
            guard let bounds = win.windowBounds else { return false }
            return bounds.width >= 80 && bounds.height >= 60
        }
    }

    public func selectTargetWindow(_ window: FrontmostWindowInfo) {
        guard isActive, !isActivating else { return }
        suppressWorkspaceSwitchUntil = CFAbsoluteTimeGetCurrent() + 0.65
        pendingWindowSwitchWorkItem?.cancel()

        suppressPopoverCloseReactivationUntil = CFAbsoluteTimeGetCurrent() + 0.25
        pendingDraft = nil
        pendingDraftPinNumber = nil
        popoverPanel?.closeComposer()
        if !isPassThrough {
            overlayPanel?.orderOut(nil)
        }

        AXInspector.raiseWindow(
            pid: window.pid,
            windowID: window.windowID,
            windowTitle: window.windowTitle,
            windowBounds: window.windowBounds
        )

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                if self.isPassThrough {
                    self.updatePassThroughSurface(for: window)
                } else {
                    await self.switchToTargetWindow(
                        targetPID: window.pid,
                        preferredWindow: window,
                        freezeSnapshot: self.frozen,
                        makeCanvasKey: false
                    )
                }
            }
        }
        pendingWindowSwitchWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func storeRecentFrameImage(_ image: SendableCGImage, for frameID: String, sessionID: String) {
        recentFrameImages.removeAll { $0.sessionID == sessionID && $0.frameID == frameID }
        recentFrameImages.append((sessionID, frameID, image))
        if recentFrameImages.count > 2 {
            recentFrameImages.removeFirst(recentFrameImages.count - 2)
        }
    }

    private func recentFrameImage(for frameID: String?) -> SendableCGImage? {
        guard let sessionID = session?.id, let frameID else { return nil }
        return recentFrameImages.last(where: { $0.sessionID == sessionID && $0.frameID == frameID })?.image
    }

    private func recentFrameImagesMap() -> [String: SendableCGImage] {
        var map: [String: SendableCGImage] = [:]
        for item in recentFrameImages where item.sessionID == session?.id {
            map[item.frameID] = item.image
        }
        return map
    }

    private func windowSessionKey(for surface: TargetSurfaceContext) -> String {
        let base = "\(surface.pid ?? 0):\(surface.windowID ?? 0)"
        if surface.surfaceKind == .webBrowser,
           let webKey = SessionSyncPolicy.normalizedWebDocumentKey(
               url: surface.web?.url,
               pageTitle: surface.web?.pageTitle,
               windowTitle: surface.windowTitle
           ) {
            return "\(base)|\(webKey)"
        }
        return base
    }

    private func updatePassThroughSurface(for win: FrontmostWindowInfo?) {
        guard var currentBootstrap = bootstrap else { return }
        let updatedSurface = pipeline.resolvedSurface(for: win, in: currentBootstrap)
        currentBootstrap.surface = updatedSurface
        self.bootstrap = currentBootstrap
        if var current = session {
            applySurface(updatedSurface, to: &current)
            self.session = current
            if sessionPersistedInStore {
                hasUnpersistedSessionChanges = true
            }
        }
        syncUIState()
    }

    private func switchToTargetWindow(
        targetPID: Int32?,
        preferredWindow: FrontmostWindowInfo?,
        freezeSnapshot: Bool = false,
        makeCanvasKey: Bool = false
    ) async {
        guard isActive, !isActivating else { return }
        let generation = beginCaptureTransition()
        defer { finishCaptureTransition(generation) }

        if let current = session {
            let key = windowSessionKey(for: current.surface)
            sessionCacheByWindowKey[key] = current
            scrollStateByWindowKey[key] = WindowScrollState(
                contentShift: currentContentShift,
                viewport: activeScrollViewport,
                relayPool: scrollRelayPool,
                anchorsByAnnotationID: liveAnchorsByAnnotationID,
                frameContentShifts: frameContentShifts,
                scrollAreaHandlesByID: scrollAreaHandlesByID,
                scrollMetricsByID: liveScrollMetricsByID,
                hasConfirmedHorizontalScroll: hasConfirmedHorizontalScroll
            )
            if hasUnpersistedSessionChanges { persistSessionContext(current) }
        }

        let excludePID = ProcessInfo.processInfo.processIdentifier
        let resolvedAppName: String? = preferredWindow?.bundleIdentifier
            ?? targetPID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }

        let suspension = bootstrap?.captureSuspension
        var capture = await pipeline.activateCaptureSession(
            excludePID: excludePID,
            targetAppName: resolvedAppName,
            targetPID: targetPID ?? preferredWindow?.pid,
            targetWindowID: preferredWindow?.windowID,
            cursorLocationAppKit: nil,
            captureScreen: suspension == nil
        )
        guard isActive, generation == captureGeneration, !Task.isCancelled else { return }
        if let suspension { capture.recordCaptureFailure(suspension) }

        self.bootstrap = capture
        self.cachedOnScreenWindows = capture.onScreenWindows
        self.frontmostExternalPID = capture.surface.pid
        self.isTransientShieldAppFrontmost = false
        self.hoveredElement = nil
        self.hoveredPinAnnotationID = nil
        self.multiSelectedEntries = []
        self.activeAnnotationID = nil
        self.pendingDraft = nil
        self.pendingDraftPinNumber = nil
        self.pendingDraftAnchorsByToken.removeAll()
        self.liveCanvasScrolledSinceCapture = false
        self.isTapTrackingPointer = false
        self.frozen = freezeSnapshot && (capture.frozenImage != nil)
        // A target change must not change the tool the user selected.

        let baseBanner = basePermissionBanner(for: capture.permissions)
        if toastDismissWorkItem == nil || baseBanner.message != nil {
            setPersistentBanner(baseBanner.message, tone: baseBanner.tone)
        }

        let newKey = windowSessionKey(for: capture.surface)
        wheelTarget = .pending
        if let savedScroll = scrollStateByWindowKey[newKey] {
            self.currentContentShift = savedScroll.contentShift
            self.activeScrollViewport = savedScroll.viewport ?? capture.warmUp?.webArea?.frame ?? capture.surface.windowBounds
            self.scrollRelayPool = savedScroll.relayPool
            self.liveAnchorsByAnnotationID = savedScroll.anchorsByAnnotationID
            self.frameContentShifts = savedScroll.frameContentShifts
            self.scrollAreaHandlesByID = savedScroll.scrollAreaHandlesByID
            self.liveScrollMetricsByID = savedScroll.scrollMetricsByID
            self.hasConfirmedHorizontalScroll = savedScroll.hasConfirmedHorizontalScroll
            self.lastWheelDeltaY = 0
            self.scrollEventGeneration &+= 1
        } else {
            self.resetScrollTrackingState(viewport: capture.warmUp?.webArea?.frame ?? capture.surface.windowBounds)
        }
        self.bootstrapWarmUpShift = self.currentContentShift
        let switchSnapshot = try? store.readSnapshot()
        if var cached = sessionCacheByWindowKey[newKey] {
            if pendingEdits[cached.id] == nil,
               let stored = switchSnapshot?.sessions.first(where: { $0.id == cached.id }) {
                cached = SessionSyncPolicy.mergeStoreSession(
                    applyingUnsavedEdits(to: stored),
                    into: cached,
                    preserveUnsavedLocalAnnotations: persistenceChainTask != nil || !uncommittedPins.isEmpty
                )
                self.sessionPersistedInStore = true
            } else {
                self.sessionPersistedInStore = !cached.annotations.isEmpty
            }
            applySurface(capture.surface, to: &cached)
            cached.frozen = self.frozen
            cached.imageOriginPoints = PointF(x: capture.imageOriginPoints.x, y: capture.imageOriginPoints.y)
            self.currentFrameID = registerCaptureFrame(from: capture, into: &cached)
            sessionCacheByWindowKey[newKey] = cached
            self.session = cached
            self.hasUnpersistedSessionChanges = false
        } else if var resumed = switchSnapshot.flatMap({ SessionSyncPolicy.findResumableSession(in: $0.sessions, matching: capture.surface) }) {
            resumed = applyingUnsavedEdits(to: resumed)
            applySurface(capture.surface, to: &resumed)
            resumed.frozen = self.frozen
            resumed.imageOriginPoints = PointF(x: capture.imageOriginPoints.x, y: capture.imageOriginPoints.y)
            self.currentFrameID = registerCaptureFrame(from: capture, into: &resumed)
            sessionCacheByWindowKey[newKey] = resumed
            self.session = resumed
            self.sessionPersistedInStore = true
            self.hasUnpersistedSessionChanges = false
        } else {
            var fresh = AnnotationSession(
                id: AnnotationSession.makeID(),
                title: AnnotationSession.deriveTitle(from: capture.surface),
                surface: capture.surface,
                compositeImagePath: nil,
                rawFreezeImagePath: nil,
                imageOriginPoints: PointF(x: capture.imageOriginPoints.x, y: capture.imageOriginPoints.y),
                annotations: [],
                frozen: self.frozen
            )
            self.currentFrameID = registerCaptureFrame(from: capture, into: &fresh)
            self.session = fresh
            self.sessionCacheByWindowKey[newKey] = fresh
            self.sessionPersistedInStore = false
            self.hasUnpersistedSessionChanges = false
        }
        self.lastKnownEventSeq = switchSnapshot?.lastEventSeq ?? lastKnownEventSeq
        recordObservedStoreStat()
        if !self.frozen {
            self.bootstrap?.frozenImage = nil
        }

        presentOverlayWindows(for: capture, keepToolbarPosition: true, makeCanvasKey: makeCanvasKey && !isPassThrough)
        if self.frozen {
            overlayPanel?.canvasView.playFreezeSnap()
        }
        syncUIState()
        if scrollRelayPool.isEmpty || scrollAreaHandlesByID.isEmpty {
            seedScrollRelayPool(for: capture)
        } else {
            bindMissingAnnotationScrollStates()
            performLiveAXPositionSync()
        }
        onSessionStateChanged?()
    }

    func registerCaptureFrame(
        from capture: CaptureSessionBootstrap,
        into session: inout AnnotationSession
    ) -> String? {
        guard let frozenCG = capture.frozenImage?.cgImage else {
            return nil
        }
        let origin = capture.imageOriginPoints
        let scale = max(1.0, capture.displayScale)
        let webFrame = capture.warmUp?.webArea?.frame
        let winBounds = capture.surface.windowBounds
        let compareBounds = webFrame ?? winBounds ?? capture.displayBounds

        let signature = ImageRenderer.lumaSignature(
            of: frozenCG,
            cropBounds: compareBounds,
            imageOriginPoints: origin,
            displayScale: scale
        )
        let contentHash = signature.map(ImageRenderer.quantizedSignatureHash)

        var frames = session.frames ?? []
        if let matchedIndex = frames.indices.reversed().first(where: { idx in
            let existing = frames[idx]
            guard existing.url == capture.surface.web?.url,
                  existing.windowTitle == capture.surface.windowTitle,
                  existing.viewContext == capture.surface.viewContext,
                  existing.displayScale == scale,
                  existing.imageOriginPoints == PointF(cgPoint: origin),
                  Self.boundsApproximatelyEqual(existing.windowBounds, winBounds),
                  recentFrameImages.contains(where: { $0.sessionID == session.id && $0.frameID == existing.id })
                    || existing.rawImagePath.map({ FileManager.default.fileExists(atPath: $0) }) == true else {
                return false
            }
            if let signature,
               let cachedSig = frameSignaturesBySession[session.id]?[existing.id],
               ImageRenderer.framesMatch(cachedSig, signature) {
                return true
            }
            if let contentHash, let existingHash = existing.contentHash, contentHash == existingHash {
                return true
            }
            return false
        }) {
            if frames[matchedIndex].webAreaFrame == nil, let webFrame {
                frames[matchedIndex].webAreaFrame = webFrame
            }
            session.frames = frames
            session.rawFreezeImagePath = frames[matchedIndex].rawImagePath
            session.imageOriginPoints = frames[matchedIndex].imageOriginPoints
            if let image = capture.frozenImage {
                storeRecentFrameImage(image, for: frames[matchedIndex].id, sessionID: session.id)
            }
            if let signature {
                frameSignaturesBySession[session.id, default: [:]][frames[matchedIndex].id] = signature
            }
            let id = frames[matchedIndex].id
            if frameContentShifts[id] == nil { frameContentShifts[id] = currentContentShift }
            return frames[matchedIndex].id
        }

        let existingMax = frames.compactMap { frame -> Int? in
            guard frame.id.hasPrefix("frame_") else { return nil }
            return Int(frame.id.dropFirst("frame_".count))
        }.max() ?? 0
        let nextNum = max((existingMax == Int.max ? 0 : existingMax) + 1, nextFrameNumberBySession[session.id] ?? 1)
        nextFrameNumberBySession[session.id] = nextNum == Int.max ? 1 : nextNum + 1
        let frameID = "frame_\(nextNum)"

        // A freeze or a cancelled draft must not create a screenshot on disk.
        // Keep previews in the two-image buffer until a pin actually uses one.
        let sendableImage = capture.frozenImage ?? SendableCGImage(frozenCG)
        storeRecentFrameImage(sendableImage, for: frameID, sessionID: session.id)
        let used = Set(session.annotations.map(\.frameId))
        if !used.contains(nil) {
            frames.removeAll { frame in
                guard frame.rawImagePath == nil, frame.compositeImagePath == nil, !used.contains(frame.id) else {
                    return false
                }
                frameSignaturesBySession[session.id]?[frame.id] = nil
                frameContentShifts[frame.id] = nil
                return true
            }
        }

        let frame = CaptureFrame(
            id: frameID,
            rawImagePath: nil,
            compositeImagePath: nil,
            imageOriginPoints: PointF(cgPoint: origin),
            displayScale: scale,
            windowBounds: winBounds,
            webAreaFrame: webFrame,
            url: capture.surface.web?.url,
            pageTitle: capture.surface.web?.pageTitle,
            windowTitle: capture.surface.windowTitle,
            viewContext: capture.surface.viewContext,
            contentHash: contentHash
        )
        frames.append(frame)
        session.frames = frames
        session.rawFreezeImagePath = nil
        session.imageOriginPoints = frame.imageOriginPoints
        if let signature {
            frameSignaturesBySession[session.id, default: [:]][frameID] = signature
        }
        frameContentShifts[frameID] = currentContentShift
        return frameID
    }

    private static func boundsApproximatelyEqual(_ a: RectF?, _ b: RectF?) -> Bool {
        switch (a, b) {
        case (nil, nil):
            return true
        case (let lhs?, let rhs?):
            return abs(lhs.x - rhs.x) <= 2.0 &&
                abs(lhs.y - rhs.y) <= 2.0 &&
                abs(lhs.width - rhs.width) <= 2.0 &&
                abs(lhs.height - rhs.height) <= 2.0
        default:
            return false
        }
    }

    private func installWorkspaceObservers() {
        removeWorkspaceObservers()
        let nc = NSWorkspace.shared.notificationCenter

        workspaceActivationObserver = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let activatedPID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleWorkspaceAppActivated(pid: activatedPID)
                }
            }
        }

        workspaceSpaceObserver = nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleWorkspaceSpaceChanged()
                }
            }
        }
    }

    private func removeWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        if let workspaceActivationObserver {
            nc.removeObserver(workspaceActivationObserver)
            self.workspaceActivationObserver = nil
        }
        if let workspaceSpaceObserver {
            nc.removeObserver(workspaceSpaceObserver)
            self.workspaceSpaceObserver = nil
        }
    }

    private func isBlockedByTransientShieldApp() -> Bool {
        guard isTransientShieldAppFrontmost else { return false }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier == selfPID || front.processIdentifier == session?.surface.pid {
            isTransientShieldAppFrontmost = false
            return false
        }
        return true
    }

    private func handleWorkspaceAppActivated(pid: Int32?) {
        guard isActive, let pid else { return }
        refreshInputAccess(force: true)
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if pid == selfPID {
            isTransientShieldAppFrontmost = false
            return
        }
        let activatedApp = NSRunningApplication(processIdentifier: pid)
        let layerZeroWindows = ScreenCapture.onScreenWindows(excludingPID: selfPID)
        if ScreenCapture.isTransientOverlayOrNonRegularApp(
            pid: pid,
            activationPolicy: activatedApp?.activationPolicy,
            bundleIdentifier: activatedApp?.bundleIdentifier,
            appName: activatedApp?.localizedName,
            onScreenLayerZeroWindows: layerZeroWindows
        ) {
            isTransientShieldAppFrontmost = true
            return
        }
        isTransientShieldAppFrontmost = false
        frontmostExternalPID = pid
        if isPassThrough {
            overlayPanel?.canvasView.needsDisplay = true
            if pid == session?.surface.pid {
                scheduleLiveAXPositionSync(includeSettle: false)
            }
            return
        }
        guard !isActivating, !isPassThrough else { return }
        guard CFAbsoluteTimeGetCurrent() >= suppressWorkspaceSwitchUntil else { return }
        guard pid != bootstrap?.surface.pid else { return }

        pendingWindowSwitchWorkItem?.cancel()
        suppressPopoverCloseReactivationUntil = CFAbsoluteTimeGetCurrent() + 0.25
        popoverPanel?.closeComposer()
        overlayPanel?.orderOut(nil)

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, !self.isPassThrough else { return }
                await self.switchToTargetWindow(
                    targetPID: pid,
                    preferredWindow: nil,
                    freezeSnapshot: self.frozen,
                    makeCanvasKey: false
                )
            }
        }
        pendingWindowSwitchWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private func handleWorkspaceSpaceChanged() {
        guard isActive, !isActivating, !isPassThrough else { return }
        guard CFAbsoluteTimeGetCurrent() >= suppressWorkspaceSwitchUntil else { return }

        pendingWindowSwitchWorkItem?.cancel()
        suppressPopoverCloseReactivationUntil = CFAbsoluteTimeGetCurrent() + 0.28
        popoverPanel?.closeComposer()
        overlayPanel?.orderOut(nil)

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, !self.isPassThrough else { return }
                await self.switchToTargetWindow(
                    targetPID: nil,
                    preferredWindow: nil,
                    freezeSnapshot: self.frozen,
                    makeCanvasKey: false
                )
            }
        }
        pendingWindowSwitchWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    // MARK: - Live-First Mouse Event Tap & Snapshot Refresh

    /// Keep a permission change independent of tool selection. This is called
    /// on activation and by the existing viewport timer, never for each event.
    private func refreshInputAccess(force: Bool = false) {
        guard isActive, !isActivating, let previous = inputAccess,
              !isTapTrackingPointer, !isSwallowingRightClickPin, wheelHandoff == nil,
              overlayPanel?.canvasView.isTrackingPointer != true else { return }
        let now = CACurrentMediaTime()
        let lostTap = mouseEventTap != nil && !hasWorkingMouseTap
        guard force || lostTap || now - lastInputCheck >= 1.5 else { return }
        lastInputCheck = now
        let fresh = OverlayInputAccess()
        inputAccess = fresh
        let controlChange = updateControlAccess(fresh)
        // A failed tap creation leaves a usable local route. Retry only on an
        // actual privilege transition or when an existing tap was disabled.
        let routeChange = lostTap || fresh.needsNewTap(after: previous, missing: mouseEventTap == nil)
        if routeChange { installMouseEventTap(access: fresh) }
        if previous.canMonitorKeys != fresh.canMonitorKeys {
            installKeyMonitors(access: fresh)
        }
        if routeChange {
            updateCanvasInputInterception()
            focusCanvasIfNeeded()
        }
        if controlChange { syncUIState() }
    }

    @discardableResult
    func updateControlAccess(_ fresh: OverlayInputAccess) -> Bool {
        guard var current = bootstrap, current.permissions.accessibility != fresh.accessibility else {
            return false
        }
        let oldBanner = basePermissionBanner(for: current.permissions)
        current.permissions = fresh.updating(current.permissions)
        current.warmUp = nil
        bootstrap = current
        hoveredElement = nil
        cancelLiveAXSyncWorkItems()
        if fresh.accessibility && !frozen { seedScrollRelayPool(for: current) }
        if toastDismissWorkItem == nil && statusBannerMessage == oldBanner.message {
            let next = basePermissionBanner(for: current.permissions)
            setPersistentBanner(next.message, tone: next.tone)
        }
        return true
    }

    private func installMouseEventTap(access: OverlayInputAccess) {
        removeMouseEventTap()
        // Even a mouse-only .defaultTap can trigger an Accessibility alert.
        let userInfo = UnsafeMutableRawPointer(bitPattern: darwinToken)
        guard let (tap, includesKeys) = access.openTap({ mask in
            CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: Self.mouseEventTapCallback,
                userInfo: userInfo
            )
        }) else { return }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        mouseEventTap = tap
        mouseEventRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard hasWorkingMouseTap else { removeMouseEventTap(); return }
        tapIncludesKeys = includesKeys
    }

    private func removeMouseEventTap() {
        tapIncludesKeys = false
        isTapTrackingPointer = false
        if let tap = mouseEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            mouseEventTap = nil
        }
        if let source = mouseEventRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            mouseEventRunLoopSource = nil
        }
    }

    func cancelInterruptedPointer() {
        isTapTrackingPointer = false
        isSwallowingRightClickPin = false
        if let canvas = overlayPanel?.canvasView, canvas.isTrackingPointer {
            canvas.cancelPointerTracking()
        }
    }

    private func handleMouseTapEvent(
        type: CGEventType,
        locationCG: CGPoint,
        flags: CGEventFlags,
        wheel: WheelSample? = nil
    ) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            cancelInterruptedPointer()
            // Return from the event callback before talking to the system or
            // changing the associated run loop source.
            Task { @MainActor [weak self] in
                self?.refreshInputAccess(force: true)
            }
            return false
        }

        guard isActive, !frozen, ReticleTheme.popupMenuDepth == 0, !isBlockedByTransientShieldApp() else {
            if isTapTrackingPointer || isSwallowingRightClickPin { cancelInterruptedPointer() }
            wheelTarget = .pending
            return false
        }

        if let wheel {
            if wheel.phase == .cancelled {
                wheelTarget = .pending
                return false
            }
            // Gesture scrolls stay with the view chosen at .began, even if a
            // second pointing device subsequently moves the cursor elsewhere.
            if wheel.momentum == .none, wheel.phase != .ended {
                if wheel.phase != .changed { wheelTarget = .pending }
                if case .pending = wheelTarget {
                    let inside = wheelIsOverTarget(at: locationCG) && matchesTargetWindow(at: locationCG)
                    wheelTarget = inside ? .inside(locationCG) : .outside
                }
            }
            // AppKit sends the whole momentum tail to the original view, even
            // when the pointer has since moved over the toolbar or another app.
            if case let .inside(anchor) = wheelTarget {
                handleLiveScrollEvent(at: anchor, dx: wheel.dx, dy: wheel.dy)
            }
            if wheel.momentum == .end { wheelTarget = .pending }
            return false
        }

        if isPassThrough {
            isTapTrackingPointer = false
            isSwallowingRightClickPin = false
            if type == .leftMouseUp, frontmostExternalPID == nil || frontmostExternalPID == session?.surface.pid {
                scheduleLiveAXPositionSync(includeSettle: true)
                if session?.surface.surfaceKind == .webBrowser {
                    scheduleBrowserTabPoll(after: 0.08)
                }
            }
            return false
        }

        guard let overlay = overlayPanel else {
            isTapTrackingPointer = false
            isSwallowingRightClickPin = false
            return false
        }

        let appKitPoint = AXInspector.cgToAppKit(point: locationCG)

        if !isTapTrackingPointer && !isSwallowingRightClickPin {
            for win in NSApp.windows where win.isVisible && !win.ignoresMouseEvents && win !== overlay {
                if win.frame.contains(appKitPoint) {
                    return false
                }
            }
            guard overlay.frame.contains(appKitPoint) else {
                return false
            }
            let targetScreen = overlay.screen ?? NSScreen.screens.first(where: { $0.frame.contains(appKitPoint) })
            if let targetScreen, !targetScreen.visibleFrame.contains(appKitPoint) {
                return false
            }
        }

        if type == .rightMouseDown {
            if let pin = hitTestAnnotationPin(atCGPoint: locationCG) {
                isSwallowingRightClickPin = true
                openComposerForExistingAnnotation(pin)
                return true
            }
            return false
        }

        if type == .rightMouseUp {
            if isSwallowingRightClickPin {
                isSwallowingRightClickPin = false
                return true
            }
            return false
        }

        if flags.contains(.maskAlternate) && !isTapTrackingPointer {
            if type == .leftMouseDown {
                handleLivePassThroughInteraction()
            }
            return false
        }

        switch type {
        case .mouseMoved:
            overlay.canvasView.updateExternalHover(atCGPoint: locationCG)
            return false
        case .leftMouseDown:
            isTapTrackingPointer = true
            overlay.canvasView.beginExternalPointer(
                atCGPoint: locationCG,
                shiftHeld: flags.contains(.maskShift)
            )
            return true
        case .leftMouseDragged:
            guard isTapTrackingPointer else { return false }
            overlay.canvasView.updateExternalPointer(atCGPoint: locationCG)
            return true
        case .leftMouseUp:
            guard isTapTrackingPointer else { return false }
            isTapTrackingPointer = false
            overlay.canvasView.endExternalPointer(
                atCGPoint: locationCG,
                commandHeld: flags.contains(.maskCommand) || flags.contains(.maskShift)
            )
            return true
        default:
            return false
        }
    }

    private func resetScrollTrackingState(viewport: RectF?) {
        wheelTarget = .pending
        showedWheelHint = false
        currentContentShift = .zero
        activeScrollViewport = viewport
        lastScrollLocationCG = nil
        hasConfirmedHorizontalScroll = false
        lastWheelDeltaY = 0
        scrollRelayPool.removeAll()
        scrollAreaHandlesByID.removeAll()
        liveScrollMetricsByID.removeAll()
        liveAnchorsByAnnotationID.removeAll()
        frameContentShifts.removeAll()
        scrollEventGeneration &+= 1
        isSyncingLiveAX = false
    }

    private func smallestContainingScrollArea(
        for point: CGPoint,
        in metricsMap: [String: AXInspector.ScrollAreaMetrics]
    ) -> AXInspector.ScrollAreaMetrics? {
        metricsMap.values
            .filter { !$0.rawFrame.isEmpty && $0.rawFrame.cgRect.contains(point) }
            .min { ($0.rawFrame.width * $0.rawFrame.height) < ($1.rawFrame.width * $1.rawFrame.height) }
    }

    private func smallestContainingScrollArea(
        for rect: RectF,
        in metricsMap: [String: AXInspector.ScrollAreaMetrics]
    ) -> AXInspector.ScrollAreaMetrics? {
        let center = CGPoint(x: rect.x + rect.width * 0.5, y: rect.y + rect.height * 0.5)
        return smallestContainingScrollArea(for: center, in: metricsMap)
    }

    private func isInOccludedTopHeaderBand(
        _ rect: RectF,
        of scrollArea: AXInspector.ScrollAreaMetrics
    ) -> Bool {
        scrollArea.effectiveViewport.y > scrollArea.rawFrame.y + 8.0
            && (rect.y + rect.height) <= scrollArea.effectiveViewport.y + 4.0
    }

    private var usesNativeScrollAreaOffsets: Bool {
        bootstrap?.permissions.accessibility != false && session?.surface.surfaceKind != .webBrowser
    }

    private func scrollAreaHasScrollableRange(_ metrics: AXInspector.ScrollAreaMetrics) -> Bool {
        guard let csz = metrics.contentSize, metrics.scrollOffset != nil else { return false }
        return Double(csz.height) > metrics.rawFrame.height + 0.5 || Double(csz.width) > metrics.rawFrame.width + 0.5
    }

    private func smallestScrollableArea(
        for point: CGPoint,
        dx: Double,
        dy: Double,
        in metricsMap: [String: AXInspector.ScrollAreaMetrics]
    ) -> AXInspector.ScrollAreaMetrics? {
        let preferVertical = abs(dy) >= abs(dx)
        return metricsMap.values
            .filter { m in
                guard !m.rawFrame.isEmpty,
                      m.rawFrame.cgRect.contains(point),
                      let csz = m.contentSize,
                      m.scrollOffset != nil else {
                    return false
                }
                if preferVertical {
                    return Double(csz.height) > m.rawFrame.height + 0.5
                }
                return Double(csz.width) > m.rawFrame.width + 0.5
            }
            .min { ($0.rawFrame.width * $0.rawFrame.height) < ($1.rawFrame.width * $1.rawFrame.height) }
    }

    private func currentShiftForState(_ state: AnnotationLiveAnchorState) -> CGPoint {
        if usesNativeScrollAreaOffsets,
           let sid = state.scrollAreaID,
           let capOffset = state.captureScrollOffset,
           let liveMetrics = liveScrollMetricsByID[sid],
           let liveOffset = liveMetrics.scrollOffset {
            let originDX = state.captureScrollAreaOrigin.map { CGFloat(liveMetrics.rawFrame.x) - $0.x } ?? 0.0
            let originDY = state.captureScrollAreaOrigin.map { CGFloat(liveMetrics.rawFrame.y) - $0.y } ?? 0.0
            return CGPoint(
                x: -(liveOffset.x - capOffset.x) + originDX,
                y: -(liveOffset.y - capOffset.y) + originDY
            )
        }
        return currentContentShift
    }

    private func projectedDeltaCG(
        for state: AnnotationLiveAnchorState?,
        fallbackBaseShift: CGPoint
    ) -> CGPoint {
        if state?.tracking.isOccludedHeaderChrome == true || state?.tracking.isCurrentlyStationary == true {
            return .zero
        }
        if usesNativeScrollAreaOffsets,
           let sid = state?.scrollAreaID,
           let capOff = state?.captureScrollOffset,
           let liveMetrics = liveScrollMetricsByID[sid],
           let liveOff = liveMetrics.scrollOffset {
            let originDX = state?.captureScrollAreaOrigin.map { CGFloat(liveMetrics.rawFrame.x) - $0.x } ?? 0.0
            let originDY = state?.captureScrollAreaOrigin.map { CGFloat(liveMetrics.rawFrame.y) - $0.y } ?? 0.0
            let containerShift = CGPoint(
                x: -(liveOff.x - capOff.x) + originDX,
                y: -(liveOff.y - capOff.y) + originDY
            )
            if let direct = state?.tracking.lastDirectDelta, let obsShift = state?.tracking.lastDirectObservationShift {
                return CGPoint(
                    x: direct.x + (containerShift.x - obsShift.x),
                    y: direct.y + (containerShift.y - obsShift.y)
                )
            }
            return containerShift
        }
        if let direct = state?.tracking.lastDirectDelta {
            let obsShift = state?.tracking.lastDirectObservationShift ?? state?.captureContentShift ?? fallbackBaseShift
            return CGPoint(
                x: direct.x + (currentContentShift.x - obsShift.x),
                y: direct.y + (currentContentShift.y - obsShift.y)
            )
        }
        let baseShift = state?.captureContentShift ?? fallbackBaseShift
        return CGPoint(
            x: currentContentShift.x - baseShift.x,
            y: currentContentShift.y - baseShift.y
        )
    }

    // Some AX trees wrap a scrolling document in a smaller AXScrollArea
    // without offsets. Bind the pin to the same measurable ancestor as the wheel.
    private func scrollAreaForPin(_ rect: RectF) -> AXInspector.ScrollAreaMetrics? {
        guard let inner = smallestContainingScrollArea(for: rect, in: liveScrollMetricsByID) else { return nil }
        if scrollAreaHasScrollableRange(inner) || isInOccludedTopHeaderBand(rect, of: inner) { return inner }
        return smallestContainingScrollArea(
            for: rect, in: liveScrollMetricsByID.filter { scrollAreaHasScrollableRange($0.value) }
        ) ?? inner
    }

    func bindMissingAnnotationScrollStates(using metrics: [String: AXInspector.ScrollAreaMetrics]? = nil) {
        guard usesNativeScrollAreaOffsets else { return }
        if let metrics { liveScrollMetricsByID = metrics }
        guard let annotations = session?.annotations, !annotations.isEmpty, !liveScrollMetricsByID.isEmpty else {
            return
        }
        var updated = false
        for ann in annotations {
            let matched = scrollAreaForPin(ann.bounds)
            let isHeader = matched.map { isInOccludedTopHeaderBand(ann.bounds, of: $0) } ?? false
            let bindableScrollArea = isHeader ? nil : matched.flatMap { scrollAreaHasScrollableRange($0) ? $0 : nil }
            if var existing = liveAnchorsByAnnotationID[ann.id] {
                if existing.scrollAreaID == nil && !existing.tracking.isOccludedHeaderChrome {
                    if isHeader {
                        existing.tracking.isOccludedHeaderChrome = true
                        existing.tracking.isCurrentlyStationary = false
                        existing.tracking.lastDirectDelta = .zero
                        existing.viewport = session?.surface.windowBounds ?? existing.viewport
                        liveAnchorsByAnnotationID[ann.id] = existing
                        updated = true
                    } else if let bindableScrollArea {
                        existing.scrollAreaID = bindableScrollArea.id
                        if existing.captureScrollOffset == nil {
                            existing.captureScrollOffset = bindableScrollArea.scrollOffset
                        }
                        if existing.captureScrollAreaOrigin == nil {
                            existing.captureScrollAreaOrigin = bindableScrollArea.rawFrame.cgRect.origin
                        }
                        existing.viewport = bindableScrollArea.effectiveViewport
                        liveAnchorsByAnnotationID[ann.id] = existing
                        updated = true
                    }
                } else if let sid = existing.scrollAreaID, let live = liveScrollMetricsByID[sid] {
                    if existing.viewport != live.effectiveViewport {
                        existing.viewport = live.effectiveViewport
                        liveAnchorsByAnnotationID[ann.id] = existing
                        updated = true
                    }
                    if existing.captureScrollOffset == nil, let liveOff = live.scrollOffset {
                        existing.captureScrollOffset = liveOff
                        liveAnchorsByAnnotationID[ann.id] = existing
                        updated = true
                    }
                    if existing.captureScrollAreaOrigin == nil {
                        existing.captureScrollAreaOrigin = live.rawFrame.cgRect.origin
                        liveAnchorsByAnnotationID[ann.id] = existing
                        updated = true
                    }
                }
            } else {
                var tracking = TargetPipeline.DirectAnchorTrackingState()
                if isHeader {
                    tracking.isOccludedHeaderChrome = true
                    tracking.lastDirectDelta = .zero
                }
                liveAnchorsByAnnotationID[ann.id] = AnnotationLiveAnchorState(
                    directAnchor: nil,
                    captureContentShift: ann.frameId.flatMap { frameContentShifts[$0] } ?? currentContentShift,
                    viewport: isHeader
                        ? (session?.surface.windowBounds ?? activeScrollViewport)
                        : (matched?.effectiveViewport ?? activeScrollViewport ?? session?.surface.windowBounds),
                    tracking: tracking,
                    scrollAreaID: bindableScrollArea?.id,
                    captureScrollOffset: bindableScrollArea?.scrollOffset,
                    captureScrollAreaOrigin: bindableScrollArea?.rawFrame.cgRect.origin
                )
                updated = true
            }
        }
        if updated {
            overlayPanel?.canvasView.needsDisplay = true
        }
    }

    private static func probePoints(for rect: RectF) -> [CGPoint] {
        let cx = rect.x + rect.width * 0.5
        let cy = rect.y + rect.height * 0.5
        if rect.width < 24.0 || rect.height < 24.0 {
            return [CGPoint(x: cx, y: cy)]
        }
        let qx1 = rect.x + rect.width * 0.25
        let qx2 = rect.x + rect.width * 0.75
        let qy1 = rect.y + rect.height * 0.25
        let qy2 = rect.y + rect.height * 0.75
        return [
            CGPoint(x: cx, y: cy),
            CGPoint(x: qx1, y: qy1),
            CGPoint(x: qx2, y: qy1),
            CGPoint(x: qx1, y: qy2),
            CGPoint(x: qx2, y: qy2),
        ]
    }

    private func mergeRelayAnchors(_ anchors: [LiveAXAnchor], baseShift: CGPoint, maxCount: Int = 8) {
        for anchor in anchors {
            let duplicate = scrollRelayPool.contains { existing in
                let ex = existing.anchor.captureFrame.x + Double(baseShift.x - existing.baseContentShift.x)
                let ey = existing.anchor.captureFrame.y + Double(baseShift.y - existing.baseContentShift.y)
                return abs(ex - anchor.captureFrame.x) <= 4.0 &&
                    abs(ey - anchor.captureFrame.y) <= 4.0 &&
                    abs(existing.anchor.captureFrame.width - anchor.captureFrame.width) <= 6.0 &&
                    abs(existing.anchor.captureFrame.height - anchor.captureFrame.height) <= 6.0
            }
            if !duplicate {
                scrollRelayPool.append(
                    RelayLeafEntry(
                        anchor: anchor,
                        baseContentShift: baseShift,
                        lastLiveFrame: anchor.captureFrame
                    )
                )
            }
        }
        if scrollRelayPool.count > maxCount {
            scrollRelayPool = Array(scrollRelayPool.suffix(maxCount))
        }
    }

    private func seedScrollRelayPool(for capture: CaptureSessionBootstrap) {
        guard let pid = capture.surface.pid, capture.permissions.accessibility else { return }
        let generation = captureGeneration
        let nativeOffsets = usesNativeScrollAreaOffsets
        let bundleID = capture.surface.bundleIdentifier
        let winHint = capture.warmUp?.webArea?.frame ?? capture.surface.windowBounds
        let windowBounds = capture.surface.windowBounds
        let seedShift = currentContentShift
        let seedGen = scrollEventGeneration
        Task.detached(priority: .utility) { [weak self] in
            let handles = nativeOffsets ? AXInspector.discoverScrollAreas(
                pid: pid,
                bundleIdentifier: bundleID,
                windowBoundsHint: windowBounds
            ) : []
            let sample = AXInspector.sampleViewportRelayAnchors(
                pid: pid,
                bundleIdentifier: bundleID,
                probePoints: [],
                windowBoundsHint: winHint,
                maxRelayAnchors: 6
            )
            await MainActor.run { [weak self] in
                guard let self, self.isActive, self.captureGeneration == generation,
                      self.bootstrap?.permissions.accessibility == true, self.session?.surface.pid == pid else { return }
                if !handles.isEmpty {
                    var handleMap: [String: AXInspector.LiveScrollAreaHandle] = [:]
                    var metricsMap = self.liveScrollMetricsByID
                    for handle in handles {
                        handleMap[handle.id] = handle
                        if self.scrollEventGeneration == seedGen || metricsMap[handle.id] == nil {
                            metricsMap[handle.id] = handle.initialMetrics
                        }
                    }
                    self.scrollAreaHandlesByID = handleMap
                    self.bindMissingAnnotationScrollStates(using: metricsMap)
                }
                if let vp = sample.viewport, !vp.isEmpty {
                    if let matched = self.smallestContainingScrollArea(for: vp, in: self.liveScrollMetricsByID) {
                        self.activeScrollViewport = matched.effectiveViewport
                    } else {
                        self.activeScrollViewport = vp
                    }
                }
                guard self.scrollEventGeneration == seedGen else { return }
                self.mergeRelayAnchors(sample.relayAnchors, baseShift: seedShift, maxCount: 6)
                self.overlayPanel?.canvasView.needsDisplay = true
            }
        }
    }

    /// Classifies whether an annotation's direct AX anchor is sticky (`true`), scrolls with the document (`false`),
    /// or does not yet have enough scroll travel to decide (`nil`).
    public static func classifyAnchorStationarity(directDelta: CGPoint, expectedShift: CGPoint) -> Bool? {
        TargetPipeline.classifyAnchorStationarity(directDelta: directDelta, expectedShift: expectedShift)
    }

    private func handleLiveScrollEvent(at locationCG: CGPoint? = nil, dx: Double, dy: Double) {
        guard isActive, !frozen, !isActivating, dx.isFinite, dy.isFinite else { return }
        // A phase-only wheel event is not evidence that the document moved.
        // Keyboard and verified viewport changes have no pointer location.
        let effectiveDX: Double = (hasConfirmedHorizontalScroll || abs(dx) > max(6.0, abs(dy) * 1.35)) ? dx : 0.0
        let hasWheelDelta = abs(effectiveDX) > 0.01 || abs(dy) > 0.01
        if let locationCG {
            guard hasWheelDelta else { return }
            if let window = activeTargetWindowBounds, !window.isEmpty, !window.cgRect.contains(locationCG) { return }
            if session?.surface.surfaceKind == .webBrowser, let web = bootstrap?.warmUp?.webArea?.frame,
               !web.isEmpty, !web.cgRect.contains(locationCG) { return }
        }
        var needsRedraw = false
        hoverQueue.invalidate()
        if hoveredElement != nil {
            hoveredElement = nil
            needsRedraw = true
        }
        if hoveredPinAnnotationID != nil {
            hoveredPinAnnotationID = nil
            needsRedraw = true
        }

        if abs(dy) > 0.05 {
            lastWheelDeltaY = CGFloat(dy)
        }
        if hasWheelDelta {
            if let locationCG {
                lastScrollLocationCG = locationCG
            }
            lastWheelScrollUptime = ProcessInfo.processInfo.systemUptime
            scrollEventGeneration &+= 1
            if usesNativeScrollAreaOffsets,
               let locationCG,
               let matched = smallestScrollableArea(for: locationCG, dx: effectiveDX, dy: dy, in: liveScrollMetricsByID),
               let offset = matched.scrollOffset,
               let csz = matched.contentSize {
                guard matched.effectiveViewport.isEmpty || matched.effectiveViewport.cgRect.contains(locationCG) else {
                    return
                }
                let maxX = max(0.0, Double(csz.width) - matched.rawFrame.width)
                let maxY = max(0.0, Double(csz.height) - matched.rawFrame.height)
                let nextX = min(max(0.0, Double(offset.x) - effectiveDX), maxX)
                let nextY = min(max(0.0, Double(offset.y) - dy), maxY)
                let stepX = CGFloat(-(nextX - Double(offset.x)))
                let stepY = CGFloat(-(nextY - Double(offset.y)))
                if abs(stepX) > 0.01 || abs(stepY) > 0.01 {
                    liveScrollMetricsByID[matched.id] = AXInspector.ScrollAreaMetrics(
                        id: matched.id,
                        rawFrame: matched.rawFrame,
                        effectiveViewport: matched.effectiveViewport,
                        contentSize: csz,
                        scrollOffset: CGPoint(x: nextX, y: nextY)
                    )
                    for id in Array(liveAnchorsByAnnotationID.keys) {
                        if var state = liveAnchorsByAnnotationID[id],
                           state.scrollAreaID == matched.id,
                           !state.tracking.isOccludedHeaderChrome {
                            state.tracking.advanceForWheel(dx: stepX, dy: stepY)
                            liveAnchorsByAnnotationID[id] = state
                        }
                    }
                    if let openToken = pendingDraftContextID,
                       var draftState = pendingDraftAnchorsByToken[openToken],
                       draftState.scrollAreaID == matched.id,
                       !draftState.tracking.isOccludedHeaderChrome {
                        draftState.tracking.advanceForWheel(dx: stepX, dy: stepY)
                        pendingDraftAnchorsByToken[openToken] = draftState
                    }
                    if (session?.annotations.isEmpty == false) || !multiSelectedEntries.isEmpty || pendingDraft != nil {
                        needsRedraw = true
                    }
                }
            } else {
                let cdx = CGFloat(effectiveDX)
                let cdy = CGFloat(dy)
                currentContentShift.x += cdx
                currentContentShift.y += cdy
                for id in Array(liveAnchorsByAnnotationID.keys) {
                    if var state = liveAnchorsByAnnotationID[id],
                       (!usesNativeScrollAreaOffsets || state.scrollAreaID == nil),
                       !state.tracking.isOccludedHeaderChrome {
                        state.tracking.advanceForWheel(dx: cdx, dy: cdy)
                        liveAnchorsByAnnotationID[id] = state
                    }
                }
                if let openToken = pendingDraftContextID,
                   var draftState = pendingDraftAnchorsByToken[openToken],
                   (!usesNativeScrollAreaOffsets || draftState.scrollAreaID == nil),
                   !draftState.tracking.isOccludedHeaderChrome {
                    draftState.tracking.advanceForWheel(dx: cdx, dy: cdy)
                    pendingDraftAnchorsByToken[openToken] = draftState
                }
                if (session?.annotations.isEmpty == false) || !multiSelectedEntries.isEmpty || pendingDraft != nil {
                    needsRedraw = true
                }
            }
        }

        if !liveCanvasScrolledSinceCapture {
            liveCanvasScrolledSinceCapture = true
            needsRedraw = true
        }
        if needsRedraw {
            overlayPanel?.canvasView.needsDisplay = true
        }
        scheduleLiveAXPositionSync(includeSettle: true, fromWheel: hasWheelDelta)
    }

    private func handleLiveScrollDetected() {
        handleLiveScrollEvent(dx: 0, dy: 0)
    }

    private func cancelLiveAXSyncWorkItems() {
        streamingAXSyncWorkItem?.cancel()
        streamingAXSyncWorkItem = nil
        for item in liveAXSyncWorkItems {
            item.cancel()
        }
        liveAXSyncWorkItems.removeAll()
    }

    private func scheduleLiveAXPositionSync(includeSettle: Bool, fromWheel: Bool = false) {
        guard isActive, !frozen, bootstrap?.permissions.accessibility != false else { return }
        guard !scrollRelayPool.isEmpty || !liveAnchorsByAnnotationID.isEmpty || !multiSelectedEntries.isEmpty || (session?.annotations.isEmpty == false) || pendingDraft != nil else {
            return
        }
        if fromWheel {
            if usesNativeScrollAreaOffsets && !scrollAreaHandlesByID.isEmpty {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastLiveAXSyncTime >= 0.032 {
                    performLiveAXPositionSync(allowDuringWheel: true)
                }
                cancelLiveAXSyncWorkItems()
                for delay in [0.06, 0.18] {
                    enqueueAXSync(after: delay)
                }
                return
            }
            // Stream lightweight O(k) direct-anchor + relay AX reads at ~42 Hz while scrolling
            // after a >= 16ms leading delay so the wheel CGEvent reaches the browser before AX reads,
            // followed by full trailing settle passes once scrolling pauses.
            for item in liveAXSyncWorkItems {
                item.cancel()
            }
            liveAXSyncWorkItems.removeAll()
            if streamingAXSyncWorkItem == nil && !isSyncingLiveAX {
                let now = CFAbsoluteTimeGetCurrent()
                let delay = max(0.016, 0.024 - (now - lastLiveAXSyncTime))
                let streamWork = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        self?.streamingAXSyncWorkItem = nil
                        self?.performLiveAXPositionSync(allowDuringWheel: true, streamingFastPath: true)
                    }
                }
                streamingAXSyncWorkItem = streamWork
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: streamWork)
            }
            for delay in [0.09, 0.22] {
                enqueueAXSync(after: delay)
            }
            return
        }
        if includeSettle {
            cancelLiveAXSyncWorkItems()
            for delay in [0.04, 0.14, 0.28] {
                enqueueAXSync(after: delay)
            }
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastLiveAXSyncTime >= 0.04 {
            lastLiveAXSyncTime = now
            performLiveAXPositionSync()
        } else {
            enqueueAXSync(after: max(0.01, 0.04 - (now - lastLiveAXSyncTime)))
        }
    }

    private func enqueueAXSync(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.performLiveAXPositionSync()
            }
        }
        liveAXSyncWorkItems.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func performLiveAXPositionSync(
        allowDuringWheel: Bool = false,
        streamingFastPath: Bool = false
    ) {
        guard isActive, !frozen, !isActivating, !isSyncingLiveAX, bootstrap?.permissions.accessibility != false,
              let session, let pid = session.surface.pid else {
            return
        }
        let isWheelStreaming = ProcessInfo.processInfo.systemUptime - lastWheelScrollUptime < 0.10
        let nativeOffsets = usesNativeScrollAreaOffsets
        let scrollHandlesSnapshot = nativeOffsets ? Array(scrollAreaHandlesByID.values) : []
        if isWheelStreaming && !allowDuringWheel {
            return
        }
        guard !scrollHandlesSnapshot.isEmpty || !scrollRelayPool.isEmpty || !liveAnchorsByAnnotationID.isEmpty || !multiSelectedEntries.isEmpty || !session.annotations.isEmpty || pendingDraft != nil else {
            return
        }
        let startScrollOffsets: [String: CGPoint] = Dictionary(
            uniqueKeysWithValues: liveScrollMetricsByID.compactMap { id, m in
                m.scrollOffset.map { (id, $0) }
            }
        )
        let fallbackViewport = activeScrollViewport ?? bootstrap?.warmUp?.webArea?.frame ?? activeTargetWindowBounds
        let scrollFocusX = lastScrollLocationCG.map { Double($0.x) }
            ?? session.annotations.last.map { $0.bounds.x + $0.bounds.width * 0.5 }
        let relayOnlyLightPass = isWheelStreaming && !scrollHandlesSnapshot.isEmpty && !streamingFastPath
        let relaySnapshot = relayOnlyLightPass ? [] : scrollRelayPool.map {
            (anchor: $0.anchor, baseShift: $0.baseContentShift, lastLiveFrame: $0.lastLiveFrame)
        }
        // Poll direct AX anchors for every annotation near/inside the viewport (or stationary / not yet measured)
        // so live DOM ground truth always overrides scroll drift while far-offscreen pins stay O(1) zero-IPC.
        let directSnapshot: [(id: String, anchor: LiveAXAnchor, viewport: RectF?)] = relayOnlyLightPass ? [] : session.annotations.compactMap { ann in
            guard let state = liveAnchorsByAnnotationID[ann.id],
                  !state.tracking.isOccludedHeaderChrome,
                  let direct = state.directAnchor else {
                return nil
            }
            if !state.tracking.isCurrentlyStationary,
               state.tracking.lastDirectDelta != nil,
               let vp = state.viewport ?? fallbackViewport,
               !vp.isEmpty {
                let fallbackBase = ann.frameId.flatMap { frameContentShifts[$0] } ?? .zero
                let delta = projectedDeltaCG(for: state, fallbackBaseShift: fallbackBase)
                let projY = ann.bounds.y + Double(delta.y)
                let projBottom = projY + ann.bounds.height
                if projBottom < vp.y - 280.0 || projY > vp.y + vp.height + 280.0 {
                    return nil
                }
            }
            return (ann.id, direct, state.viewport)
        }
        let pendingDraftDirectSnapshot: (token: UUID, anchor: LiveAXAnchor, viewport: RectF?)? = {
            guard !relayOnlyLightPass,
                  let openToken = pendingDraftContextID,
                  let draftState = pendingDraftAnchorsByToken[openToken],
                  !draftState.tracking.isOccludedHeaderChrome,
                  let direct = draftState.directAnchor else {
                return nil
            }
            return (openToken, direct, draftState.viewport)
        }()
        let startShift = currentContentShift
        let startGen = scrollEventGeneration
        let generation = captureGeneration
        let bundleID = session.surface.bundleIdentifier
        let winHint = session.surface.windowBounds

        isSyncingLiveAX = true
        lastLiveAXSyncTime = CFAbsoluteTimeGetCurrent()

        Task.detached(priority: .high) { [weak self] in
            var discoveredHandles: [AXInspector.LiveScrollAreaHandle] = []
            var refreshedScrollMetrics: [AXInspector.ScrollAreaMetrics] = []
            if nativeOffsets {
                if scrollHandlesSnapshot.isEmpty && !relayOnlyLightPass {
                    discoveredHandles = AXInspector.discoverScrollAreas(
                        pid: pid,
                        bundleIdentifier: bundleID,
                        windowBoundsHint: winHint
                    )
                    refreshedScrollMetrics = discoveredHandles.map(\.initialMetrics)
                } else {
                    refreshedScrollMetrics.reserveCapacity(scrollHandlesSnapshot.count)
                    for handle in scrollHandlesSnapshot {
                        if let updated = AXInspector.refreshScrollAreaMetrics(handle) {
                            refreshedScrollMetrics.append(updated)
                        }
                    }
                }
            }

            var samples: [TargetPipeline.RelayShiftSample] = []
            var midBandCandidates: [(entry: (anchor: LiveAXAnchor, baseShift: CGPoint, lastLiveFrame: RectF), liveFrame: RectF)] = []
            var consensusShift: CGPoint? = nil
            var refreshedViewport = fallbackViewport
            var replenishedAnchors: [LiveAXAnchor] = []
            var directUpdates: [(id: String, observation: TargetPipeline.DirectAnchorObservation)] = []

            if !relayOnlyLightPass {
                samples.reserveCapacity(relaySnapshot.count)
                for entry in relaySnapshot {
                    guard let liveFrame = AXInspector.queryUnclampedLiveFrame(of: entry.anchor, viewport: fallbackViewport) else {
                        continue
                    }
                    samples.append(
                        TargetPipeline.RelayShiftSample(
                            baseShift: entry.baseShift,
                            captureFrame: entry.anchor.captureFrame,
                            liveFrame: liveFrame,
                            previousLiveFrame: entry.lastLiveFrame
                        )
                    )
                    if let vp = fallbackViewport, vp.height > 40.0 {
                        let safeMinY = vp.y + vp.height * 0.16
                        let safeMaxY = vp.y + vp.height * 0.84
                        if liveFrame.y >= safeMinY && (liveFrame.y + liveFrame.height) <= safeMaxY {
                            midBandCandidates.append((entry, liveFrame))
                        }
                    } else {
                        midBandCandidates.append((entry, liveFrame))
                    }
                }

                consensusShift = TargetPipeline.solveConsensusContentShift(
                    samples: samples,
                    previousShift: startShift
                )

                let unmovedSamples = samples.filter { sample in
                    let prev = sample.previousLiveFrame ?? sample.captureFrame
                    return hypot(sample.liveFrame.x - prev.x, sample.liveFrame.y - prev.y) <= 2.5
                }

                func survivors(for refShift: CGPoint) -> [(anchor: LiveAXAnchor, baseShift: CGPoint, liveFrame: RectF)] {
                    midBandCandidates.compactMap { item in
                        let impliedX = item.entry.baseShift.x + CGFloat(item.liveFrame.x - item.entry.anchor.captureFrame.x)
                        let impliedY = item.entry.baseShift.y + CGFloat(item.liveFrame.y - item.entry.anchor.captureFrame.y)
                        if hypot(impliedX - refShift.x, impliedY - refShift.y) >= 24.0 {
                            return nil
                        }
                        return (item.entry.anchor, item.entry.baseShift, item.liveFrame)
                    }
                }

                // Evict both stationary (0pt) and delayed-sticky (-140pt frozen right sidebar)
                // outliers whenever their implied shift diverges >= 24pt from referenceShift.
                var midBandSurvivors = survivors(for: consensusShift ?? startShift)

                let shouldReplenish: Bool
                if streamingFastPath {
                    // Only replenish mid-stream when consensusShift is confirmed from surviving leaves,
                    // never when consensusShift is nil (which would stamp stale DOM frames with speculative wheel shift).
                    shouldReplenish = (consensusShift != nil) && (midBandSurvivors.count < 2)
                } else {
                    shouldReplenish = midBandSurvivors.count < 3 || (consensusShift == nil && !unmovedSamples.isEmpty)
                }

                if shouldReplenish {
                    let centerProbes: [CGPoint] = fallbackViewport.flatMap { vp in
                        vp.isEmpty ? nil : [CGPoint(x: scrollFocusX ?? (vp.x + vp.width * 0.5), y: vp.y + vp.height * 0.5)]
                    } ?? []
                    let sampled = AXInspector.sampleViewportRelayAnchors(
                        pid: pid,
                        bundleIdentifier: bundleID,
                        probePoints: centerProbes,
                        windowBoundsHint: winHint ?? fallbackViewport,
                        scrollFocusX: scrollFocusX,
                        maxRelayAnchors: 6
                    )
                    if let vp = sampled.viewport, !vp.isEmpty {
                        refreshedViewport = vp
                    }

                    // If consensus abstained while unmoved relay leaves match freshly sampled
                    // center-column anchors at identical screen frames, the active scroll column
                    // genuinely did not move (top/bottom scroll boundary or wheel overshoot).
                    if consensusShift == nil, !unmovedSamples.isEmpty, !sampled.relayAnchors.isEmpty {
                        let verifiedUnmoved = unmovedSamples.filter { sample in
                            sampled.relayAnchors.contains { fresh in
                                abs(fresh.captureFrame.x - sample.liveFrame.x) <= 2.5 &&
                                abs(fresh.captureFrame.y - sample.liveFrame.y) <= 2.5 &&
                                abs(fresh.captureFrame.width - sample.liveFrame.width) <= 2.5 &&
                                abs(fresh.captureFrame.height - sample.liveFrame.height) <= 2.5
                            }
                        }
                        if verifiedUnmoved.count >= min(2, sampled.relayAnchors.count) {
                            let impliedX = verifiedUnmoved.map { $0.baseShift.x + CGFloat($0.liveFrame.x - $0.captureFrame.x) }.sorted()
                            let impliedY = verifiedUnmoved.map { $0.baseShift.y + CGFloat($0.liveFrame.y - $0.captureFrame.y) }.sorted()
                            let midIdx = impliedX.count / 2
                            let medX: CGFloat = (impliedX.count % 2 == 1) ? impliedX[midIdx] : (impliedX[midIdx - 1] + impliedX[midIdx]) * 0.5
                            let medY: CGFloat = (impliedY.count % 2 == 1) ? impliedY[midIdx] : (impliedY[midIdx - 1] + impliedY[midIdx]) * 0.5
                            let recovered = CGPoint(x: medX, y: medY)
                            consensusShift = recovered
                            midBandSurvivors = survivors(for: recovered)
                        }
                    }

                    if midBandSurvivors.count < 3 {
                        replenishedAnchors = sampled.relayAnchors
                    }
                }

                directUpdates.reserveCapacity(directSnapshot.count)
                for item in directSnapshot {
                    let vp = item.viewport ?? refreshedViewport
                    let obs = AXInspector.observeDirectAnchor(of: item.anchor, viewport: vp)
                    directUpdates.append((item.id, obs))
                }

                var pendingDraftDirectUpdate: (token: UUID, observation: TargetPipeline.DirectAnchorObservation)? = nil
                if let draftItem = pendingDraftDirectSnapshot {
                    let vp = draftItem.viewport ?? refreshedViewport
                    pendingDraftDirectUpdate = (draftItem.token, AXInspector.observeDirectAnchor(of: draftItem.anchor, viewport: vp))
                }

                let effectiveShift = consensusShift ?? startShift
                let finalSurvivors = midBandSurvivors
                let finalDiscovered = discoveredHandles
                let finalScrollMetrics = refreshedScrollMetrics
                let finalConsensus = consensusShift
                let finalViewport = refreshedViewport
                let finalReplenished = replenishedAnchors
                let finalDirect = directUpdates
                let finalPendingDraftDirect = pendingDraftDirectUpdate
                await MainActor.run { [weak self] in
                    self?.applyLiveAXSyncResult(
                        generation: generation,
                        pid: pid,
                        startShift: startShift,
                        startGen: startGen,
                        startScrollOffsets: startScrollOffsets,
                        discoveredHandles: finalDiscovered,
                        refreshedScrollMetrics: finalScrollMetrics,
                        consensusShift: finalConsensus,
                        effectiveShift: effectiveShift,
                        refreshedViewport: finalViewport,
                        midBandSurvivors: finalSurvivors,
                        replenishedAnchors: finalReplenished,
                        directUpdates: finalDirect,
                        pendingDraftDirectUpdate: finalPendingDraftDirect,
                        isLightScrollPass: false,
                        isStreamingFastPass: streamingFastPath
                    )
                }
                return
            }

            let finalScrollMetrics = refreshedScrollMetrics
            await MainActor.run { [weak self] in
                self?.applyLiveAXSyncResult(
                    generation: generation,
                    pid: pid,
                    startShift: startShift,
                    startGen: startGen,
                    startScrollOffsets: startScrollOffsets,
                    discoveredHandles: [],
                    refreshedScrollMetrics: finalScrollMetrics,
                    consensusShift: nil,
                    effectiveShift: startShift,
                    refreshedViewport: fallbackViewport,
                    midBandSurvivors: [],
                    replenishedAnchors: [],
                    directUpdates: [],
                    isLightScrollPass: true,
                    isStreamingFastPass: false
                )
            }
        }
    }

    private func applyLiveAXSyncResult(
        generation: UInt64,
        pid: Int32,
        startShift: CGPoint,
        startGen: UInt64,
        startScrollOffsets: [String: CGPoint],
        discoveredHandles: [AXInspector.LiveScrollAreaHandle],
        refreshedScrollMetrics: [AXInspector.ScrollAreaMetrics],
        consensusShift: CGPoint?,
        effectiveShift: CGPoint,
        refreshedViewport: RectF?,
        midBandSurvivors: [(anchor: LiveAXAnchor, baseShift: CGPoint, liveFrame: RectF)],
        replenishedAnchors: [LiveAXAnchor],
        directUpdates: [(id: String, observation: TargetPipeline.DirectAnchorObservation)],
        pendingDraftDirectUpdate: (token: UUID, observation: TargetPipeline.DirectAnchorObservation)? = nil,
        isLightScrollPass: Bool,
        isStreamingFastPass: Bool = false
    ) {
        self.isSyncingLiveAX = false
        guard isActive, !frozen, generation == captureGeneration,
              bootstrap?.permissions.accessibility != false, session?.surface.pid == pid else { return }

        var changed = false
        if !discoveredHandles.isEmpty {
            for handle in discoveredHandles {
                self.scrollAreaHandlesByID[handle.id] = handle
            }
        }
        if !refreshedScrollMetrics.isEmpty {
            for metrics in refreshedScrollMetrics {
                var resolved = metrics
                if self.scrollEventGeneration != startGen,
                   let liveOff = metrics.scrollOffset,
                   let startOff = startScrollOffsets[metrics.id],
                   let curOff = self.liveScrollMetricsByID[metrics.id]?.scrollOffset,
                   let csz = metrics.contentSize {
                    let maxX = max(0.0, Double(csz.width) - metrics.rawFrame.width)
                    let maxY = max(0.0, Double(csz.height) - metrics.rawFrame.height)
                    let adjX = min(max(0.0, Double(liveOff.x + (curOff.x - startOff.x))), maxX)
                    let adjY = min(max(0.0, Double(liveOff.y + (curOff.y - startOff.y))), maxY)
                    resolved = AXInspector.ScrollAreaMetrics(
                        id: metrics.id,
                        rawFrame: metrics.rawFrame,
                        effectiveViewport: metrics.effectiveViewport,
                        contentSize: csz,
                        scrollOffset: CGPoint(x: adjX, y: adjY)
                    )
                }
                let prev = self.liveScrollMetricsByID[resolved.id]
                if prev != resolved {
                    self.liveScrollMetricsByID[resolved.id] = resolved
                    changed = true
                }
            }
            self.bindMissingAnnotationScrollStates()
        }

        if isLightScrollPass {
            if changed {
                self.overlayPanel?.canvasView.needsDisplay = true
            }
            return
        }

        let inFlightDX = (self.scrollEventGeneration == startGen) ? 0.0 : (self.currentContentShift.x - startShift.x)
        let inFlightDY = (self.scrollEventGeneration == startGen) ? 0.0 : (self.currentContentShift.y - startShift.y)

        if let vp = refreshedViewport, !vp.isEmpty {
            if let matched = self.smallestContainingScrollArea(for: vp, in: self.liveScrollMetricsByID) {
                self.activeScrollViewport = matched.effectiveViewport
            } else {
                self.activeScrollViewport = vp
            }
        }

        if isStreamingFastPass && consensusShift == nil {
            // Browser AX cache has not caught up to the newest wheel delta yet;
            // preserve existing relay pool and speculative direct deltas untouched.
            if changed {
                self.overlayPanel?.canvasView.needsDisplay = true
            }
            return
        }

        let activeWheelMotion = isStreamingFastPass
            && (ProcessInfo.processInfo.systemUptime - self.lastWheelScrollUptime < 0.065)

        if let consensusShift {
            if abs(consensusShift.x) >= 6.0 {
                self.hasConfirmedHorizontalScroll = true
            }
            var adjusted = CGPoint(x: consensusShift.x + inFlightDX, y: consensusShift.y + inFlightDY)
            if activeWheelMotion {
                // During active trackpad streaming, immediately advance if the browser scrolled
                // faster than raw wheel points, while avoiding 1-2 frame backward twitch if
                // Chromium's AX cache lags behind the newest wheel tick.
                if self.lastWheelDeltaY < -0.5,
                   adjusted.y > self.currentContentShift.y,
                   (adjusted.y - self.currentContentShift.y) <= 96.0 {
                    adjusted.y = self.currentContentShift.y
                } else if self.lastWheelDeltaY > 0.5,
                          adjusted.y < self.currentContentShift.y,
                          (self.currentContentShift.y - adjusted.y) <= 96.0 {
                    adjusted.y = self.currentContentShift.y
                }
            }
            if abs(self.currentContentShift.x - adjusted.x) > 0.4 ||
                abs(self.currentContentShift.y - adjusted.y) > 0.4 {
                self.currentContentShift = adjusted
                changed = true
            }
        }

        let canMergeReplenished = !replenishedAnchors.isEmpty
            && (!isStreamingFastPass || consensusShift != nil)
            && (self.scrollEventGeneration == startGen || hypot(inFlightDX, inFlightDY) <= 16.0)
        // Only a settled full pass can retire every relay. Keeping a pool
        // of dead elements indefinitely suppresses viewport image recovery.
        let settled = !isStreamingFastPass && scrollEventGeneration == startGen
        if !midBandSurvivors.isEmpty || canMergeReplenished || settled {
            self.scrollRelayPool = midBandSurvivors.map {
                RelayLeafEntry(anchor: $0.anchor, baseContentShift: $0.baseShift, lastLiveFrame: $0.liveFrame)
            }
            if canMergeReplenished {
                let mergeBase = (self.scrollEventGeneration == startGen)
                    ? effectiveShift
                    : CGPoint(x: effectiveShift.x + inFlightDX, y: effectiveShift.y + inFlightDY)
                self.mergeRelayAnchors(replenishedAnchors, baseShift: mergeBase, maxCount: 6)
            }
        }
        if self.scrollRelayPool.count < 2 && self.scrollEventGeneration != startGen {
            self.enqueueAXSync(after: 0.05)
        }

        var newlyDetached = false
        for update in directUpdates {
            guard var state = self.liveAnchorsByAnnotationID[update.id],
                  let directAnchor = state.directAnchor else { continue }
            let usesContainer = self.usesNativeScrollAreaOffsets && state.scrollAreaID != nil && state.captureScrollOffset != nil
            let currentShift = self.currentShiftForState(state)
            let observationShift: CGPoint
            if usesContainer {
                observationShift = currentShift
            } else if let consensusShift {
                observationShift = CGPoint(
                    x: consensusShift.x + inFlightDX,
                    y: consensusShift.y + inFlightDY
                )
            } else {
                observationShift = currentShift
            }
            let expectedShift: CGPoint
            if usesContainer {
                expectedShift = currentShift
            } else if let consensusShift {
                expectedShift = CGPoint(
                    x: consensusShift.x - state.captureContentShift.x,
                    y: consensusShift.y - state.captureContentShift.y
                )
            } else {
                expectedShift = CGPoint(
                    x: currentShift.x - state.captureContentShift.x,
                    y: currentShift.y - state.captureContentShift.y
                )
            }
            let nextTracking = TargetPipeline.stepDirectAnchorTracking(
                state: state.tracking,
                observation: update.observation,
                captureFrame: directAnchor.captureFrame,
                currentShift: currentShift,
                expectedShift: expectedShift,
                inFlightDelta: CGPoint(x: inFlightDX, y: inFlightDY),
                usesContainerOffset: usesContainer,
                observationShift: observationShift,
                captureContentShift: state.captureContentShift
            )
            if nextTracking != state.tracking {
                if !state.tracking.isDirectAnchorDetached && nextTracking.isDirectAnchorDetached {
                    newlyDetached = true
                }
                if !nextTracking.isCurrentlyStationary,
                   let dx = nextTracking.lastDirectDelta?.x,
                   abs(dx) >= 6.0 {
                    self.hasConfirmedHorizontalScroll = true
                }
                state.tracking = nextTracking
                self.liveAnchorsByAnnotationID[update.id] = state
                changed = true
            }
        }

        if let draftUpdate = pendingDraftDirectUpdate,
           var draftState = self.pendingDraftAnchorsByToken[draftUpdate.token],
           let directAnchor = draftState.directAnchor {
            let usesContainer = self.usesNativeScrollAreaOffsets && draftState.scrollAreaID != nil && draftState.captureScrollOffset != nil
            let currentShift = self.currentShiftForState(draftState)
            let observationShift: CGPoint
            if usesContainer {
                observationShift = currentShift
            } else if let consensusShift {
                observationShift = CGPoint(
                    x: consensusShift.x + inFlightDX,
                    y: consensusShift.y + inFlightDY
                )
            } else {
                observationShift = currentShift
            }
            let expectedShift: CGPoint
            if usesContainer {
                expectedShift = currentShift
            } else if let consensusShift {
                expectedShift = CGPoint(
                    x: consensusShift.x - draftState.captureContentShift.x,
                    y: consensusShift.y - draftState.captureContentShift.y
                )
            } else {
                expectedShift = CGPoint(
                    x: currentShift.x - draftState.captureContentShift.x,
                    y: currentShift.y - draftState.captureContentShift.y
                )
            }
            let nextTracking = TargetPipeline.stepDirectAnchorTracking(
                state: draftState.tracking,
                observation: draftUpdate.observation,
                captureFrame: directAnchor.captureFrame,
                currentShift: currentShift,
                expectedShift: expectedShift,
                inFlightDelta: CGPoint(x: inFlightDX, y: inFlightDY),
                usesContainerOffset: usesContainer,
                observationShift: observationShift,
                captureContentShift: draftState.captureContentShift
            )
            if nextTracking != draftState.tracking {
                draftState.tracking = nextTracking
                self.pendingDraftAnchorsByToken[draftUpdate.token] = draftState
                changed = true
            }
        }

        if changed {
            self.overlayPanel?.canvasView.needsDisplay = true
        }
        if newlyDetached {
            self.attemptRelocateDetachedAnnotations()
        }
    }

    private func captureDraftLiveAnchors(
        token: UUID,
        clickShift: CGPoint,
        at cgPoint: CGPoint,
        rectHint: RectF? = nil,
        surface: TargetSurfaceContext,
        fallbackViewport: RectF?,
        isRegionTarget: Bool = false
    ) async {
        guard !Task.isCancelled else { return }
        let draftShift = clickShift
        guard bootstrap?.permissions.accessibility != false, let pid = surface.pid else {
            pendingDraftAnchorsByToken[token] = AnnotationLiveAnchorState(
                directAnchor: nil,
                captureContentShift: draftShift,
                viewport: fallbackViewport ?? activeScrollViewport
            )
            return
        }
        let nativeOffsets = surface.surfaceKind != .webBrowser
        let bundleID = surface.bundleIdentifier
        let winHint = surface.windowBounds
        let probes = rectHint.map(Self.probePoints(for:)) ?? [cgPoint]
        let targetRect = rectHint ?? RectF(x: cgPoint.x, y: cgPoint.y, width: 1, height: 1)
        let existingHandle = nativeOffsets
            ? scrollAreaForPin(targetRect).flatMap { scrollAreaHandlesByID[$0.id] }
            : nil
        let focusX = lastScrollLocationCG.map { Double($0.x) } ?? Double(cgPoint.x)
        let (sample, discoveredHandles, refreshedMatched) = await Task.detached(priority: .high) {
            let s = AXInspector.sampleViewportRelayAnchors(
                pid: pid,
                bundleIdentifier: bundleID,
                probePoints: probes,
                windowBoundsHint: winHint ?? fallbackViewport,
                targetBoundsHint: rectHint,
                scrollFocusX: focusX,
                isRegionTarget: isRegionTarget,
                maxRelayAnchors: 6
            )
            guard nativeOffsets else {
                return (s, [AXInspector.LiveScrollAreaHandle](), nil as AXInspector.ScrollAreaMetrics?)
            }
            if let existingHandle {
                return (s, [AXInspector.LiveScrollAreaHandle](), AXInspector.refreshScrollAreaMetrics(existingHandle))
            }
            let handles = AXInspector.discoverScrollAreas(
                pid: pid,
                bundleIdentifier: bundleID,
                windowBoundsHint: winHint
            )
            return (s, handles, nil as AXInspector.ScrollAreaMetrics?)
        }.value
        guard !Task.isCancelled, bootstrap?.permissions.accessibility != false else { return }
        if !discoveredHandles.isEmpty {
            for handle in discoveredHandles {
                scrollAreaHandlesByID[handle.id] = handle
                liveScrollMetricsByID[handle.id] = handle.initialMetrics
            }
            bindMissingAnnotationScrollStates()
        }
        if let refreshedMatched {
            liveScrollMetricsByID[refreshedMatched.id] = refreshedMatched
        }
        let matchedSA = nativeOffsets ? scrollAreaForPin(targetRect) : nil
        let isHeader = nativeOffsets && (matchedSA.map { isInOccludedTopHeaderBand(targetRect, of: $0) } ?? false)
        let bindableSA = (nativeOffsets && !isHeader) ? matchedSA.flatMap { scrollAreaHasScrollableRange($0) ? $0 : nil } : nil
        let resolvedViewport = isHeader
            ? (winHint ?? fallbackViewport ?? activeScrollViewport)
            : (matchedSA?.effectiveViewport ?? sample.viewport ?? fallbackViewport ?? activeScrollViewport)
        if let matchedSA {
            activeScrollViewport = matchedSA.effectiveViewport
        } else if let vp = sample.viewport, !vp.isEmpty {
            activeScrollViewport = vp
        }
        if !sample.relayAnchors.isEmpty {
            mergeRelayAnchors(sample.relayAnchors, baseShift: currentContentShift, maxCount: 6)
        }
        var tracking = TargetPipeline.DirectAnchorTrackingState()
        if isHeader {
            tracking.isOccludedHeaderChrome = true
            tracking.lastDirectDelta = .zero
            tracking.lastDirectObservationShift = (bindableSA != nil) ? .zero : draftShift
        }
        pendingDraftAnchorsByToken[token] = AnnotationLiveAnchorState(
            directAnchor: sample.directAnchor,
            captureContentShift: draftShift,
            viewport: resolvedViewport,
            tracking: tracking,
            scrollAreaID: bindableSA?.id,
            captureScrollOffset: bindableSA?.scrollOffset,
            captureScrollAreaOrigin: bindableSA?.rawFrame.cgRect.origin
        )
    }

    private func attemptRelocateDetachedAnnotations() {
        guard isActive, !frozen, bootstrap?.permissions.accessibility != false,
              let session,
              let pid = session.surface.pid else {
            return
        }
        let defaultViewport = activeScrollViewport ?? bootstrap?.warmUp?.webArea?.frame ?? activeTargetWindowBounds
        let candidates: [(id: String, target: TargetElementMeta, projectedTarget: RectF, viewport: RectF?)] = session.annotations.compactMap { ann in
            guard let state = liveAnchorsByAnnotationID[ann.id],
                  !state.tracking.isOccludedHeaderChrome,
                  !state.tracking.isCurrentlyStationary,
                  (state.tracking.isDirectAnchorDetached || state.directAnchor == nil),
                  let target = ann.targets.first else {
                return nil
            }
            let fallbackBase = ann.frameId.flatMap { frameContentShifts[$0] } ?? .zero
            let delta = projectedDeltaCG(for: state, fallbackBaseShift: fallbackBase)
            let dx = Double(delta.x)
            let dy = Double(delta.y)
            let projected = TargetPipeline.offsetRect(ann.bounds, dx: dx, dy: dy)
            let vp = state.viewport ?? defaultViewport
            guard TargetPipeline.classifyProjectedVisibility(projectedBounds: projected, viewport: vp) == .visible else {
                return nil
            }
            let projectedTarget = TargetPipeline.offsetRect(target.screenRect, dx: dx, dy: dy)
            return (ann.id, target, projectedTarget, vp)
        }
        guard !candidates.isEmpty else { return }
        let bundleID = session.surface.bundleIdentifier
        let winBounds = session.surface.windowBounds

        Task.detached(priority: .utility) { [weak self] in
            var relocated: [(id: String, anchor: LiveAXAnchor, delta: CGPoint)] = []
            for item in candidates.prefix(8) {
                if let anchor = AXInspector.relocateElement(
                    matching: item.target,
                    pid: pid,
                    bundleIdentifier: bundleID,
                    windowBoundsHint: winBounds,
                    expectedRectHint: item.projectedTarget
                ) {
                    let obs = AXInspector.observeDirectAnchor(of: anchor, viewport: item.viewport)
                    let resolvedDelta: CGPoint?
                    switch obs {
                    case .unclampedInViewport(let live):
                        resolvedDelta = CGPoint(
                            x: CGFloat(live.x - item.target.screenRect.x),
                            y: CGFloat(live.y - item.target.screenRect.y)
                        )
                    case .topClipped(let raw):
                        resolvedDelta = CGPoint(
                            x: CGFloat(raw.x - item.target.screenRect.x),
                            y: CGFloat((raw.y + raw.height) - (item.target.screenRect.y + item.target.screenRect.height))
                        )
                    case .bottomClipped(let raw):
                        resolvedDelta = CGPoint(
                            x: CGFloat(raw.x - item.target.screenRect.x),
                            y: CGFloat(raw.y - item.target.screenRect.y)
                        )
                    case .exitedAboveViewport, .exitedBelowViewport, .detachedOrIndeterminate:
                        resolvedDelta = nil
                    }
                    if let resolvedDelta {
                        relocated.append((item.id, anchor, resolvedDelta))
                    }
                }
            }
            guard !relocated.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isActive, self.session?.surface.pid == pid else { return }
                for item in relocated {
                    guard var state = self.liveAnchorsByAnnotationID[item.id] else { continue }
                    state.directAnchor = item.anchor
                    state.tracking.isDirectAnchorDetached = false
                    state.tracking.lastDirectDelta = item.delta
                    state.tracking.lastDirectObservationShift = self.currentShiftForState(state)
                    self.liveAnchorsByAnnotationID[item.id] = state
                }
                self.overlayPanel?.canvasView.needsDisplay = true
            }
        }
    }

    private func handleLivePassThroughInteraction() {
        hoverQueue.invalidate()
        if hoveredElement != nil {
            hoveredElement = nil
            overlayPanel?.canvasView.needsDisplay = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
            Task { @MainActor [weak self] in
                self?.checkLiveViewportDriftIfNeeded()
            }
        }
    }

    // MARK: - Live scrolling without a modifying event tap

    private struct WheelSample: Sendable {
        let phase: CGScrollPhase?
        let momentum: CGMomentumScrollPhase
        let dx: Double
        let dy: Double

        init(_ event: NSEvent) {
            if !event.hasPreciseScrollingDeltas, let cg = event.cgEvent {
                self = WheelSample(cg)
                return
            }
            if event.phase.contains(.cancelled) { phase = .cancelled }
            else if event.phase.contains(.ended) { phase = .ended }
            else if event.phase.contains(.began) { phase = .began }
            else if event.phase.contains(.mayBegin) { phase = .mayBegin }
            else if !event.phase.isEmpty { phase = .changed }
            else { phase = nil }
            if event.momentumPhase.contains(.began) { momentum = .begin }
            else if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { momentum = .end }
            else if !event.momentumPhase.isEmpty { momentum = .continuous }
            else { momentum = .none }
            let factor = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            dx = event.scrollingDeltaX * factor
            dy = event.scrollingDeltaY * factor
        }

        init(_ event: CGEvent) {
            let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
            let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
            phase = CGScrollPhase(rawValue: UInt32(truncatingIfNeeded: scrollPhase))
            momentum = CGMomentumScrollPhase(rawValue: UInt32(truncatingIfNeeded: momentumPhase)) ?? .none
            let x = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
            let y = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            if x == 0, y == 0, event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 {
                dx = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) * 10
                dy = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * 10
            } else {
                dx = x
                dy = y
            }
        }
    }

    func reconcileLiveWheelMonitor() {
        guard isActive, !frozen, !hasWorkingMouseTap, overlayPanel?.isVisible == true else {
            removeLiveWheelMonitor()
            return
        }
        guard liveWheelMonitor == nil else { return }
        liveWheelMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            // AppKit runs monitor callbacks on the main thread. A global monitor
            // gets copies for other apps only, never the wheel captured locally.
            MainActor.assumeIsolated {
                guard let self, self.liveWheelMonitor != nil else { return }
                self.observeExternalWheel(event)
            }
        }
    }

    func removeLiveWheelMonitor() {
        if let monitor = liveWheelMonitor {
            NSEvent.removeMonitor(monitor)
            liveWheelMonitor = nil
        }
        restoreCanvasAfterWheel()
    }

    // The frontmost PID and the target's rectangle are insufficient when the
    // user raises a second window of the same browser in Interact. Ask AppKit
    // once at gesture selection, never again during its movement or momentum.
    var windowNumberBelowCanvas: @MainActor (CGPoint, NSWindow) -> Int = { point, overlay in
        guard overlay.isVisible else { return 0 }
        return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: overlay.windowNumber)
    }

    private func matchesTargetWindow(at locationCG: CGPoint) -> Bool {
        guard let overlay = overlayPanel, let expected = session?.surface.windowID,
              expected != kCGNullWindowID else { return true }
        let actual = windowNumberBelowCanvas(AXInspector.cgToAppKit(point: locationCG), overlay)
        // Retain the bounds-based route when the window server has no answer.
        return actual <= 0 || actual == Int(expected)
    }

    private func wheelIsOverTarget(at locationCG: CGPoint) -> Bool {
        guard let overlay = overlayPanel,
              frontmostExternalPID == nil || frontmostExternalPID == session?.surface.pid else { return false }
        if let bounds = activeTargetWindowBounds, !bounds.isEmpty, !bounds.cgRect.contains(locationCG) {
            return false
        }
        let point = AXInspector.cgToAppKit(point: locationCG)
        guard overlay.frame.contains(point), overlay.screen?.visibleFrame.contains(point) != false else { return false }
        return !NSApp.windows.contains { window in
            window !== overlay && window.isVisible && !window.ignoresMouseEvents &&
                window.level.rawValue >= overlay.level.rawValue && window.frame.contains(point)
        }
    }

    private var canYieldCanvas: Bool {
        isCapturingInput && !frozen && !isActivating && !hasWorkingMouseTap &&
            !isTapTrackingPointer && overlayPanel?.canvasView.isTrackingPointer == false &&
            ReticleTheme.popupMenuDepth == 0 && !isBlockedByTransientShieldApp()
    }

    func canvasTouchCountChanged(_ count: Int, pointer: CGPoint) {
        guard count == 2 else {
            if wheelHandoff?.source == .contact { restoreCanvasAfterWheel() }
            return
        }
        guard wheelHandoff == nil, canYieldCanvas,
              wheelIsOverTarget(at: AXInspector.appKitToCG(point: pointer)) else { return }
        wheelTarget = .pending
        beginWheelHandoff(.contact, pointer: pointer, timeout: 1.25)
    }

    func canvasTouchSequenceCancelled() {
        guard wheelHandoff?.source == .contact else { return }
        // Bridge recognition to the first wheel event, but never leave a
        // cancelled two-finger tap transparent until the full timeout.
        wheelHandoff?.deadline = ProcessInfo.processInfo.systemUptime + 0.08
    }

    /// Mirrors the Option bypass on the event-tap path. A deliberate hold
    /// works before the first tick even on devices without gesture phases.
    func setOptionPassThrough(_ held: Bool) {
        guard held else {
            if wheelHandoff?.source == .option { restoreCanvasAfterWheel() }
            return
        }
        guard canYieldCanvas, !isComposerVisible else { return }
        beginWheelHandoff(.option, pointer: .zero, timeout: .infinity)
    }

    /// Only subsequent events can reach the app underneath. A trackpad normally
    /// sends mayBegin before movement. A mouse's first discrete tick can already
    /// belong to this canvas, so never count or synthesize that tick.
    func handleCanvasWheel(_ event: NSEvent, at locationCG: CGPoint) {
        guard canYieldCanvas, wheelHandoff?.source != .option, wheelIsOverTarget(at: locationCG) else { return }
        if !event.phase.contains(.ended), event.momentumPhase.isEmpty { wheelTarget = .pending }
        // A changed phase reaching us means AppKit already assigned this
        // gesture to the overlay. Offer an early bypass just once per target.
        if !showedWheelHint, event.phase.contains(.changed), event.momentumPhase.isEmpty,
           abs(event.scrollingDeltaY) + abs(event.scrollingDeltaX) > 0, !isComposerVisible,
           toastDismissWorkItem == nil {
            showedWheelHint = true
            showTransientBanner("Hold ⌥ before scrolling to keep your tool selected", tone: .neutral, duration: 4)
        }
        updateWheelHandoff(for: event, at: locationCG)
    }

    func observeExternalWheel(_ event: NSEvent) {
        guard isActive, !frozen, !isActivating, !hasWorkingMouseTap,
              event.type == .scrollWheel else { return }
        // Global events have screen coordinates. Prefer AppKit's precise
        // trackpad deltas even when Quartz exposes only integer point fields.
        let location = event.cgEvent?.location ?? AXInspector.appKitToCG(point: event.locationInWindow)
        _ = handleMouseTapEvent(
            type: .scrollWheel, locationCG: location, flags: [], wheel: WheelSample(event)
        )
        guard let handoff = wheelHandoff, handoff.source != .option else { return }
        if case .inside = wheelTarget {
            updateWheelHandoff(for: event, at: location)
        } else {
            restoreCanvasAfterWheel()
        }
    }

    private func updateWheelHandoff(for event: NSEvent, at locationCG: CGPoint) {
        // After the first momentum event macOS owns the rest of the fling.
        // Capture clicks again immediately, even while the document coasts.
        if !event.momentumPhase.isEmpty || event.phase.contains(.cancelled) {
            restoreCanvasAfterWheel()
            return
        }
        // Two fingers can rest before scrolling. Give .mayBegin its own
        // timeout until .began selects the receiving view. Pointer movement,
        // cancellation and the end of the gesture still reclaim the canvas.
        let delay: TimeInterval
        if event.phase.contains(.ended) { delay = 0.03 }
        else if event.phase.contains(.mayBegin) { delay = 1.25 }
        else { delay = 0.10 }
        if wheelHandoff == nil {
            guard !event.phase.contains(.ended),
                  !event.phase.isEmpty || event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
        }
        beginWheelHandoff(.wheel, pointer: AXInspector.cgToAppKit(point: locationCG), timeout: delay)
    }

    private func beginWheelHandoff(_ source: WheelSource, pointer: CGPoint, timeout: TimeInterval) {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        if wheelHandoff != nil {
            wheelHandoff?.source = source
            wheelHandoff?.deadline = deadline
            return
        }
        overlayPanel?.ignoresMouseEvents = true
        // A transparent panel receives no mouseMoved events. During this brief
        // interval, reclaim clicks when the pointer leaves the scroll location.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                let pointer = self.overlayPanel?.isVisible == true ? NSEvent.mouseLocation : nil
                self.checkWheelHandoff(pointerAppKit: pointer, optionHeld: NSEvent.modifierFlags.contains(.option))
            }
        }
        wheelHandoff = WheelHandoff(source: source, timer: timer, deadline: deadline, pointer: pointer)
        RunLoop.main.add(timer, forMode: .common)
    }

    func checkWheelHandoff(pointerAppKit: CGPoint?, optionHeld: Bool = false,
                           now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let handoff = wheelHandoff else { return }
        if handoff.source == .option {
            if !optionHeld { restoreCanvasAfterWheel() }
            return
        }
        let moved = pointerAppKit.map { hypot($0.x - handoff.pointer.x, $0.y - handoff.pointer.y) > 3 } ?? false
        if moved || now >= handoff.deadline {
            restoreCanvasAfterWheel()
        }
    }

    private func restoreCanvasAfterWheel() {
        guard let handoff = wheelHandoff else { return }
        handoff.timer.invalidate()
        wheelHandoff = nil
        overlayPanel?.ignoresMouseEvents = isPassThrough || (!frozen && hasWorkingMouseTap)
    }

    private func updateCanvasInputInterception() {
        restoreCanvasAfterWheel()
        // Changing tools only changes click interception. Momentum still
        // belongs to the original document until it ends.
        if frozen || !isActive { wheelTarget = .pending }
        guard let canvasPanel = overlayPanel else { return }
        canvasPanel.canvasView.allowedTouchTypes = isCapturingInput && !frozen && !hasWorkingMouseTap ? [.indirect] : []
        if isPassThrough {
            canvasPanel.ignoresMouseEvents = true
            canvasPanel.backgroundColor = .clear
        } else if frozen {
            canvasPanel.ignoresMouseEvents = false
            canvasPanel.backgroundColor = (bootstrap?.frozenImage != nil)
                ? .clear
                : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.01)
        } else if hasWorkingMouseTap {
            canvasPanel.ignoresMouseEvents = true
            canvasPanel.backgroundColor = .clear
        } else {
            canvasPanel.ignoresMouseEvents = false
            canvasPanel.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.01)
        }
        canvasPanel.invalidateCursorRects(for: canvasPanel.canvasView)
        reconcileLiveWheelMonitor()
    }

    // Both periodic drift checks and per-pin captures go through the same
    // consent gate. Only a new overlay may retry after an explicit refusal.
    var captureLiveDisplay: @MainActor (FrontmostWindowInfo?) async throws -> ScreenCaptureResult = { window in
        try await ScreenCapture.captureDisplay(targetWindow: window)
    }

    func captureLiveFrame(forDrift: Bool = false) async -> ScreenCaptureResult? {
        guard isActive, !isActivating, !frozen, !Task.isCancelled,
              let current = bootstrap, current.captureSuspension == nil else { return nil }
        if forDrift && (current.captureError != nil || pendingDraft != nil || draftEnrichmentTask != nil) {
            return nil
        }
        let generation = captureGeneration
        let frameID = currentFrameID
        let target = current.surface.pid.map { pid in
            FrontmostWindowInfo(
                appName: current.surface.appName,
                bundleIdentifier: current.surface.bundleIdentifier,
                pid: pid,
                windowTitle: current.surface.windowTitle,
                windowID: current.surface.windowID,
                windowBounds: current.surface.windowBounds
            )
        }

        do {
            let frame = try await captureLiveDisplay(target)
            guard generation == captureGeneration, !Task.isCancelled, bootstrap?.captureSuspension == nil,
                  !forDrift || (frameID == currentFrameID && pendingDraft == nil) else { return nil }
            return frame
        } catch {
            guard generation == captureGeneration, bootstrap?.captureSuspension == nil else { return nil }
            let failure = error as? ScreenCaptureError ?? .captureFailed(error.localizedDescription)
            // A concurrent decline is authoritative even if the draft closed.
            if !failure.suspendsCapture {
                guard !Task.isCancelled, !forDrift || (frameID == currentFrameID && pendingDraft == nil) else {
                    return nil
                }
            }
            bootstrap?.recordCaptureFailure(failure)
            currentFrameID = nil
            let banner = basePermissionBanner(for: bootstrap?.permissions)
            setPersistentBanner(banner.message, tone: banner.tone)
            syncUIState()
            return nil
        }
    }

    private func isDifferentTargetWindow(
        _ candidate: FrontmostWindowInfo,
        from surface: TargetSurfaceContext
    ) -> Bool {
        guard let activePID = surface.pid else { return false }
        if candidate.pid != activePID {
            return true
        }
        if let activeWinID = surface.windowID,
           let candWinID = candidate.windowID,
           candWinID != activeWinID {
            if let b = candidate.windowBounds, b.width < 520, b.height < 520 {
                return false
            }
            return true
        }
        return false
    }

    private func validIntersectingTarget(
        _ candidate: TargetElementMeta?,
        rectCG: RectF,
        minOverlapFraction: Double? = nil
    ) -> TargetElementMeta? {
        guard let candidate else { return nil }
        if let role = candidate.role, AXInspector.rootContainerRoles.contains(role) {
            return nil
        }
        let inter = candidate.screenRect.cgRect.intersection(rectCG.cgRect)
        guard !inter.isNull, inter.width >= 4.0, inter.height >= 4.0 else {
            return nil
        }
        if let minFraction = minOverlapFraction {
            let rectArea = max(1.0, rectCG.width * rectCG.height)
            let interArea = Double(inter.width * inter.height)
            guard interArea / rectArea >= minFraction else {
                return nil
            }
        }
        return candidate
    }

    private func installLiveViewportWatcher() {
        removeLiveViewportWatcher()
        let timer = Timer(timeInterval: 0.45, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshInputAccess()
                self?.checkLiveViewportDriftIfNeeded()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveViewportWatchTimer = timer
    }

    private func removeLiveViewportWatcher() {
        liveViewportWatchTimer?.invalidate()
        liveViewportWatchTimer = nil
        cancelViewportDriftCapture()
    }

    private func cancelViewportDriftCapture() {
        viewportDriftTask?.cancel()
        viewportDriftTask = nil
    }

    private func scheduleBrowserTabPoll(after delay: TimeInterval = 0.08) {
        guard isActive, !frozen, session?.surface.surfaceKind == .webBrowser else { return }
        browserTabPollWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.browserTabPollWorkItem = nil
                self?.pollActiveBrowserTabIfNeeded()
            }
        }
        browserTabPollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func pollActiveBrowserTabIfNeeded() {
        guard isActive,
              !frozen,
              !isActivating,
              !isTapTrackingPointer,
              !isPollingBrowserTab,
              let currentSession = session,
              currentSession.surface.surfaceKind == .webBrowser,
              let pid = currentSession.surface.pid,
              bootstrap?.permissions.accessibility == true else {
            return
        }
        isPollingBrowserTab = true
        let capturedSessionID = currentSession.id
        let bundleID = currentSession.surface.bundleIdentifier
        let winHint = currentSession.surface.windowBounds
        Task.detached(priority: .utility) { [weak self] in
            let probed = AXInspector.probeActiveWebTab(
                pid: pid,
                bundleIdentifier: bundleID,
                windowBoundsHint: winHint
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isPollingBrowserTab = false
                guard self.isActive,
                      !self.frozen,
                      !self.isActivating,
                      let liveSession = self.session,
                      liveSession.id == capturedSessionID,
                      liveSession.surface.pid == pid else {
                    return
                }
                self.applyBrowserProbe(probed.webArea, windowTitle: probed.windowTitle, windowBounds: probed.windowBounds)
            }
        }
    }

    public func checkBrowserTabSwitchForTesting() async {
        guard isActive,
              !frozen,
              let currentSession = session,
              currentSession.surface.surfaceKind == .webBrowser,
              let pid = currentSession.surface.pid else {
            return
        }
        let bundleID = currentSession.surface.bundleIdentifier
        let winHint = currentSession.surface.windowBounds
        let probed = await Task.detached(priority: .high) {
            AXInspector.probeActiveWebTab(
                pid: pid,
                bundleIdentifier: bundleID,
                windowBoundsHint: winHint
            )
        }.value
        guard session?.id == currentSession.id, session?.surface.pid == pid else { return }
        applyBrowserProbe(probed.webArea, windowTitle: probed.windowTitle, windowBounds: probed.windowBounds)
    }

    func applyBrowserProbe(_ document: WebAreaAXContext?, windowTitle: String?, windowBounds: RectF?) {
        guard isActive, !frozen, !isActivating, !isTapTrackingPointer,
              let current = session?.surface, current.surfaceKind == .webBrowser,
              let document, document.hasWebArea else { return }
        let switched = SessionSyncPolicy.didSwitchWebTab(
            from: current,
            probedURL: document.url,
            probedPageTitle: document.pageTitle,
            probedWindowTitle: windowTitle,
            probedHasWebArea: document.hasWebArea
        )
        let url = document.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let foundURL = (current.web?.url ?? "").isEmpty && !url.isEmpty
        guard switched || foundURL else { return }
        // AX probes the focused window of a process. It may be another
        // browser window, even while the original window is still visible.
        if let bounds = windowBounds?.cgRect, !bounds.isEmpty,
           !matchesTargetWindow(at: CGPoint(x: bounds.midX, y: bounds.midY)) { return }
        if switched {
            handleDetectedWebTabSwitch(
                probedWebArea: document, probedWindowTitle: windowTitle, probedWindowBounds: windowBounds
            )
        } else {
            var upgraded = current
            upgraded.web = WebPageMeta(
                url: url, pageTitle: document.pageTitle ?? current.web?.pageTitle ?? windowTitle,
                browserBundleID: current.bundleIdentifier, cdpConnected: current.web?.cdpConnected ?? false
            )
            if let title = windowTitle, !title.isEmpty {
                upgraded.windowTitle = title
            }
            applySurfaceToActiveSession(upgraded)
        }
    }

    private func handleDetectedWebTabSwitch(
        probedWebArea: WebAreaAXContext?,
        probedWindowTitle: String?,
        probedWindowBounds: RectF?
    ) {
        guard isActive, let current = session else { return }
        captureGeneration &+= 1
        isActivating = false

        let oldKey = windowSessionKey(for: current.surface)
        sessionCacheByWindowKey[oldKey] = current
        scrollStateByWindowKey[oldKey] = WindowScrollState(
            contentShift: currentContentShift,
            viewport: activeScrollViewport,
            relayPool: scrollRelayPool,
            anchorsByAnnotationID: liveAnchorsByAnnotationID,
            frameContentShifts: frameContentShifts,
            scrollAreaHandlesByID: scrollAreaHandlesByID,
            scrollMetricsByID: liveScrollMetricsByID,
            hasConfirmedHorizontalScroll: hasConfirmedHorizontalScroll
        )
        if hasUnpersistedSessionChanges { persistSessionContext(current) }

        cancelLiveAXSyncWorkItems()
        cancelCaptureWork()
        suppressPopoverCloseReactivationUntil = CFAbsoluteTimeGetCurrent() + 0.20
        popoverPanel?.closeComposer()
        pendingDraft = nil
        pendingDraftPinNumber = nil
        activeAnnotationID = nil
        hoveredElement = nil
        hoveredPinAnnotationID = nil
        hoverQueue.invalidate()
        multiSelectedEntries = []
        recentFrameImages.removeAll()
        currentFrameID = nil
        liveCanvasScrolledSinceCapture = false

        var newSurface = current.surface
        if let title = probedWindowTitle, !title.isEmpty {
            newSurface.windowTitle = title
        } else if let pTitle = probedWebArea?.pageTitle, !pTitle.isEmpty {
            newSurface.windowTitle = pTitle
        }
        if let wb = probedWindowBounds, !wb.isEmpty {
            newSurface.windowBounds = wb
        }
        newSurface.viewContext = nil
        newSurface.web = WebPageMeta(
            url: probedWebArea?.url,
            pageTitle: probedWebArea?.pageTitle ?? probedWindowTitle,
            browserBundleID: current.surface.bundleIdentifier,
            cdpConnected: false
        )

        let resolvedViewport = probedWebArea?.frame ?? newSurface.windowBounds ?? activeScrollViewport
        if var updatedBootstrap = bootstrap {
            updatedBootstrap.surface = newSurface
            updatedBootstrap.frozenImage = nil
            if var wu = updatedBootstrap.warmUp {
                wu.windowTitle = newSurface.windowTitle
                wu.windowBounds = newSurface.windowBounds
                wu.viewContext = nil
                wu.webArea = probedWebArea
                wu.cachedElements = []
                updatedBootstrap.warmUp = wu
            } else if let pid = newSurface.pid {
                updatedBootstrap.warmUp = AXWarmUpSnapshot(
                    pid: pid,
                    windowTitle: newSurface.windowTitle,
                    windowBounds: newSurface.windowBounds,
                    webArea: probedWebArea
                )
            }
            self.bootstrap = updatedBootstrap
        }

        let newKey = windowSessionKey(for: newSurface)
        wheelTarget = .pending
        if let savedScroll = scrollStateByWindowKey[newKey] {
            self.currentContentShift = savedScroll.contentShift
            self.activeScrollViewport = resolvedViewport ?? savedScroll.viewport
            self.scrollRelayPool = savedScroll.relayPool
            self.liveAnchorsByAnnotationID = savedScroll.anchorsByAnnotationID
            self.frameContentShifts = savedScroll.frameContentShifts
            self.scrollAreaHandlesByID = savedScroll.scrollAreaHandlesByID
            self.liveScrollMetricsByID = savedScroll.scrollMetricsByID
            self.hasConfirmedHorizontalScroll = savedScroll.hasConfirmedHorizontalScroll
            self.lastWheelDeltaY = 0
            self.scrollEventGeneration &+= 1
        } else {
            self.resetScrollTrackingState(viewport: resolvedViewport)
        }
        self.bootstrapWarmUpShift = self.currentContentShift

        let tabSnapshot = try? store.readSnapshot()
        if var cached = sessionCacheByWindowKey[newKey] {
            if pendingEdits[cached.id] == nil,
               let stored = tabSnapshot?.sessions.first(where: { $0.id == cached.id }) {
                cached = SessionSyncPolicy.mergeStoreSession(
                    applyingUnsavedEdits(to: stored),
                    into: cached,
                    preserveUnsavedLocalAnnotations: persistenceChainTask != nil || !uncommittedPins.isEmpty
                )
                self.sessionPersistedInStore = true
            } else {
                self.sessionPersistedInStore = !cached.annotations.isEmpty
            }
            applySurface(newSurface, to: &cached)
            cached.frozen = false
            self.currentFrameID = cached.frames?.last?.id
            self.session = cached
            sessionCacheByWindowKey[newKey] = cached
            self.hasUnpersistedSessionChanges = false
        } else if var resumed = tabSnapshot.flatMap({ SessionSyncPolicy.findResumableSession(in: $0.sessions, matching: newSurface) }) {
            resumed = applyingUnsavedEdits(to: resumed)
            applySurface(newSurface, to: &resumed)
            resumed.frozen = false
            self.currentFrameID = resumed.frames?.last?.id
            self.session = resumed
            sessionCacheByWindowKey[newKey] = resumed
            self.sessionPersistedInStore = true
            self.hasUnpersistedSessionChanges = false
        } else {
            let fresh = AnnotationSession(
                id: AnnotationSession.makeID(),
                title: AnnotationSession.deriveTitle(from: newSurface),
                surface: newSurface,
                compositeImagePath: nil,
                rawFreezeImagePath: nil,
                imageOriginPoints: PointF(cgPoint: bootstrap?.imageOriginPoints ?? .zero),
                annotations: [],
                frozen: false
            )
            self.session = fresh
            sessionCacheByWindowKey[newKey] = fresh
            self.sessionPersistedInStore = false
            self.hasUnpersistedSessionChanges = false
        }
        self.lastKnownEventSeq = tabSnapshot?.lastEventSeq ?? lastKnownEventSeq
        recordObservedStoreStat()

        syncUIState()
        if let currentBootstrap = bootstrap {
            if scrollRelayPool.isEmpty {
                seedScrollRelayPool(for: currentBootstrap)
            } else {
                performLiveAXPositionSync()
            }
        }
    }

    private func checkLiveViewportDriftIfNeeded() {
        guard isActive else { return }
        let isBlocked = isBlockedByTransientShieldApp()
        pollStoreFileStatIfNeeded()
        guard !isBlocked, !isActivating, isTrackingVisibleTarget else { return }
        if !frozen && !isTapTrackingPointer && session?.surface.surfaceKind == .webBrowser {
            pollActiveBrowserTabIfNeeded()
        }
        guard !frozen,
              !isTapTrackingPointer,
              viewportDriftTask == nil,
              let session,
              (!session.annotations.isEmpty || pendingDraft != nil),
              let current = bootstrap else {
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard nowUptime - lastWheelScrollUptime >= 0.12 else {
            return
        }

        if !session.annotations.isEmpty || pendingDraft != nil {
            performLiveAXPositionSync()
            attemptRelocateDetachedAnnotations()
        }

        // A wheel tap reports intent, not the document position. Only skip
        // the bounded pixel check if there is an actual AX tracking source.
        let hasAXTracking = current.permissions.accessibility && current.surface.pid != nil &&
            (!scrollRelayPool.isEmpty ||
             liveScrollMetricsByID.values.contains(where: scrollAreaHasScrollableRange) ||
             liveAnchorsByAnnotationID.values.contains { $0.directAnchor != nil && !$0.tracking.isDirectAnchorDetached })
        guard !hasAXTracking, current.captureSuspension == nil, current.captureError == nil else { return }
        guard nowUptime - lastPixelDriftCheckUptime >= 1.5 else {
            return
        }
        guard pendingDraft == nil, draftEnrichmentTask == nil, popoverPanel?.isPresented != true,
              let sessionSigs = frameSignaturesBySession[session.id],
              !sessionSigs.isEmpty else {
            return
        }
        lastPixelDriftCheckUptime = nowUptime
        let generation = captureGeneration
        let scrollGeneration = scrollEventGeneration
        let compareBounds = current.warmUp?.webArea?.frame ?? current.surface.windowBounds ?? current.displayBounds
        viewportDriftTask = Task { @MainActor [weak self] in
            defer {
                // A cancelled watcher may outlive its replacement.
                if !Task.isCancelled { self?.viewportDriftTask = nil }
            }
            guard let self, self.captureGeneration == generation,
                  let captured = await self.captureLiveFrame(forDrift: true),
                  self.captureGeneration == generation,
                  self.scrollEventGeneration == scrollGeneration,
                  self.isActive,
                  self.isTrackingVisibleTarget,
                  !self.frozen,
                  self.session?.id == session.id else {
                return
            }
            let scale = max(1.0, captured.displayScale)
            guard let newSig = ImageRenderer.lumaSignature(
                of: captured.image.cgImage,
                cropBounds: compareBounds,
                imageOriginPoints: captured.imageOriginPoints,
                displayScale: scale
            ) else {
                return
            }
            await self.reconcileViewportSignature(newSig, height: compareBounds.height)
        }
    }

    private var isTrackingVisibleTarget: Bool {
        !isPassThrough || frontmostExternalPID == nil || frontmostExternalPID == session?.surface.pid
    }

    // A computed position is relative to the original frame. Never add it to
    // wheel deltas, or apply the same displacement twice on an idle viewport.
    private var inferredScrollGeneration: UInt64?

    func reconcileViewportSignature(_ signature: [UInt8], height: Double) async {
        guard isActive, !frozen, !isActivating, isTrackingVisibleTarget, let session,
              let signatures = frameSignaturesBySession[session.id] else { return }
        let watched = currentFrameID
        let ids = (watched.map { [$0] } ?? []) + (session.frames ?? []).reversed().map(\.id).filter { $0 != watched }
        let matched = ids.first { id in
            signatures[id].map { ImageRenderer.framesMatch($0, signature) } == true
        } ?? ids.first { id in
            signatures[id].map {
                ImageRenderer.framesMatch($0, signature, channelTolerance: 12, maxChangedFraction: 0.035)
            } == true
        }
        if let matched {
            // A wheel overshoot at either end of a page can leave the very
            // same frame visible. Snap back to its measured position as well.
            let shift = frameContentShifts[matched] ?? currentContentShift
            guard matched != currentFrameID || liveCanvasScrolledSinceCapture || shift != currentContentShift else { return }
            currentFrameID = matched
            currentContentShift = shift
            inferredScrollGeneration = nil
            liveCanvasScrolledSinceCapture = false
            overlayPanel?.canvasView.needsDisplay = true
            return
        }
        guard let watched, let reference = signatures[watched], let origin = frameContentShifts[watched],
              height > 0, height.isFinite else { return }
        let generation = captureGeneration
        let motion = scrollEventGeneration
        let rows = await Task.detached(priority: .utility) {
            Self.verticalScrollRows(from: reference, to: signature)
        }.value
        guard let rows, !Task.isCancelled, isActive, !frozen, !isActivating, isTrackingVisibleTarget,
              generation == captureGeneration, scrollEventGeneration == motion, currentFrameID == watched,
              self.session?.id == session.id, pendingDraft == nil else { return }
        let rowHeight = height / 60
        let corrected = CGPoint(x: currentContentShift.x, y: origin.y + Double(rows) * rowHeight)
        // Wheel readings can be fractional. Preserve those within the image
        // sample's resolution, but recover a missed part of a gesture.
        if currentContentShift.y != origin.y, inferredScrollGeneration != motion,
           abs(corrected.y - currentContentShift.y) <= rowHeight * 1.5 { return }
        guard corrected != currentContentShift else { return }
        inferredScrollGeneration = motion
        currentContentShift = corrected
        handleLiveScrollDetected()
        overlayPanel?.canvasView.needsDisplay = true
    }

    // ImageRenderer's 96 × 60 luma samples are already available from drift
    // checks. Compare only changed pixels so static chrome cannot win a vote.
    // Require motion across many rows and a unique offset. An animation, a
    // blinking cursor, or repeating stripes should leave the pins untouched.
    nonisolated static func verticalScrollRows(from reference: [UInt8], to current: [UInt8]) -> Int? {
        let width = 96, height = 60
        guard reference.count == width * height, current.count == reference.count else { return nil }
        var best = 0.0, runnerUp = 0.0, bestOffset = 0
        for offset in -40...40 where offset != 0 {
            var changed = 0, matches = 0, supportingRows = 0
            for y in max(0, offset)..<min(height, height + offset) {
                var hits = 0
                for x in stride(from: 6, to: width - 6, by: 3) {
                    let index = y * width + x
                    let pixel = Int(current[index])
                    guard abs(pixel - Int(reference[index])) > 15 else { continue }
                    changed += 1
                    if abs(pixel - Int(reference[index - offset * width])) <= 10 {
                        hits += 1
                    }
                }
                if hits >= 3 { supportingRows += 1 }
                matches += hits
            }
            guard supportingRows >= 8, changed >= 72 else { continue }
            let score = Double(matches) / Double(changed)
            if score > best {
                runnerUp = best
                best = score
                bestOffset = offset
            } else {
                runnerUp = max(runnerUp, score)
            }
        }
        return best >= 0.72 && best - runnerUp >= 0.12 ? bestOffset : nil
    }

    public func shouldDisplayAnnotationOnActiveCanvas(_ annotation: Annotation) -> Bool {
        projectedAnnotationsForActiveCanvas().contains {
            $0.annotation.id == annotation.id && $0.visibility == .visible
        }
    }

    public func projectedAnnotationsForActiveCanvas() -> [ProjectedCanvasAnnotation] {
        if cachedProjectionRevision == projectionRevision {
            return cachedProjectedAnnotations
        }
        let result = computeProjectedAnnotationsForActiveCanvas()
        cachedProjectionRevision = projectionRevision
        cachedProjectedAnnotations = result
        return result
    }

    private func computeProjectedAnnotationsForActiveCanvas() -> [ProjectedCanvasAnnotation] {
        guard !markersHidden, isTrackingVisibleTarget, let session, !session.annotations.isEmpty else {
            return []
        }
        let sorted = session.annotations.sorted(by: { $0.pinNumber < $1.pinNumber })
        let defaultViewport = activeScrollViewport ?? bootstrap?.warmUp?.webArea?.frame ?? activeTargetWindowBounds ?? bootstrap?.displayBounds

        if frozen {
            return sorted.compactMap { ann in
                if let frames = session.frames, !frames.isEmpty {
                    guard let currentFrameID, ann.frameId == currentFrameID else { return nil }
                }
                return ProjectedCanvasAnnotation(
                    annotation: ann,
                    bounds: ann.bounds,
                    targetRects: ann.targets.map(\.screenRect),
                    textLineBounds: ann.textLineBounds,
                    proposedBounds: ann.proposedBounds,
                    viewport: defaultViewport,
                    visibility: .visible
                )
            }
        }

        return sorted.map { ann in
            let state = liveAnchorsByAnnotationID[ann.id]
            let fallbackBase = ann.frameId.flatMap { frameContentShifts[$0] } ?? .zero
            let deltaCG = projectedDeltaCG(for: state, fallbackBaseShift: fallbackBase)
            let dx = Double(deltaCG.x)
            let dy = Double(deltaCG.y)
            let projBounds = TargetPipeline.offsetRect(ann.bounds, dx: dx, dy: dy)
            let projTargets = ann.targets.map { TargetPipeline.offsetRect($0.screenRect, dx: dx, dy: dy) }
            let projLines = ann.textLineBounds?.map { TargetPipeline.offsetRect($0, dx: dx, dy: dy) }
            let projProposed = ann.proposedBounds.map { TargetPipeline.offsetRect($0, dx: dx, dy: dy) }
            let viewport = (state?.scrollAreaID.flatMap { liveScrollMetricsByID[$0]?.effectiveViewport })
                ?? state?.viewport
                ?? defaultViewport
            let visibility = TargetPipeline.classifyProjectedVisibility(projectedBounds: projBounds, viewport: viewport)
            return ProjectedCanvasAnnotation(
                annotation: ann,
                bounds: projBounds,
                targetRects: projTargets,
                textLineBounds: projLines,
                proposedBounds: projProposed,
                viewport: viewport,
                visibility: visibility
            )
        }
    }

    public func projectedPendingDraftForActiveCanvas() -> ProjectedPendingDraft? {
        guard isTrackingVisibleTarget, let draft = pendingDraft, let pinNumber = pendingDraftPinNumber else {
            return nil
        }
        let defaultViewport = draft.webAreaFrame
            ?? activeScrollViewport
            ?? bootstrap?.warmUp?.webArea?.frame
            ?? activeTargetWindowBounds
            ?? bootstrap?.displayBounds
        if frozen {
            return ProjectedPendingDraft(
                draft: draft,
                pinNumber: pinNumber,
                bounds: draft.bounds,
                targetRects: draft.targets.map(\.screenRect),
                textLineBounds: draft.textLineBounds,
                proposedBounds: draft.proposedBounds,
                viewport: defaultViewport,
                visibility: .visible
            )
        }
        let state = pendingDraftContextID.flatMap { pendingDraftAnchorsByToken[$0] }
        let deltaCG = projectedDeltaCG(for: state, fallbackBaseShift: pendingDraftCaptureShift)
        let dx = Double(deltaCG.x)
        let dy = Double(deltaCG.y)
        let projBounds = TargetPipeline.offsetRect(draft.bounds, dx: dx, dy: dy)
        let projTargets = draft.targets.map { TargetPipeline.offsetRect($0.screenRect, dx: dx, dy: dy) }
        let projLines = draft.textLineBounds?.map { TargetPipeline.offsetRect($0, dx: dx, dy: dy) }
        let projProposed = draft.proposedBounds.map { TargetPipeline.offsetRect($0, dx: dx, dy: dy) }
        let viewport = (state?.scrollAreaID.flatMap { liveScrollMetricsByID[$0]?.effectiveViewport })
            ?? state?.viewport
            ?? defaultViewport
        let visibility = TargetPipeline.classifyProjectedVisibility(projectedBounds: projBounds, viewport: viewport)
        return ProjectedPendingDraft(
            draft: draft,
            pinNumber: pinNumber,
            bounds: projBounds,
            targetRects: projTargets,
            textLineBounds: projLines,
            proposedBounds: projProposed,
            viewport: viewport,
            visibility: visibility
        )
    }

    // MARK: - Mode & Controls

    public func setMode(_ newMode: OverlayMode) {
        let previousMode = self.mode
        let wasCursor = (previousMode == .cursor)
        self.mode = newMode
        if newMode == .cursor {
            isTapTrackingPointer = false
            hoveredElement = nil
            pendingDraft = nil
            pendingDraftPinNumber = nil
            clearMultiSelection(sync: false)
            popoverPanel?.closeComposer()
            if frozen {
                frozen = false
                session?.frozen = false
                bootstrap?.frozenImage = nil
            }
            if statusBannerMessage == "Live · F" {
                let base = basePermissionBanner(for: bootstrap?.permissions)
                setPersistentBanner(base.message, tone: base.tone)
            }
            updateCanvasInputInterception()
            syncUIState()
            return
        }

        let switchingTextMode = (previousMode == .text) != (newMode == .text)
        if (newMode != .element && newMode != .multiSelect && newMode != .text && newMode != .layout) || switchingTextMode {
            self.hoveredElement = nil
        }
        if newMode != .multiSelect && newMode != .element && newMode != .layout {
            clearMultiSelection(sync: false)
        }
        if wasCursor {
            refreshInputAccess(force: true)
            updateCanvasInputInterception()
            focusCanvasIfNeeded()
            let selfPID = ProcessInfo.processInfo.processIdentifier
            let front = ScreenCapture.frontmostWindowInfo(excludingPID: selfPID)
            if let front, let activeSurface = session?.surface, isDifferentTargetWindow(front, from: activeSurface) {
                Task { @MainActor [weak self] in
                    await self?.switchToTargetWindow(
                        targetPID: front.pid,
                        preferredWindow: front,
                        freezeSnapshot: false,
                        makeCanvasKey: false
                    )
                }
            } else {
                if session?.surface.surfaceKind == .webBrowser {
                    pollActiveBrowserTabIfNeeded()
                }
                checkLiveViewportDriftIfNeeded()
            }
        } else {
            updateCanvasInputInterception()
        }
        syncUIState()
    }

    public func setLayoutIntent(_ intent: LayoutIntent) {
        self.layoutIntent = intent
        syncUIState()
    }

    public func setVerbosity(_ newVerbosity: OutputVerbosity) {
        self.verbosity = newVerbosity
        syncUIState()
    }

    public func toggleMarkersVisibility() {
        markersHidden.toggle()
        if markersHidden {
            hoveredPinAnnotationID = nil
        }
        syncUIState()
    }

    public func setMarkerColor(_ color: MarkerColor) {
        markerColor = color
        exporter.markerColor = color
        UserDefaults.standard.set(color.rawValue, forKey: Self.markerColorDefaultsKey)
        syncUIState()
    }

    public func toggleClearAfterCopy() {
        clearAfterCopy.toggle()
        UserDefaults.standard.set(clearAfterCopy, forKey: Self.clearAfterCopyDefaultsKey)
        syncUIState()
    }

    public func toggleClickMarkerToDelete() {
        clickMarkerToDelete.toggle()
        UserDefaults.standard.set(clickMarkerToDelete, forKey: Self.clickMarkerToDeleteDefaultsKey)
        syncUIState()
    }

    public func toggleSingleKeyShortcuts() {
        singleKeyShortcutsEnabled.toggle()
        UserDefaults.standard.set(singleKeyShortcutsEnabled, forKey: Self.singleKeyShortcutsDefaultsKey)
        syncUIState()
    }

    public func toggleFreeze() {
        guard isActive else { return }
        guard !hasUnsubmittedInput else {
            showTransientBanner("Finish or cancel your edit first", tone: .neutral)
            syncUIState()
            return
        }
        if !frozen, bootstrap?.captureSuspension != nil {
            showTransientBanner("Freeze unavailable · No screenshot access", tone: .neutral)
            syncUIState()
            return
        }
        if frozen {
            frozen = false
            session?.frozen = false
            bootstrap?.frozenImage = nil
            if mode == .cursor {
                mode = (bootstrap?.permissions.accessibility == false) ? .region : .element
            }
            refreshInputAccess(force: true)
            updateCanvasInputInterception()
            showTransientBanner("Live", tone: .neutral, duration: 1.1)
            syncUIState()
            if sessionPersistedInStore, let session {
                persistSessionContext(session)
                hasUnpersistedSessionChanges = false
            } else {
                hasUnpersistedSessionChanges = true
            }
        } else {
            if mode == .cursor {
                mode = (bootstrap?.permissions.accessibility == false) ? .region : .element
            }
            Task { @MainActor [weak self] in
                await self?.refreezeCurrentScreen()
            }
        }
    }

    private func refreezeCurrentScreen() async {
        guard isActive, !isActivating, !hasUnsubmittedInput, bootstrap?.captureSuspension == nil else { return }
        let generation = beginCaptureTransition()
        defer { finishCaptureTransition(generation) }

        pendingDraft = nil
        pendingDraftPinNumber = nil
        popoverPanel?.closeComposer()
        overlayPanel?.orderOut(nil)

        let excludePID = ProcessInfo.processInfo.processIdentifier
        let capture = await pipeline.activateCaptureSession(
            excludePID: excludePID,
            targetAppName: nil,
            targetPID: bootstrap?.surface.pid,
            targetWindowID: bootstrap?.surface.windowID,
            cursorLocationAppKit: NSEvent.mouseLocation,
            captureScreen: true
        )
        guard isActive, generation == captureGeneration, !Task.isCancelled else { return }

        self.bootstrap = capture
        self.cachedOnScreenWindows = capture.onScreenWindows
        self.frozen = capture.frozenImage != nil
        self.liveCanvasScrolledSinceCapture = false
        self.isTapTrackingPointer = false
        let baseBanner = basePermissionBanner(for: capture.permissions)
        setPersistentBanner(baseBanner.message, tone: baseBanner.tone)

        if var current = session {
            applySurface(capture.surface, to: &current)
            current.imageOriginPoints = PointF(x: capture.imageOriginPoints.x, y: capture.imageOriginPoints.y)
            current.frozen = self.frozen
            self.currentFrameID = registerCaptureFrame(from: capture, into: &current)
            self.session = current
            sessionCacheByWindowKey[windowSessionKey(for: current.surface)] = current
            if sessionPersistedInStore {
                persistSessionContext(current)
                hasUnpersistedSessionChanges = false
            } else {
                hasUnpersistedSessionChanges = true
            }
        }

        presentOverlayWindows(for: capture, keepToolbarPosition: true, makeCanvasKey: self.frozen && !isPassThrough)
        if self.frozen {
            overlayPanel?.canvasView.playFreezeSnap()
        }
        syncUIState()
    }

    // MARK: - Canvas Interaction Callbacks

    public func handleMouseMoved(atCGPoint cgPoint: CGPoint) {
        guard isCapturingInput else { return }
        guard popoverPanel?.isPresented != true else { return }

        let hitPinID = hitTestAnnotationPin(atCGPoint: cgPoint)?.id
        if hitPinID != hoveredPinAnnotationID {
            hoveredPinAnnotationID = hitPinID
            overlayPanel?.canvasView.needsDisplay = true
        }
        if hitPinID != nil {
            hoverQueue.invalidate()
            if let prevHover = hoveredElement {
                hoveredElement = nil
                overlayPanel?.canvasView.invalidateHoverTransition(from: prevHover, to: nil)
            }
            return
        }

        guard mode == .element || mode == .multiSelect || mode == .text || mode == .layout else {
            hoverQueue.invalidate()
            if let prevHover = hoveredElement {
                hoveredElement = nil
                overlayPanel?.canvasView.invalidateHoverTransition(from: prevHover, to: nil)
            }
            return
        }

        hoverQueue.move(to: cgPoint)
        drainHoverQueryIfNeeded()
    }

    private func drainHoverQueryIfNeeded() {
        guard isCapturingInput,
              popoverPanel?.isPresented != true,
              let currentBootstrap = bootstrap else {
            hoverQueue.invalidate()
            return
        }
        guard let request = hoverQueue.takeNext() else { return }
        let activeMode = mode
        let vp = activeTargetWindowBounds ?? currentBootstrap.displayBounds
        let pipelineRef = pipeline

        Task.detached(priority: .high) { [weak self] in
            let rawHit = pipelineRef.hitTestHover(at: request.point, in: currentBootstrap)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.hoverQueue.complete(request),
                   self.isCapturingInput,
                   self.popoverPanel?.isPresented != true,
                   self.mode == activeMode {
                    let hit: TargetElementMeta?
                    switch activeMode {
                    case .text:
                        let filtered = TargetPipeline.filterTextHoverCandidate(rawHit, viewportBounds: vp)
                        if let filtered, filtered.role != "AXStaticText" {
                            let areaRatio = (filtered.screenRect.width * filtered.screenRect.height) / max(1.0, vp.width * vp.height)
                            hit = areaRatio <= 0.18 ? filtered : nil
                        } else {
                            hit = filtered
                        }
                    case .layout:
                        hit = self.filterLayoutDraggableCandidate(rawHit, viewportBounds: vp)
                    default:
                        hit = rawHit
                    }
                    if hit != self.hoveredElement {
                        let oldHover = self.hoveredElement
                        self.hoveredElement = hit
                        self.overlayPanel?.canvasView.invalidateHoverTransition(from: oldHover, to: hit)
                        if activeMode == .layout, let overlayPanel = self.overlayPanel {
                            overlayPanel.invalidateCursorRects(for: overlayPanel.canvasView)
                        }
                    }
                }
                self.drainHoverQueryIfNeeded()
            }
        }
    }

    public func handleCanvasSecondaryClick(atCGPoint cgPoint: CGPoint) {
        guard isCapturingInput else { return }
        if let existing = hitTestAnnotationPin(atCGPoint: cgPoint) {
            hoveredPinAnnotationID = nil
            openComposerForExistingAnnotation(existing)
        }
    }

    public func handleCanvasClick(atCGPoint cgPoint: CGPoint, commandHeld: Bool) {
        guard isCapturingInput else { return }

        // 1. First check if clicking an existing visible pin badge.
        if let existing = hitTestAnnotationPin(atCGPoint: cgPoint) {
            hoveredPinAnnotationID = nil
            if clickMarkerToDelete && !commandHeld {
                deleteAnnotation(id: existing.id)
            } else {
                openComposerForExistingAnnotation(existing)
            }
            return
        }

        if popoverPanel?.isPresented == true {
            popoverPanel?.closeComposer()
            return
        }

        guard let session else { return }

        // 2. Cleanly switch target window when clicking a different visible app window (using cached window list for <1ms latency).
        let liveWindows = liveWindowsForHitTest()
        if let clickedWin = liveWindows.first(where: { win in
            guard let bounds = win.windowBounds, !bounds.isEmpty else { return false }
            return bounds.cgRect.contains(cgPoint)
        }), isDifferentTargetWindow(clickedWin, from: session.surface) {
            showTransientBanner("Target: \(clickedWin.appName)", tone: .accent, duration: 1.3)
            syncUIState()
            selectTargetWindow(clickedWin)
            return
        }

        guard let activeBootstrap = bootstrap else { return }
        let currentMode = self.mode
        let currentLayoutIntent = self.layoutIntent
        let resolvedSurface = session.surface
        let warmWebArea = activeBootstrap.warmUp?.webArea?.frame ?? activeScrollViewport
        let viewportBounds = resolvedSurface.windowBounds ?? activeBootstrap.displayBounds

        if currentMode == .text {
            let rawCandidate = fastResolveElement(at: cgPoint, in: activeBootstrap)
            let candidate = TargetPipeline.filterTextHoverCandidate(rawCandidate, viewportBounds: viewportBounds)
            let probeRect = candidate?.screenRect ?? RectF(x: cgPoint.x - 140, y: cgPoint.y - 18, width: 280, height: 36)
            let draft = AnnotationDraft(
                kind: .textSelection,
                bounds: probeRect,
                targets: candidate.map { [$0] } ?? [],
                quotedText: AnnotationDraft.label(of: candidate),
                textLineBounds: [probeRect],
                layoutIntent: .feedback,
                surface: resolvedSurface,
                webAreaFrame: warmWebArea
            )
            let token = openComposerForDraft(draft)
            beginBackgroundDraftEnrichment(
                token: token,
                pointCG: cgPoint,
                rectHint: probeRect,
                initialSurface: resolvedSurface,
                inspectElement: true,
                isTextExtraction: true,
                preserveBounds: false
            )
            return
        }

        if currentMode == .layout && commandHeld {
            if let elem = fastResolveElement(at: cgPoint, in: activeBootstrap) {
                self.mode = .multiSelect
                self.toggleMultiSelectedElement(elem)
            }
            return
        }

        if currentMode == .region || currentMode == .layout {
            let defaultRect = RectF(x: cgPoint.x - 80, y: cgPoint.y - 45, width: 160, height: 90)
            let intent: LayoutIntent = (currentMode == .layout) ? .placement : currentLayoutIntent
            let draft = AnnotationDraft(
                kind: .region,
                bounds: defaultRect,
                targets: [],
                quotedText: nil,
                layoutIntent: intent,
                surface: resolvedSurface,
                webAreaFrame: warmWebArea
            )
            let token = openComposerForDraft(draft)
            beginBackgroundDraftEnrichment(
                token: token,
                pointCG: cgPoint,
                rectHint: defaultRect,
                initialSurface: resolvedSurface,
                inspectElement: false,
                isTextExtraction: false,
                preserveBounds: true
            )
            return
        }

        // Element or MultiSelect click — resolve synchronously from hover/point hit-test (<16ms).
        let fastElement = fastResolveElement(at: cgPoint, in: activeBootstrap)
        if commandHeld || self.mode == .multiSelect {
            if let elem = fastElement {
                if self.mode != .multiSelect {
                    self.mode = .multiSelect
                }
                self.toggleMultiSelectedElement(elem)
            }
            return
        }

        if !self.multiSelectedEntries.isEmpty && !commandHeld {
            self.commitMultiSelectionDraft()
            return
        }

        let targetBounds = fastElement?.screenRect
            ?? RectF(x: cgPoint.x - 24, y: cgPoint.y - 16, width: 48, height: 32)
        let targets = fastElement.map { [$0] } ?? []
        let draft = AnnotationDraft(
            kind: fastElement != nil ? .element : .region,
            bounds: targetBounds,
            targets: targets,
            quotedText: nil,
            layoutIntent: .feedback,
            surface: resolvedSurface,
            webAreaFrame: warmWebArea
        )
        let token = openComposerForDraft(draft)
        beginBackgroundDraftEnrichment(
            token: token,
            pointCG: cgPoint,
            rectHint: targetBounds,
            initialSurface: resolvedSurface,
            inspectElement: true,
            isTextExtraction: false,
            preserveBounds: false
        )
    }

    public func handleCanvasDragCompleted(rectCG: RectF) {
        guard isCapturingInput, let session else { return }
        let minWidth = (mode == .text) ? 4.0 : 6.0
        guard rectCG.width >= minWidth, rectCG.height >= 6.0 else { return }

        let liveWindows = liveWindowsForHitTest()
        let dragCenter = CGPoint(x: rectCG.x + rectCG.width / 2.0, y: rectCG.y + rectCG.height / 2.0)
        if let centerWin = liveWindows.first(where: { win in
            guard let bounds = win.windowBounds, !bounds.isEmpty else { return false }
            return bounds.cgRect.contains(dragCenter)
        }),
           let winBounds = centerWin.windowBounds,
           isDifferentTargetWindow(centerWin, from: session.surface) {
            let inter = winBounds.cgRect.intersection(rectCG.cgRect)
            let dragArea = max(1.0, rectCG.width * rectCG.height)
            let overlapRatio = inter.isNull ? 0.0 : Double(inter.width * inter.height) / dragArea
            if overlapRatio > 0.80 {
                showTransientBanner("Target: \(centerWin.appName)", tone: .accent, duration: 1.3)
                syncUIState()
                selectTargetWindow(centerWin)
                return
            }
        }

        guard let activeBootstrap = bootstrap else { return }
        let currentMode = self.mode
        let currentLayoutIntent = self.layoutIntent
        let dragSurface = session.surface
        let warmWebArea = activeBootstrap.warmUp?.webArea?.frame ?? activeScrollViewport

        switch currentMode {
        case .cursor:
            return

        case .multiSelect:
            let elements = pipeline
                .inspectMarquee(rect: rectCG, in: activeBootstrap)
                .compactMap { validIntersectingTarget($0, rectCG: rectCG) }
            if !elements.isEmpty {
                addMultiSelectedElements(elements)
            }

        case .element:
            let elements = pipeline
                .inspectMarquee(rect: rectCG, in: activeBootstrap)
                .compactMap { validIntersectingTarget($0, rectCG: rectCG) }
            if elements.count > 1 {
                let unionBounds = elements.reduce(elements[0].screenRect) { $0.union($1.screenRect) }
                let draft = AnnotationDraft(
                    kind: .multiElement,
                    bounds: unionBounds,
                    targets: elements,
                    quotedText: nil,
                    layoutIntent: .feedback,
                    surface: dragSurface,
                    webAreaFrame: warmWebArea
                )
                let token = openComposerForDraft(draft)
                beginBackgroundDraftEnrichment(
                    token: token,
                    pointCG: dragCenter,
                    rectHint: unionBounds,
                    initialSurface: dragSurface,
                    inspectElement: false,
                    isTextExtraction: false,
                    preserveBounds: true
                )
            } else if let single = elements.first {
                let draft = AnnotationDraft(
                    kind: .element,
                    bounds: single.screenRect,
                    targets: [single],
                    quotedText: nil,
                    layoutIntent: .feedback,
                    surface: dragSurface,
                    webAreaFrame: warmWebArea
                )
                let center = CGPoint(x: single.screenRect.x + single.screenRect.width / 2.0, y: single.screenRect.y + single.screenRect.height / 2.0)
                let token = openComposerForDraft(draft)
                beginBackgroundDraftEnrichment(
                    token: token,
                    pointCG: center,
                    rectHint: single.screenRect,
                    initialSurface: dragSurface,
                    inspectElement: true,
                    isTextExtraction: false,
                    preserveBounds: true
                )
            } else {
                let draft = AnnotationDraft(
                    kind: .region,
                    bounds: rectCG,
                    targets: [],
                    quotedText: nil,
                    layoutIntent: currentLayoutIntent,
                    surface: dragSurface,
                    webAreaFrame: warmWebArea
                )
                let token = openComposerForDraft(draft)
                beginBackgroundDraftEnrichment(
                    token: token,
                    pointCG: dragCenter,
                    rectHint: rectCG,
                    initialSurface: dragSurface,
                    inspectElement: false,
                    isTextExtraction: false,
                    preserveBounds: true
                )
            }

        case .region, .layout:
            let isPlacement = (currentMode == .layout)
            let draft = AnnotationDraft(
                kind: .region,
                bounds: rectCG,
                targets: [],
                quotedText: nil,
                layoutIntent: isPlacement ? .placement : currentLayoutIntent,
                surface: dragSurface,
                webAreaFrame: warmWebArea
            )
            let token = openComposerForDraft(draft)
            beginBackgroundDraftEnrichment(
                token: token,
                pointCG: dragCenter,
                rectHint: rectCG,
                initialSurface: dragSurface,
                inspectElement: !isPlacement,
                isTextExtraction: false,
                preserveBounds: true,
                minOverlapForRegionTarget: 0.35
            )

        case .text:
            let fastHit = fastResolveElement(at: dragCenter, in: activeBootstrap)
            let matched = validIntersectingTarget(fastHit, rectCG: rectCG)
            let draft = AnnotationDraft(
                kind: .textSelection,
                bounds: rectCG,
                targets: matched.map { [$0] } ?? [],
                quotedText: nil,
                textLineBounds: [rectCG],
                layoutIntent: .feedback,
                surface: dragSurface,
                webAreaFrame: warmWebArea
            )
            let token = openComposerForDraft(draft)
            beginBackgroundDraftEnrichment(
                token: token,
                pointCG: dragCenter,
                rectHint: rectCG,
                initialSurface: dragSurface,
                inspectElement: true,
                isTextExtraction: true,
                preserveBounds: true
            )
        }
    }

    public func handleLayoutRearrangeCompleted(element: TargetElementMeta, proposedBoundsCG: RectF) {
        guard isCapturingInput, let activeSession = session, let activeBootstrap = bootstrap else { return }
        let dx = proposedBoundsCG.x - element.screenRect.x
        let dy = proposedBoundsCG.y - element.screenRect.y
        guard hypot(dx, dy) >= 6.0 else { return }

        let sourceCenter = CGPoint(
            x: element.screenRect.x + element.screenRect.width / 2.0,
            y: element.screenRect.y + element.screenRect.height / 2.0
        )
        let webFrame = activeBootstrap.warmUp?.webArea?.frame ?? activeScrollViewport
        let draft = AnnotationDraft(
            kind: .element,
            bounds: element.screenRect,
            targets: [element],
            quotedText: nil,
            textLineBounds: nil,
            proposedBounds: proposedBoundsCG,
            layoutIntent: .rearrange,
            surface: activeSession.surface,
            webAreaFrame: webFrame
        )
        let token = openComposerForDraft(draft)
        beginBackgroundDraftEnrichment(
            token: token,
            pointCG: sourceCenter,
            rectHint: element.screenRect,
            initialSurface: activeSession.surface,
            inspectElement: true,
            isTextExtraction: false,
            preserveBounds: true
        )
    }

    public func handleLayoutGroupRearrangeCompleted(elements: [TargetElementMeta], moveDeltaCG: CGPoint) {
        guard isCapturingInput, !elements.isEmpty else { return }
        guard hypot(moveDeltaCG.x, moveDeltaCG.y) >= 6.0 else { return }
        if elements.count == 1 && multiSelectedEntries.isEmpty {
            let single = elements[0]
            let dest = TargetPipeline.offsetRect(single.screenRect, dx: Double(moveDeltaCG.x), dy: Double(moveDeltaCG.y))
            handleLayoutRearrangeCompleted(element: single, proposedBoundsCG: dest)
            return
        }

        let capturedEntries = elements.map { MultiSelectedEntry(element: $0, captureShift: currentContentShift) }
        clearMultiSelection(sync: true)
        guard let activeSession = session, let activeBootstrap = bootstrap else { return }
        let normalized = capturedEntries.map { entry -> TargetElementMeta in
            let dx = Double(currentContentShift.x - entry.captureShift.x)
            let dy = Double(currentContentShift.y - entry.captureShift.y)
            var copy = entry.element
            copy.screenRect = TargetPipeline.offsetRect(entry.element.screenRect, dx: dx, dy: dy)
            return copy
        }
        let sourceUnion = normalized.dropFirst().reduce(normalized[0].screenRect) { $0.union($1.screenRect) }
        let proposedUnion = TargetPipeline.offsetRect(sourceUnion, dx: Double(moveDeltaCG.x), dy: Double(moveDeltaCG.y))
        let sourceCenter = CGPoint(
            x: sourceUnion.x + sourceUnion.width * 0.5,
            y: sourceUnion.y + sourceUnion.height * 0.5
        )
        let webFrame = activeBootstrap.warmUp?.webArea?.frame ?? activeScrollViewport
        let draft = AnnotationDraft(
            kind: normalized.count > 1 ? .multiElement : .element,
            bounds: sourceUnion,
            targets: normalized,
            quotedText: nil,
            textLineBounds: nil,
            proposedBounds: proposedUnion,
            layoutIntent: .rearrange,
            surface: activeSession.surface,
            webAreaFrame: webFrame
        )
        let token = openComposerForDraft(draft)
        beginBackgroundDraftEnrichment(
            token: token,
            pointCG: sourceCenter,
            rectHint: sourceUnion,
            initialSurface: activeSession.surface,
            inspectElement: false,
            isTextExtraction: false,
            preserveBounds: true
        )
    }

    private func liveWindowsForHitTest() -> [FrontmostWindowInfo] {
        refreshCachedOnScreenWindowsAsync()
        if !cachedOnScreenWindows.isEmpty {
            return cachedOnScreenWindows
        }
        return bootstrap?.onScreenWindows ?? []
    }

    private func refreshCachedOnScreenWindowsAsync() {
        guard !isRefreshingOnScreenWindows else { return }
        isRefreshingOnScreenWindows = true
        let excludePID = ProcessInfo.processInfo.processIdentifier
        Task.detached(priority: .utility) { [weak self] in
            let windows = ScreenCapture.onScreenWindows(excludingPID: excludePID)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cachedOnScreenWindows = windows
                self.isRefreshingOnScreenWindows = false
            }
        }
    }

    public func filterLayoutDraggableCandidate(
        _ candidate: TargetElementMeta?,
        viewportBounds: RectF?
    ) -> TargetElementMeta? {
        guard let candidate, !candidate.screenRect.isEmpty else { return nil }
        if AXInspector.isRootOrFullWindowContainer(
            role: candidate.role,
            subrole: candidate.subrole,
            frame: candidate.screenRect,
            windowBounds: viewportBounds
        ) {
            return nil
        }
        if let vp = viewportBounds, !vp.isEmpty {
            let areaRatio = (candidate.screenRect.width * candidate.screenRect.height) / max(1.0, vp.width * vp.height)
            guard areaRatio <= 0.82 else { return nil }
        }
        return candidate
    }

    public func resolveLayoutDraggableElement(atCGPoint cgPoint: CGPoint) -> TargetElementMeta? {
        guard let bootstrap else { return nil }
        let vp = activeTargetWindowBounds ?? bootstrap.displayBounds
        let resolved = filterLayoutDraggableCandidate(fastResolveElement(at: cgPoint, in: bootstrap), viewportBounds: vp)
        if let resolved, resolved != hoveredElement {
            hoveredElement = resolved
            overlayPanel?.canvasView.needsDisplay = true
        }
        return resolved
    }

    private func fastResolveElement(at cgPoint: CGPoint, in current: CaptureSessionBootstrap) -> TargetElementMeta? {
        if let hovered = hoveredElement,
           hovered.screenRect.cgRect.insetBy(dx: -4.0, dy: -4.0).contains(cgPoint) {
            return hovered
        }
        return pipeline.hitTestHover(at: cgPoint, in: current)
    }

    func refreshLiveFrameOnlyForEnrichment() async -> (bootstrap: CaptureSessionBootstrap, frameID: String?)? {
        guard let current = bootstrap else { return nil }
        let generation = captureGeneration
        let sessionID = session?.id
        if frozen {
            return (current, currentFrameID)
        }
        let captured = await captureLiveFrame()
        guard isActive, !Task.isCancelled, generation == captureGeneration,
              session?.id == sessionID, var updated = bootstrap else { return nil }
        guard let captured, updated.captureSuspension == nil else {
            updated.frozenImage = nil
            return (updated, nil)
        }
        let recovered = updated.captureError != nil
        updated.captureError = nil
        updated.frozenImage = captured.image
        updated.displayID = captured.displayID
        updated.displayBounds = captured.displayBounds
        updated.imageOriginPoints = captured.imageOriginPoints
        updated.displayScale = captured.displayScale
        self.bootstrap = updated
        self.liveCanvasScrolledSinceCapture = false
        var resolvedFrameID = self.currentFrameID
        if var activeSession = self.session {
            activeSession.imageOriginPoints = PointF(cgPoint: updated.imageOriginPoints)
            resolvedFrameID = registerCaptureFrame(from: updated, into: &activeSession)
            self.currentFrameID = resolvedFrameID
            self.session = activeSession
            sessionCacheByWindowKey[windowSessionKey(for: activeSession.surface)] = activeSession
        }
        self.bootstrap?.frozenImage = nil
        if recovered {
            let banner = basePermissionBanner(for: updated.permissions)
            setPersistentBanner(banner.message, tone: banner.tone)
            syncUIState()
        }
        return (updated, resolvedFrameID)
    }

    private func beginBackgroundDraftEnrichment(
        token: UUID,
        pointCG: CGPoint,
        rectHint: RectF?,
        initialSurface: TargetSurfaceContext,
        inspectElement: Bool,
        isTextExtraction: Bool,
        preserveBounds: Bool,
        minOverlapForRegionTarget: Double? = nil
    ) {
        cancelViewportDriftCapture()
        draftEnrichmentTask?.cancel()
        if let previous = draftEnrichmentID {
            pendingSavedAnnotationIDByDraftID[previous] = nil
            pendingDraftAnchorsByToken[previous] = nil
        }
        draftEnrichmentID = token
        let initialDraft = pendingDraft
        let generation = captureGeneration
        let clickContentShift = currentContentShift
        let initialFallbackViewport = bootstrap?.warmUp?.webArea?.frame ?? activeScrollViewport ?? initialSurface.windowBounds
        let isRegionDraft = !inspectElement || minOverlapForRegionTarget != nil
        draftEnrichmentTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.captureGeneration == generation else { return }
            let anchorCaptureTask = Task { @MainActor [weak self] in
                await self?.captureDraftLiveAnchors(
                    token: token,
                    clickShift: clickContentShift,
                    at: pointCG,
                    rectHint: rectHint,
                    surface: initialSurface,
                    fallbackViewport: initialFallbackViewport,
                    isRegionTarget: isRegionDraft
                )
            }
            defer {
                anchorCaptureTask.cancel()
                self.pendingSavedAnnotationIDByDraftID[token] = nil
                if self.pendingDraftContextID != token { self.pendingDraftAnchorsByToken[token] = nil }
                if self.draftEnrichmentID == token {
                    self.draftEnrichmentID = nil
                    self.draftEnrichmentTask = nil
                }
            }
            guard let refreshed = await self.refreshLiveFrameOnlyForEnrichment() else { return }
            guard !Task.isCancelled else { return }
            let frameBootstrap = refreshed.bootstrap
            let frameID = refreshed.frameID
            if self.pendingDraftContextID == token { self.pendingDraftFrameID = frameID }
            if !isTextExtraction, let initialDraft {
                // Read the screenshot captured for this pin. A previous frame
                // can belong to a page that is no longer visible or authorized.
                self.collectNearbyText(for: initialDraft, token: token, in: frameBootstrap,
                                       savedAs: self.pendingSavedAnnotationIDByDraftID[token])
            }

            var selection: TargetSelectionResult? = nil
            if inspectElement || isTextExtraction {
                selection = await self.pipeline.inspectSelection(at: pointCG, in: frameBootstrap, enableCDP: nil)
                guard !Task.isCancelled, self.captureGeneration == generation else { return }
                if let selection {
                    self.applySurfaceToActiveSession(selection.surface)
                }
                guard !Task.isCancelled, self.captureGeneration == generation else { return }
            }

            let resolvedSurface = self.session?.surface ?? selection?.surface ?? initialSurface
            var selectedDraft: AnnotationDraft?
            if isTextExtraction, var draft = initialDraft, let selection {
                let viewportBounds = frameBootstrap.surface.windowBounds ?? frameBootstrap.displayBounds
                let target = preserveBounds
                    ? self.validIntersectingTarget(selection.element, rectCG: draft.bounds)
                    : TargetPipeline.filterTextHoverCandidate(selection.element, viewportBounds: viewportBounds)
                let probe = preserveBounds ? draft.bounds : target?.screenRect ?? draft.bounds
                await draft.readSelection(target: target, selection: selection, isDrag: preserveBounds) {
                    if frameBootstrap.secureFieldBounds().contains(where: { $0.cgRect.intersects(probe.cgRect) }) {
                        return TextExtractionResult(source: .redactedSecureField)
                    }
                    // Without a frame the AX reader accepts whatever is focused.
                    // Only the clicked control can provide a reliable fallback.
                    return await self.pipeline.extractText(
                        in: probe,
                        frozenImage: frameBootstrap.frozenImage,
                        imageOriginPoints: frameBootstrap.imageOriginPoints,
                        displayScale: frameBootstrap.displayScale,
                        hitMeta: target,
                        targetPID: frameBootstrap.frozenImage == nil ? nil : resolvedSurface.pid
                    )
                }
                guard !Task.isCancelled, self.captureGeneration == generation else { return }
                draft.surface = resolvedSurface
                if let webFrame = selection.webAreaFrame { draft.webAreaFrame = webFrame }
                selectedDraft = draft

                // Publish the quote before waiting for scroll anchors. Return
                // can submit this draft while the AX server is still busy.
                let savedID = self.pendingSavedAnnotationIDByDraftID[token]
                if self.pendingDraftContextID == token {
                    self.pendingDraft = draft
                    self.popoverPanel?.updateDisplayedDraftMetadata(draft)
                    self.overlayPanel?.canvasView.needsDisplay = true
                } else if savedID == nil || self.session?.annotations.contains(where: { $0.id == savedID }) != true {
                    return
                }
                self.collectNearbyText(for: draft, token: token, in: frameBootstrap, savedAs: savedID)
            }

            await anchorCaptureTask.value
            guard !Task.isCancelled, self.captureGeneration == generation else { return }
            if let refinedVP = selection?.webAreaFrame, !refinedVP.isEmpty,
               var anchored = self.pendingDraftAnchorsByToken[token],
               anchored.scrollAreaID == nil {
                anchored.viewport = refinedVP
                self.pendingDraftAnchorsByToken[token] = anchored
            }

            if var liveDraft = self.pendingDraft, self.pendingDraftContextID == token {
                guard !isTextExtraction else { return }
                liveDraft.surface = resolvedSurface
                if let webFrame = selection?.webAreaFrame {
                    liveDraft.webAreaFrame = webFrame
                }
                if let selection, let elem = selection.element {
                    if let minOverlap = minOverlapForRegionTarget, let rectHint {
                        if let matched = self.validIntersectingTarget(elem, rectCG: rectHint, minOverlapFraction: minOverlap) {
                            liveDraft.targets = [matched]
                        }
                    } else {
                        liveDraft.targets = [elem]
                        if !preserveBounds {
                            liveDraft.kind = .element
                            liveDraft.bounds = elem.screenRect
                        }
                        if let selText = selection.selectedText, !selText.isEmpty {
                            liveDraft.quotedText = selText
                        }
                    }
                }
                self.pendingDraft = liveDraft
                self.popoverPanel?.updateDisplayedDraftMetadata(liveDraft)
                self.overlayPanel?.canvasView.needsDisplay = true
                return
            }

            if let savedID = self.pendingSavedAnnotationIDByDraftID.removeValue(forKey: token),
               var activeSession = self.session,
               let idx = activeSession.annotations.firstIndex(where: { $0.id == savedID }) {
                var ann = activeSession.annotations[idx]
                if let anchors = self.pendingDraftAnchorsByToken.removeValue(forKey: token) {
                    if let existing = self.liveAnchorsByAnnotationID[savedID], existing.directAnchor != nil {
                        // Already bound with a live direct anchor.
                    } else {
                        self.liveAnchorsByAnnotationID[savedID] = anchors
                    }
                }
                if let frameID {
                    ann.frameId = frameID
                }
                if let selectedDraft {
                    ann.textLineBounds = selectedDraft.textLineBounds
                    ann.bounds = selectedDraft.bounds
                    ann.quotedText = selectedDraft.quotedText
                    ann.targets = selectedDraft.targets
                } else if let selection, let elem = selection.element, ann.kind != .multiElement {
                    if let minOverlap = minOverlapForRegionTarget, let rectHint {
                        if let matched = self.validIntersectingTarget(elem, rectCG: rectHint, minOverlapFraction: minOverlap) {
                            ann.targets = [matched]
                        }
                    } else {
                        ann.targets = [elem]
                    }
                }
                if ann.frameId != activeSession.annotations[idx].frameId ||
                    ann.bounds != activeSession.annotations[idx].bounds {
                    ann.cropImagePath = nil
                    ann.clipId = nil
                }
                activeSession.annotations[idx] = ann
                let secureBounds = selection.map { frameBootstrap.secureFieldBounds(including: $0) }
                    ?? frameBootstrap.secureFieldBounds()
                activeSession.prepareImagePrivacy(additionalBounds: secureBounds, frameID: ann.frameId)
                let masks = activeSession.imageRedactions(for: ann.frameId)
                activeSession.invalidateComposites(affectedBy: [ann])
                ann = activeSession.annotations[idx]
                self.session = activeSession
                self.sessionCacheByWindowKey[self.windowSessionKey(for: activeSession.surface)] = activeSession

                let frozenImage = frameBootstrap.frozenImage
                let origin = frameBootstrap.imageOriginPoints
                let scale = frameBootstrap.displayScale
                let sessionID = activeSession.id
                let snapshot = activeSession
                let color = self.markerColor
                let storeRef = self.store
                let clipRef = self.clipCache
                let annSnapshot = ann
                self.enqueuePersistence { [weak self] in
                    let images = storeRef.prepareExportImages(for: sessionID)
                    var cropPath = annSnapshot.cropImagePath
                    var clipId = annSnapshot.clipId
                    if let frozenCG = frozenImage?.cgImage,
                       let cropData = ImageRenderer.renderCrop(
                           freezeImage: frozenCG,
                           annotation: annSnapshot,
                           padding: 56,
                           displayScale: scale,
                           imageOriginPoints: origin,
                           markerColor: color,
                           windowBounds: frameBootstrap.surface.windowBounds,
                           redactionBounds: masks.bounds
                       ),
                       let savedPath = try? images.stage(
                           cropData,
                           filename: masks.filename("crop_\(sessionID)_\(annSnapshot.id).png")
                       ) {
                        cropPath = savedPath
                        if let clip = try? clipRef.registerPNGData(cropData) {
                            clipId = clip.id
                        }
                    }
                    // Publish the new frame and pin together. A concurrent reply
                    // or deletion must survive delayed visual enrichment.
                    let updated = try? storeRef.updateSession(id: sessionID, images: images) { stored in
                        guard let index = stored.annotations.firstIndex(where: { $0.id == savedID }) else { return }
                        stored.mergeImagePrivacy(from: snapshot)
                        if let id = annSnapshot.frameId, let frame = snapshot.frames?.first(where: { $0.id == id }) {
                            var frames = stored.frames ?? []
                            if let i = frames.firstIndex(where: { $0.id == id }) {
                                frames[i].rawImagePath = frame.rawImagePath ?? frames[i].rawImagePath
                            } else {
                                frames.append(frame)
                            }
                            stored.frames = frames
                            stored.rawFreezeImagePath = frames.first(where: { $0.id == id })?.rawImagePath
                            stored.imageOriginPoints = frame.imageOriginPoints
                        }
                        stored.annotations[index].frameId = annSnapshot.frameId
                        stored.annotations[index].targets = annSnapshot.targets
                        stored.annotations[index].bounds = annSnapshot.bounds
                        stored.annotations[index].textLineBounds = annSnapshot.textLineBounds
                        stored.annotations[index].quotedText = annSnapshot.quotedText
                        stored.annotations[index].cropImagePath = cropPath
                        stored.annotations[index].clipId = clipId
                        stored.invalidateComposites(affectedBy: [annSnapshot])
                    }
                    guard let saved = updated?.annotations.first(where: { $0.id == savedID }) else { return }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if let frozenImage, let frameID = saved.frameId {
                            self.enqueueFrameCache(FrameImageCache(
                                source: snapshot, pinID: savedID, frameID: frameID, image: frozenImage, color: color
                            ))
                        }
                        if var cur = self.session, cur.id == sessionID,
                           let i = cur.annotations.firstIndex(where: { $0.id == savedID && $0.frameId == annSnapshot.frameId }) {
                            cur.annotations[i].cropImagePath = saved.cropImagePath
                            cur.annotations[i].clipId = saved.clipId
                            cur.prepareImagePrivacy()
                            self.session = cur
                            self.sessionCacheByWindowKey[self.windowSessionKey(for: cur.surface)] = cur
                        }
                        self.reloadSessionFromStoreIfChanged(force: true)
                    }
                }
                self.overlayPanel?.canvasView.needsDisplay = true
            }
        }
    }

    /// Live/frozen and window changes carry no new pins. Publishing the whole
    /// in-memory session here can duplicate a submission still saving its crop.
    private func persistSessionContext(_ context: AnnotationSession) {
        guard sessionPersistedInStore, !context.annotations.isEmpty else { return }
        let store = store
        enqueuePersistence {
            _ = try? store.updateSession(id: context.id) { stored in
                stored.surface = context.surface
                stored.title = context.title
                stored.frozen = context.frozen
            }
        }
    }

    private func enqueuePersistence(_ work: @escaping @Sendable () async -> Void) {
        let previous = persistenceChainTask
        persistenceChainToken &+= 1
        let token = persistenceChainToken
        let next = Task.detached(priority: .userInitiated) { [weak self] in
            if let previous {
                _ = await previous.value
            }
            await work()
            await MainActor.run { [weak self] in
                guard let self, self.persistenceChainToken == token else { return }
                self.persistenceChainTask = nil
            }
        }
        persistenceChainTask = next
    }

    /// Only one full-resolution job may render at a time. These jobs never
    /// block the next note, but a complete export or quit waits for both queues.
    private func enqueueFrameCache(_ job: FrameImageCache) {
        // Keep the newest version of each queued frame. A burst of pins in one
        // window should need at most the active render and one final render.
        frameJobs.removeAll { $0.source.id == job.source.id && $0.frameID == job.frameID }
        frameJobs.append(job)
        guard imageCacheTask == nil else { return }
        imageCacheTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.imageCacheTask = nil }
            let store = self.store
            while !self.frameJobs.isEmpty {
                let next = self.frameJobs.removeFirst()
                let rendered = await Task.detached(priority: .utility) {
                    try? next.render(store: store)
                }.value
                if rendered == true {
                    self.reloadSessionFromStoreIfChanged(force: true)
                } else if rendered == nil, self.session?.id == next.source.id {
                    self.showTransientBanner("Pin saved · Full image unavailable", tone: .caution)
                    self.syncUIState()
                }
            }
        }
    }
    var isPersisting: Bool {
        draftEnrichmentTask != nil || persistenceChainTask != nil || imageCacheTask != nil
    }

    /// Serialize retries with ordinary submissions. Retrying after recovery
    /// may never publish a duplicate of a pin already saved on dismissal.
    func retryUnsavedPins() {
        guard !uncommittedPins.isEmpty else { return }
        let failedIDs = uncommittedPins.map(\.pin.id), store = store, clips = clipCache
        enqueuePersistence { [weak self] in
            for id in failedIDs {
                // A Clear, another Retry or a newer edit may have finished ahead of us.
                guard let item = await self?.uncommittedPins.first(where: { $0.pin.id == id }) else { continue }
                do {
                    try item.commit(store: store, clips: clips)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.uncommittedPins.removeAll { $0.pin.id == item.pin.id }
                        if self.latestSubmission?.pin == item.pin.id { self.latestSubmission = nil }
                        if self.isActive, self.unsavedPinCount == 0 {
                            self.reloadSessionFromStoreIfChanged(force: true)
                            self.showTransientBanner("Saved", tone: .accent)
                            self.syncUIState()
                        }
                    }
                } catch {
                    // Keep this pin available for the next retry or Copy Notes.
                    continue
                }
            }
        }
    }

    public func flushPendingPersistence() async {
        while isPersisting {
            await draftEnrichmentTask?.value
            await persistenceChainTask?.value
            await imageCacheTask?.value
        }
    }

    func prepareToQuit() async -> Bool {
        cancelCaptureWork()
        await flushPendingPersistence()
        retryUnsavedPins()
        await flushPendingPersistence()
        await finishPendingCopy()
        _ = await inactiveCopy?.value
        await exporter.finishLastSessionCopy()
        return unsavedPinCount == 0
    }

    @discardableResult
    func copyUnsavedNotes() -> Bool {
        guard !uncommittedPins.isEmpty else { return false }
        return exporter.writeToPasteboard(markdown: unsavedNotes, pngData: nil) != nil
    }

    public func similarSelectableElements() -> [TargetElementMeta] {
        let seeds = multiSelectedElements
        guard !seeds.isEmpty, let cached = bootstrap?.warmUp?.cachedElements, !cached.isEmpty else {
            return []
        }
        let dx = Double(currentContentShift.x - bootstrapWarmUpShift.x)
        let dy = Double(currentContentShift.y - bootstrapWarmUpShift.y)
        let shiftedCandidates: [TargetElementMeta]
        if abs(dx) > 0.01 || abs(dy) > 0.01 {
            shiftedCandidates = cached.map { item in
                var copy = item
                copy.screenRect = TargetPipeline.offsetRect(item.screenRect, dx: dx, dy: dy)
                return copy
            }
        } else {
            shiftedCandidates = cached
        }
        let vp = activeScrollViewport ?? bootstrap?.warmUp?.webArea?.frame ?? activeTargetWindowBounds
        return TargetPipeline.findSimilarElements(matching: seeds, candidates: shiftedCandidates, viewport: vp)
    }

    public func selectSimilarElements() {
        let matches = similarSelectableElements()
        guard !matches.isEmpty else { return }
        addMultiSelectedElements(matches)
    }

    public func clearMultiSelection(sync: Bool = true) {
        guard !multiSelectedEntries.isEmpty else { return }
        multiSelectedEntries = []
        if statusBannerMessage?.contains("selected") == true {
            let base = basePermissionBanner(for: bootstrap?.permissions)
            setPersistentBanner(base.message, tone: base.tone)
        }
        if sync {
            syncUIState()
        }
    }

    public func commitMultiSelectionDraft() {
        guard !multiSelectedEntries.isEmpty else { return }
        let snapshotEntries = multiSelectedEntries
        clearMultiSelection(sync: true)
        guard let activeSession = session, let activeBootstrap = bootstrap else { return }

        let normalized = snapshotEntries.map { entry -> TargetElementMeta in
            let dx = Double(currentContentShift.x - entry.captureShift.x)
            let dy = Double(currentContentShift.y - entry.captureShift.y)
            var copy = entry.element
            copy.screenRect = TargetPipeline.offsetRect(entry.element.screenRect, dx: dx, dy: dy)
            return copy
        }
        let unionRect = normalized.dropFirst().reduce(normalized[0].screenRect) {
            $0.union($1.screenRect)
        }
        let center = CGPoint(
            x: unionRect.x + unionRect.width * 0.5,
            y: unionRect.y + unionRect.height * 0.5
        )
        let kind: AnnotationKind = normalized.count > 1 ? .multiElement : .element
        let webFrame = activeBootstrap.warmUp?.webArea?.frame ?? activeScrollViewport
        let draft = AnnotationDraft(
            kind: kind,
            bounds: unionRect,
            targets: normalized,
            quotedText: nil,
            layoutIntent: .feedback,
            surface: activeSession.surface,
            webAreaFrame: webFrame
        )
        let token = openComposerForDraft(draft)
        beginBackgroundDraftEnrichment(
            token: token,
            pointCG: center,
            rectHint: unionRect,
            initialSurface: activeSession.surface,
            inspectElement: false,
            isTextExtraction: false,
            preserveBounds: true
        )
    }

    private func isSameMultiElement(_ lhs: TargetElementMeta, _ rhs: TargetElementMeta) -> Bool {
        lhs.role == rhs.role &&
            abs(lhs.screenRect.x - rhs.screenRect.x) <= 3.0 &&
            abs(lhs.screenRect.y - rhs.screenRect.y) <= 3.0 &&
            abs(lhs.screenRect.width - rhs.screenRect.width) <= 3.0 &&
            abs(lhs.screenRect.height - rhs.screenRect.height) <= 3.0
    }

    private func addMultiSelectedElements(_ elements: [TargetElementMeta]) {
        let currentShift = currentContentShift
        let projected = multiSelectedElements
        var added = false
        for elem in elements {
            let existsInExisting = projected.contains { isSameMultiElement($0, elem) }
            let existsInEntries = multiSelectedEntries.contains { entry in
                let dx = Double(currentShift.x - entry.captureShift.x)
                let dy = Double(currentShift.y - entry.captureShift.y)
                var shifted = entry.element
                shifted.screenRect = TargetPipeline.offsetRect(entry.element.screenRect, dx: dx, dy: dy)
                return isSameMultiElement(shifted, elem)
            }
            if !existsInExisting && !existsInEntries {
                multiSelectedEntries.append(MultiSelectedEntry(element: elem, captureShift: currentShift))
                added = true
            }
        }
        if added {
            syncUIState()
        }
    }

    private func toggleMultiSelectedElement(_ element: TargetElementMeta) {
        let projected = multiSelectedElements
        if let idx = projected.firstIndex(where: { isSameMultiElement($0, element) }) {
            multiSelectedEntries.remove(at: idx)
        } else {
            multiSelectedEntries.append(MultiSelectedEntry(element: element, captureShift: currentContentShift))
        }
        if multiSelectedEntries.isEmpty, statusBannerMessage?.contains("selected") == true {
            let base = basePermissionBanner(for: bootstrap?.permissions)
            setPersistentBanner(base.message, tone: base.tone)
        }
        syncUIState()
    }

    // MARK: - Composer & Annotation CRUD

    private func collectNearbyText(
        for draft: AnnotationDraft,
        token: UUID,
        in capture: CaptureSessionBootstrap,
        savedAs pinID: String? = nil
    ) {
        guard !draft.containsSecureText else { return }
        if draft.kind == .textSelection, draft.quotedText == nil {
            // Keep the selected geometry even if Vision timed out. A second
            // broader pass cannot tell us which words the user selected.
            if statusBannerTone != .danger {
                showTransientBanner("Couldn’t read text · Selection kept", tone: .caution, duration: 3)
                syncUIState()
            }
            return
        }
        let excluded = draft.nearbyTextExclusions
        var source = capture
        // The nearby crop is wider than the selection. Use only the filtered
        // AX cache when a known password field could be inside it.
        if !capture.secureFieldBounds().isEmpty { source.frozenImage = nil }
        let bounds = draft.bounds
        nearbyText.start(token, savedAs: pinID) { [pipeline, source] in
            await pipeline.collectNearbyText(around: bounds, excluding: excluded, in: source)
        } publish: { [weak self] id, labels in
            guard let self, var current = self.session,
                  let index = current.annotations.firstIndex(where: { $0.id == id }),
                  current.annotations[index].quotedText != ReticleConstants.redactedSecureFieldValue,
                  !current.annotations[index].targets.contains(where: \.isSecureField) else { return }
            current.annotations[index].nearbyText = labels
            self.session = current
            self.sessionCacheByWindowKey[self.windowSessionKey(for: current.surface)] = current
            let storeRef = self.store
            self.enqueuePersistence { [weak self] in
                _ = try? storeRef.updateAnnotation(id: id) { ann in
                    guard ann.quotedText != ReticleConstants.redactedSecureFieldValue,
                          !ann.targets.contains(where: \.isSecureField) else { return }
                    ann.nearbyText = labels
                }
                await self?.reloadSessionFromStoreIfChanged(force: true)
            }
        }
    }

    @discardableResult
    private func openComposerForDraft(_ draft: AnnotationDraft) -> UUID {
        let token = UUID()
        guard let session else { return token }
        hoverQueue.invalidate()
        cancelOpenDraft()

        pendingDraftContextID = token
        pendingDraftFrameID = frozen ? currentFrameID : nil
        pendingDraftCaptureShift = currentContentShift
        if draft.kind == .textSelection {
            // An optional wide scan can block even a small quote in Vision.
            // Start this draft's nearby scan only after resolving the quote.
            nearbyText.cancelAll()
        }

        let nextPin = (session.annotations.map(\.pinNumber).max() ?? 0) + 1
        activeAnnotationID = nil
        ensurePopoverPanel().showDraft(
            draft,
            pinNumber: nextPin,
            anchorCG: draft.bounds
        )
        pendingDraft = draft
        pendingDraftPinNumber = nextPin
        overlayPanel?.canvasView.needsDisplay = true
        return token
    }

    private func applySurface(_ surface: TargetSurfaceContext, to session: inout AnnotationSession) {
        var merged = surface
        let existing = session.surface
        let sameWindow = existing.pid != nil && existing.pid == surface.pid &&
            (existing.windowID == nil || surface.windowID == nil || existing.windowID == surface.windowID)
        if sameWindow {
            let incomingVC = surface.viewContext?.trimmingCharacters(in: .whitespacesAndNewlines)
            if incomingVC == nil || incomingVC?.isEmpty == true {
                merged.viewContext = existing.viewContext
            }
            if let existingWeb = existing.web {
                if var incomingWeb = surface.web {
                    if incomingWeb.url == nil || incomingWeb.url?.isEmpty == true {
                        incomingWeb.url = existingWeb.url
                    }
                    if incomingWeb.pageTitle == nil || incomingWeb.pageTitle?.isEmpty == true {
                        incomingWeb.pageTitle = existingWeb.pageTitle
                    }
                    incomingWeb.cdpConnected = incomingWeb.cdpConnected || existingWeb.cdpConnected
                    merged.web = incomingWeb
                } else if merged.surfaceKind == .webBrowser {
                    merged.web = existingWeb
                }
            }
        }
        session.surface = merged
        session.title = AnnotationSession.deriveTitle(from: merged)
    }

    private func applySurfaceToActiveSession(_ surface: TargetSurfaceContext) {
        guard var current = session else { return }
        if SessionSyncPolicy.didSwitchWebTab(
            from: current.surface,
            probedURL: surface.web?.url,
            probedPageTitle: surface.web?.pageTitle,
            probedWindowTitle: surface.windowTitle,
            probedHasWebArea: surface.web != nil
        ) {
            handleDetectedWebTabSwitch(
                probedWebArea: WebAreaAXContext(
                    url: surface.web?.url,
                    pageTitle: surface.web?.pageTitle,
                    hasWebArea: true,
                    frame: bootstrap?.warmUp?.webArea?.frame
                ),
                probedWindowTitle: surface.windowTitle,
                probedWindowBounds: surface.windowBounds
            )
            return
        }
        let oldKey = windowSessionKey(for: current.surface)
        let previousSurface = current.surface
        let previousTitle = current.title
        applySurface(surface, to: &current)
        if current.surface != previousSurface || current.title != previousTitle {
            self.session = current
            let newKey = windowSessionKey(for: current.surface)
            if newKey != oldKey {
                sessionCacheByWindowKey.removeValue(forKey: oldKey)
                if let savedScroll = scrollStateByWindowKey.removeValue(forKey: oldKey) {
                    scrollStateByWindowKey[newKey] = savedScroll
                }
            }
            sessionCacheByWindowKey[newKey] = current
            if sessionPersistedInStore {
                hasUnpersistedSessionChanges = true
            }
        }
    }

    public func openComposerForExistingAnnotation(_ annotation: Annotation) {
        hoverQueue.invalidate()
        cancelOpenDraft()
        pendingDraft = nil
        pendingDraftPinNumber = nil
        hoveredPinAnnotationID = nil
        activeAnnotationID = annotation.id
        let anchorRect = projectedAnnotationsForActiveCanvas()
            .first(where: { $0.annotation.id == annotation.id })?.bounds ?? annotation.bounds
        ensurePopoverPanel().showAnnotation(annotation, anchorCG: anchorRect)
        overlayPanel?.canvasView.needsDisplay = true
    }

    public func updateAnnotationComment(id: String, comment: String) {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitEdit(.comment(trimmed), to: id)
    }

    /// The composer and Copy see the edit immediately. The store may still
    /// be rendering the pin's first crop, so serialize the write behind it.
    private func submitEdit(_ action: PinEdit.Action, to id: String) {
        guard let original = session?.annotations.first(where: { $0.id == id }) else {
            setPersistentBanner("Pin unavailable · Copy your text before closing", tone: .danger)
            syncUIState()
            return
        }
        let edit = PinEdit(action)
        var preview = original
        edit.apply(to: &preview)
        replaceAnnotationInSession(preview)
        if case .comment = action {
            if activeAnnotationID == id {
                activeAnnotationID = nil
                popoverPanel?.closeComposer()
            }
        } else {
            popoverPanel?.updateDisplayedAnnotation(preview)
        }
        if sessionPersistedInStore {
            enqueueEdit(edit, to: original)
        }
        syncUIState()
    }

    private func enqueueEdit(_ edit: PinEdit, to pin: Annotation) {
        let sessionID = pin.sessionId, id = pin.id, store = store, clips = clipCache
        pendingEdits[sessionID, default: 0] += 1
        latestSubmission = (sessionID, id)
        enqueuePersistence { [weak self] in
            // Read the recovery record only now. The previous operation may
            // have failed, been retried or been restored by Undo.
            let previous = await self?.uncommittedPins.first { $0.pin.id == id }
            var item = previous ?? UncommittedPin(editing: pin)
            item.append(edit)
            do {
                try item.commit(store: store, clips: clips)
                await self?.finishPinEdit(item, saved: true)
            } catch {
                await self?.finishPinEdit(item, saved: false)
            }
        }
    }

    private func finishPinEdit(_ item: UncommittedPin, saved: Bool) async {
        let id = item.pin.id, sessionID = item.pin.sessionId
        let index = uncommittedPins.firstIndex { $0.pin.id == id }
        if saved {
            if let index {
                uncommittedPins.remove(at: index)
                if session?.id == sessionID, uncommittedPins.isEmpty {
                    showTransientBanner("Saved", tone: .accent)
                }
            }
            if latestSubmission?.pin == id { latestSubmission = nil }
        } else {
            if let index { uncommittedPins[index] = item } else { uncommittedPins.append(item) }
            if latestSubmission == nil { latestSubmission = (sessionID, id) }
        }
        await finishEdit(in: sessionID, warning: saved ? nil : "Edit unsaved · Retry from the menu bar")
    }

    /// A refresh can include new replies even while a local edit needs Retry.
    /// Replay that edit only on a matching row, never reinsert a deleted pin.
    private func applyingUnsavedEdits(to stored: AnnotationSession) -> AnnotationSession {
        var result = stored
        for item in uncommittedPins where item.pin.sessionId == stored.id {
            if let index = result.annotations.firstIndex(where: { $0.id == item.pin.id }) {
                item.applyEdits(to: &result.annotations[index])
            }
        }
        return result
    }

    private func frameForNewPin(
        _ pinID: String, draft: AnnotationDraft, token: UUID?, in session: inout AnnotationSession
    ) -> String? {
        guard !frozen, let capture = bootstrap else { return currentFrameID }
        let captured = token == nil ? currentFrameID : pendingDraftFrameID
        if capture.captureSuspension == nil, capture.captureError == nil, let captured { return captured }

        // A nil frame ID means the legacy exporter may use any available
        // snapshot. Give notes without pixels their own geometry instead.
        // A late successful capture can move a fast submission to its frame.
        let origin = PointF(cgPoint: capture.imageOriginPoints)
        if let frame = session.frames?.last(where: {
            $0.id.hasPrefix("text_") && $0.rawImagePath == nil && $0.compositeImagePath == nil &&
                $0.imageOriginPoints == origin && $0.displayScale == capture.displayScale &&
                $0.windowBounds == draft.surface.windowBounds && $0.url == draft.surface.web?.url
        }) {
            return frame.id
        }
        let frame = CaptureFrame(
            id: "text_\(pinID)", imageOriginPoints: origin, displayScale: capture.displayScale,
            windowBounds: draft.surface.windowBounds, webAreaFrame: draft.webAreaFrame,
            url: draft.surface.web?.url, pageTitle: draft.surface.web?.pageTitle,
            windowTitle: draft.surface.windowTitle, viewContext: draft.surface.viewContext
        )
        session.frames = (session.frames ?? []) + [frame]
        return frame.id
    }

    public func saveNewAnnotation(
        from draft: AnnotationDraft,
        comment: String
    ) {
        guard var currentSession = session else { return }
        let trimmedComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedComment.isEmpty else { return }

        let contextToken = pendingDraftContextID
        pendingDraftContextID = nil
        let capturedAnchors = contextToken.flatMap { pendingDraftAnchorsByToken.removeValue(forKey: $0) }
        let activeDraft = pendingDraft ?? draft

        let nextPin = (currentSession.annotations.map(\.pinNumber).max() ?? 0) + 1
        let savedID = Annotation.makeID()
        let frameID = frameForNewPin(savedID, draft: activeDraft, token: contextToken, in: &currentSession)
        if activeDraft.containsSecureText, let contextToken { nearbyText.cancel(contextToken) }
        let annotation = Annotation(
            id: savedID,
            pinNumber: nextPin,
            sessionId: currentSession.id,
            kind: activeDraft.kind,
            layoutIntent: activeDraft.layoutIntent,
            intent: .change,
            severity: .important,
            status: .pending,
            comment: trimmedComment,
            quotedText: activeDraft.quotedText,
            nearbyText: contextToken.flatMap { nearbyText.submit($0, as: savedID) },
            bounds: activeDraft.bounds,
            targets: activeDraft.targets,
            frameId: frameID,
            textLineBounds: activeDraft.textLineBounds,
            proposedBounds: activeDraft.proposedBounds
        )
        if let contextToken, draftEnrichmentID == contextToken {
            pendingSavedAnnotationIDByDraftID[contextToken] = annotation.id
        }
        if let capturedAnchors {
            liveAnchorsByAnnotationID[annotation.id] = capturedAnchors
        } else {
            liveAnchorsByAnnotationID[annotation.id] = AnnotationLiveAnchorState(
                directAnchor: nil,
                captureContentShift: pendingDraftCaptureShift,
                viewport: activeDraft.webAreaFrame ?? activeScrollViewport ?? activeDraft.surface.windowBounds
            )
        }

        if let frameID,
           let fIdx = currentSession.frames?.firstIndex(where: { $0.id == frameID }) {
            if currentSession.frames?[fIdx].webAreaFrame == nil, let webArea = activeDraft.webAreaFrame {
                currentSession.frames?[fIdx].webAreaFrame = webArea
            }
            if let url = activeDraft.surface.web?.url, !url.isEmpty, currentSession.frames?[fIdx].url == nil {
                currentSession.frames?[fIdx].url = url
                currentSession.frames?[fIdx].pageTitle = activeDraft.surface.web?.pageTitle
            }
        }

        let derivedTitle = AnnotationSession.deriveTitle(from: activeDraft.surface)
        let metadataChanged = (
            currentSession.surface != activeDraft.surface ||
            currentSession.title != derivedTitle ||
            hasUnpersistedSessionChanges
        )
        applySurface(activeDraft.surface, to: &currentSession)
        currentSession.annotations.append(annotation)
        let frozenImage = imageForAnnotation(annotation)
        currentSession.prepareImagePrivacy(
            additionalBounds: bootstrap?.secureFieldBounds(including: annotation.targets.first) ?? [],
            frameID: annotation.frameId
        )
        let masks = currentSession.imageRedactions(for: annotation.frameId)
        currentSession.invalidateComposites(affectedBy: [annotation])

        let shouldCreateSession = !sessionPersistedInStore
        sessionPersistedInStore = true
        hasUnpersistedSessionChanges = false

        // Commit immediately to in-memory state and close composer (<2ms on MainActor).
        self.session = currentSession
        sessionCacheByWindowKey[windowSessionKey(for: currentSession.surface)] = currentSession
        self.activeAnnotationID = nil
        self.pendingDraft = nil
        self.pendingDraftPinNumber = nil
        popoverPanel?.closeComposer()
        overlayPanel?.canvasView.playPinDropped(annotation: annotation)
        syncUIState()

        let activeFrame = currentSession.frames?.first(where: { $0.id == annotation.frameId })
        let imageOriginPoints = activeFrame?.imageOriginPoints.cgPoint ?? bootstrap?.imageOriginPoints ?? .zero
        let displayScale = activeFrame?.displayScale ?? currentSession.surface.displayScale
        let color = markerColor
        let sessionSnapshot = currentSession
        let storeRef = store
        let clipRef = clipCache
        let activeFrameIDForSave = annotation.frameId
        latestSubmission = (sessionSnapshot.id, savedID)
        retryUnsavedPins()
        enqueuePersistence { [weak self] in
            let images = storeRef.prepareExportImages(for: sessionSnapshot.id)
            var persistedAnn = annotation
            let cropData = frozenImage.flatMap { image in
                ImageRenderer.renderCrop(
                   freezeImage: image.cgImage,
                   annotation: persistedAnn,
                   padding: 56,
                   displayScale: displayScale,
                   imageOriginPoints: imageOriginPoints,
                   markerColor: color,
                   windowBounds: activeFrame?.windowBounds ?? sessionSnapshot.surface.windowBounds,
                   redactionBounds: masks.bounds
                )
            }
            if let cropData, let cropPath = try? images.stage(
                   cropData,
                   filename: masks.filename("crop_\(sessionSnapshot.id)_\(persistedAnn.id).png")
               ) {
                persistedAnn.cropImagePath = cropPath
                if let clip = try? clipRef.registerPNGData(cropData) {
                    persistedAnn.clipId = clip.id
                }
            }

            do {
                if shouldCreateSession {
                    var initialSession = sessionSnapshot
                    if let idx = initialSession.annotations.firstIndex(where: { $0.id == savedID }) {
                        initialSession.annotations[idx] = persistedAnn
                    }
                    let committed = try storeRef.upsertSession(initialSession, images: images)
                    persistedAnn = committed.annotations.first { $0.id == savedID } ?? persistedAnn
                } else {
                    persistedAnn = try storeRef.addAnnotation(
                        persistedAnn,
                        toSession: sessionSnapshot.id,
                        surface: metadataChanged ? sessionSnapshot.surface : nil,
                        title: metadataChanged ? sessionSnapshot.title : nil,
                        frames: sessionSnapshot.frames,
                        imagePrivacy: sessionSnapshot,
                        rawFreezeImagePath: sessionSnapshot.rawFreezeImagePath,
                        imageOriginPoints: sessionSnapshot.imageOriginPoints,
                        frozen: sessionSnapshot.frozen,
                        images: images
                    )
                }
                let cropPath = persistedAnn.cropImagePath
                let clipId = persistedAnn.clipId
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.latestSubmission?.pin == savedID { self.latestSubmission = nil }
                    if let frozenImage, let frameID = activeFrameIDForSave {
                        self.enqueueFrameCache(FrameImageCache(
                            source: sessionSnapshot, pinID: savedID, frameID: frameID,
                            image: frozenImage, color: color
                        ))
                    }
                    if var cur = self.session, cur.id == sessionSnapshot.id {
                        if let idx = cur.annotations.firstIndex(where: { $0.id == savedID && $0.frameId == annotation.frameId }) {
                            cur.annotations[idx].cropImagePath = cropPath
                            cur.annotations[idx].clipId = clipId
                        }
                        cur.prepareImagePrivacy()
                        self.session = cur
                        self.sessionCacheByWindowKey[self.windowSessionKey(for: cur.surface)] = cur
                    }
                    self.reloadSessionFromStoreIfChanged(force: true)
                    if frozenImage != nil, cropPath == nil, self.session?.id == sessionSnapshot.id {
                        self.showTransientBanner("Saved the note without a screenshot", tone: .caution)
                        self.syncUIState()
                    }
                }
            } catch {
                let recovery = UncommittedPin(persistedAnn, in: sessionSnapshot, crop: cropData)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.uncommittedPins.append(recovery)
                    guard self.session?.id == sessionSnapshot.id else { return }
                    self.setPersistentBanner("Pin unsaved · Retry from the menu bar", tone: .danger)
                    self.syncUIState()
                }
            }
        }
    }

    public func sendThreadReply(annotationID: String, body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitEdit(.reply(trimmed), to: annotationID)
    }

    public func resolveAnnotation(id: String) {
        submitEdit(.resolve, to: id)
    }

    public func dismissAnnotation(id: String) {
        submitEdit(.dismiss, to: id)
    }

    public func deleteAnnotation(id: String) {
        removePins(ids: [id])
    }

    public func clearAnnotations() {
        guard let session else { return }
        removePins(ids: Set(session.annotations.map(\.id)))
    }

    private func removePins(ids: Set<String>, afterCopy: Bool = false) {
        applyRemoval(ids: ids, afterCopy: afterCopy)
    }

    private func applyRemoval(ids: Set<String>, afterCopy: Bool, copied: AnnotationSession? = nil) {
        guard let local = session, local.annotations.contains(where: { ids.contains($0.id) }) else { return }
        let activeID = currentFrameID
        let deferred = persistenceChainTask != nil || uncommittedPins.contains { ids.contains($0.pin.id) }
        var removal: RemovedPins?
        do {
            let updated = try editPins(localOnly: deferred) { current in
                let unchanged = copied.map { SessionSyncPolicy.unchangedPinIDs(from: $0, in: current) } ?? ids
                removal = current.removePins(ids: ids.intersection(unchanged), keepingFrame: activeID)
            }
            guard let removal, !removal.annotations.isEmpty else { return }
            let ids = Set(removal.annotations.map(\.id))
            nearbyText.cancel(pins: ids)
            let anchors = liveAnchorsByAnnotationID.filter { ids.contains($0.key) }
            let entry = PinRemoval(pins: removal, anchors: anchors)
            removalHistory.append(entry)
            if deferred { enqueueRemoval(entry, frameID: activeID, copied: copied) }
            if removalHistory.count > 10 { removalHistory.removeFirst() }
            for pin in removal.annotations { liveAnchorsByAnnotationID.removeValue(forKey: pin.id) }
            if let hoveredPinAnnotationID, ids.contains(hoveredPinAnnotationID) {
                self.hoveredPinAnnotationID = nil
            }
            if let activeAnnotationID, ids.contains(activeAnnotationID) {
                popoverPanel?.closeComposer()
                self.activeAnnotationID = nil
            }
            if updated.annotations.isEmpty {
                multiSelectedEntries = []
                toolbarPanel?.playClearWiggle()
            }
            let count = removal.annotations.count
            let verb = afterCopy ? "Copied and cleared" : "Removed"
            let label = count == 1 ? "pin #\(removal.annotations[0].pinNumber)" : "\(count) pins"
            let undo = isCapturingInput ? "⌘Z to undo" : "Undo in Settings"
            showTransientBanner("\(verb) \(label) · \(undo)", tone: .neutral, duration: 3.0)
        } catch {
            setPersistentBanner("Couldn’t remove pins. \(error.localizedDescription)", tone: .danger)
        }
        syncUIState()
    }

    func undoRemoval() {
        guard canUndoRemoval, let entry = removalHistory.last else { return }
        do {
            let deferred = persistenceChainTask != nil || !entry.unsaved.isEmpty
            var restored: [Annotation] = []
            let restore = deferred ? entry.pins : (entry.committed ?? entry.pins)
            _ = try editPins(localOnly: deferred) { restored = $0.restorePins(restore) }
            removalHistory.removeLast()
            if deferred { enqueueRestoration(entry) }
            for pin in restored {
                if let anchor = entry.anchors[pin.id] { liveAnchorsByAnnotationID[pin.id] = anchor }
            }
            let message = restored.count == 1 ? "Restored pin #\(restored[0].pinNumber)" : "Restored \(restored.count) pins"
            showTransientBanner(message, tone: .accent)
        } catch {
            setPersistentBanner("Couldn’t restore pins. \(error.localizedDescription)", tone: .danger)
        }
        syncUIState()
    }

    // Optimistic edits stay on screen until their ordered write finishes.
    // The durable work owns the original session ID even after Escape or a
    // window switch. Undo consumes the actual saved crop and latest thread.
    private func enqueueRemoval(_ entry: PinRemoval, frameID: String?, copied: AnnotationSession?) {
        let sessionID = entry.pins.sessionID, ids = Set(entry.pins.annotations.map(\.id))
        pendingEdits[sessionID, default: 0] += 1
        let store = store
        enqueuePersistence { [weak self] in
            let failed = await self?.uncommittedPins.filter { ids.contains($0.pin.id) } ?? []
            let persisted = ids.subtracting(failed.filter(\.needsCreation).map(\.pin.id))
            do {
                var removed: RemovedPins?
                if !persisted.isEmpty {
                    try store.updateSession(id: sessionID) { current in
                        let safe = copied.map { SessionSyncPolicy.unchangedPinIDs(from: $0, in: current) } ?? persisted
                        removed = current.removePins(ids: persisted.intersection(safe), keepingFrame: frameID)
                    }
                }
                let committed = removed
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    entry.committed = committed
                    entry.unsaved = failed
                    self.uncommittedPins.removeAll { ids.contains($0.pin.id) }
                    if let latest = self.latestSubmission, ids.contains(latest.pin) { self.latestSubmission = nil }
                }
                await self?.finishEdit(in: sessionID)
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    entry.committed = nil
                    self.removalHistory.removeAll { $0 === entry }
                    if self.session?.id == sessionID { self.session?.restorePins(entry.pins) }
                }
                await self?.finishEdit(in: sessionID, warning: "Couldn’t remove pins.")
            }
        }
    }

    private func enqueueRestoration(_ entry: PinRemoval) {
        let sessionID = entry.pins.sessionID, store = store
        pendingEdits[sessionID, default: 0] += 1
        enqueuePersistence { [weak self] in
            let removed = await entry.committed
            do {
                if let removed, !removed.annotations.isEmpty {
                    try store.updateSession(id: sessionID) { _ = $0.restorePins(removed) }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.uncommittedPins.append(contentsOf: entry.unsaved)
                    if let last = entry.unsaved.last, self.latestSubmission == nil {
                        self.latestSubmission = (last.pin.sessionId, last.pin.id)
                    }
                }
                await self?.finishEdit(in: sessionID)
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.session?.id == sessionID {
                        self.removalHistory.append(entry)
                        _ = self.session?.removePins(ids: Set(entry.pins.annotations.map(\.id)), keepingFrame: self.currentFrameID)
                    }
                }
                await self?.finishEdit(in: sessionID, warning: "Couldn’t restore pins.")
            }
        }
    }

    private func finishEdit(in id: String, warning: String? = nil) async {
        // Keep the preview protected from file notifications until the final
        // edit has a committed snapshot. Never reacquire the writer lock here.
        let generation = captureGeneration
        let snapshot = pendingEdits[id] == 1 && session?.id == id
            ? try? await store.readSnapshotForReview() : nil
        let remaining = (pendingEdits[id] ?? 1) - 1
        pendingEdits[id] = remaining > 0 ? remaining : nil
        guard session?.id == id else { return }
        if let snapshot, remaining == 0, generation == captureGeneration {
            applyStoreSnapshot(snapshot)
        }
        if let warning { setPersistentBanner(warning, tone: .danger) }
        syncUIState()
    }

    private func editPins(localOnly: Bool = false, _ edit: (inout AnnotationSession) -> Void) throws -> AnnotationSession {
        guard var current = session else { throw AnnotationStoreError.sessionNotFound("") }
        if sessionPersistedInStore && !localOnly {
            let local = current
            current = try store.updateSession(id: local.id) { stored in
                stored = SessionSyncPolicy.mergeStoreSession(stored, into: local, preserveUnsavedLocalAnnotations: true)
                edit(&stored)
            }
            current = applyingUnsavedEdits(to: current)
        } else {
            edit(&current)
        }
        session = current
        sessionCacheByWindowKey[windowSessionKey(for: current.surface)] = current
        return current
    }

    private func imageForAnnotation(_ annotation: Annotation) -> SendableCGImage? {
        let frameID = annotation.frameId ?? currentFrameID
        if frameID == currentFrameID, let frozen = bootstrap?.frozenImage { return frozen }
        return recentFrameImage(for: frameID)
    }

    public func copySingleAnnotationCrop(id: String) {
        guard let sessionID = session?.id else { return }
        let revision = exporter.pasteboardRevision
        let previous = pendingCopy
        previous?.cancel()
        if draftEnrichmentTask != nil || persistenceChainTask != nil {
            let generation = captureGeneration
            pendingCopy = Task { @MainActor [weak self] in
                await previous?.value
                guard !Task.isCancelled, let self else { return }
                await self.flushPendingPersistence()
                guard !Task.isCancelled, self.captureGeneration == generation,
                      self.session?.id == sessionID, self.exporter.ownsPasteboard(revision) else { return }
                self.performCopySingleAnnotationCrop(id: id, replacing: revision)
            }
            return
        }
        performCopySingleAnnotationCrop(id: id, replacing: revision)
    }

    private func performCopySingleAnnotationCrop(id: String, replacing revision: Int) {
        guard let session,
              let annotation = session.annotations.first(where: { $0.id == id }) else {
            return
        }
        do {
            let result = try exporter.exportSingleAnnotation(
                annotation,
                in: session,
                frozenImage: imageForAnnotation(annotation)?.cgImage,
                imageOriginPoints: bootstrap?.imageOriginPoints ?? .zero,
                verbosity: verbosity,
                assetMode: .path,
                copyToPasteboard: false
            )
            self.session = result.session
            self.sessionPersistedInStore = true
            self.hasUnpersistedSessionChanges = false
            scheduleDebouncedStoreReload()
            popoverPanel?.updateDisplayedAnnotation(result.annotation)
            guard exporter.writeToPasteboard(
                markdown: result.markdown, pngData: result.cropPNG, replacing: revision
            ) != nil else { return }
            if result.cropPNG != nil {
                showTransientBanner("Copied #\(annotation.pinNumber)", tone: .accent)
            } else {
                showTransientBanner("Copied text · Image unavailable", tone: .caution)
            }
            syncUIState()
        } catch {
            setPersistentBanner("Copy crop failed: \(error.localizedDescription)", tone: .danger)
            syncUIState()
        }
    }

    private var pendingCopy: Task<Void, Never>?

    func finishPendingCopy() async {
        await pendingCopy?.value
    }

    public func copyAllToPasteboard(andDismiss: Bool = false) {
        guard let current = session else { return }
        let ids = Set(current.annotations.filter { $0.status != .dismissed }.map(\.id))
        guard !ids.isEmpty else {
            showTransientBanner("No pins to copy", tone: .neutral, duration: 1.2)
            syncUIState()
            return
        }

        let snapshot = SessionSyncPolicy.exportSelection(from: current, ids: ids)
        let frameID = currentFrameID
        let image = bootstrap?.frozenImage ?? recentFrameImage(for: frameID)
        let images = recentFrameImagesMap()
        let origin = bootstrap?.imageOriginPoints ?? .zero
        let level = verbosity
        // A toolbar click can reach us while the text editor still owns its
        // draft. Only saved pins belong on the clipboard, even for Copy & Close.
        let keepEditing = hasUnsubmittedInput
        let shouldClear = clearAfterCopy && !keepEditing
        let shouldDismiss = andDismiss && !keepEditing
        let text = MarkdownExporter.export(
            session: snapshot,
            options: MarkdownExportOptions(verbosity: level, assetMode: .path, includeResolved: true, includeDismissed: false)
        )
        guard let ownership = exporter.writeToPasteboard(markdown: text, pngData: nil) else {
            setPersistentBanner("Couldn’t copy. Your pins are still here.", tone: .danger)
            syncUIState()
            return
        }

        if shouldDismiss {
            // Tear down the event tap immediately. A slow image must never dismiss a later overlay.
            dismissOverlay()
        } else {
            toolbarPanel?.playCopySuccess()
            if keepEditing {
                showTransientBanner("Copied saved pins · Kept your work in progress", tone: .accent)
            } else {
                setMode(.cursor)
                if bootstrap != nil, NSApp.isActive { NSApp.deactivate() }
                showTransientBanner("Copied \(ids.count) · Ready to paste", tone: .accent, duration: 1.4)
            }
            syncUIState()
        }

        let previous = pendingCopy
        previous?.cancel()
        pendingCopy = Task { @MainActor [weak self] in
            // Serialize image file writes across rapid copies. Only the most
            // recent clipboard owner may publish an upgrade or clear pins.
            await previous?.value
            guard !Task.isCancelled, let self, self.exporter.ownsPasteboard(ownership) else { return }
            await self.flushPendingPersistence()
            guard !Task.isCancelled, self.exporter.ownsPasteboard(ownership) else { return }
            let latest = (try? self.store.getSession(id: snapshot.id)) ?? snapshot
            let selection = SessionSyncPolicy.exportSelection(from: latest, ids: ids)
            // Never replace the clipboard with a different request after the user
            // has copied it. A completed crop alone is safe to attach.
            guard SessionSyncPolicy.unchangedPinIDs(from: snapshot, in: selection) == ids else { return }
            do {
                let result = try await self.exporter.exportSessionAsync(
                    selection,
                    frozenImage: image,
                    inMemoryFrameImages: images,
                    imageOriginPoints: origin,
                    verbosity: level,
                    assetMode: .path,
                    copyToPasteboard: false,
                    activeFrameID: frameID,
                    persistToStore: false
                )
                guard !Task.isCancelled, self.exporter.writeToPasteboard(
                    markdown: result.markdown, pngData: result.primaryClipPNG, replacing: ownership
                ) != nil else { return }

                if shouldClear {
                    if !shouldDismiss, self.session?.id == snapshot.id {
                        // A new edit could have started while the images rendered.
                        guard self.clearAfterCopy, self.pendingDraft == nil, self.activeAnnotationID == nil,
                              self.multiSelectedEntries.isEmpty else { return }
                        self.applyRemoval(ids: ids, afterCopy: true, copied: selection)
                    } else if shouldDismiss, self.session?.id != snapshot.id {
                        try self.store.updateSession(id: snapshot.id) { stored in
                            let safe = SessionSyncPolicy.unchangedPinIDs(from: selection, in: stored)
                            _ = stored.removePins(ids: safe, keepingFrame: nil)
                        }
                    }
                } else if result.primaryClipPNG == nil, !shouldDismiss, !keepEditing, self.session?.id == snapshot.id {
                    let message = self.bootstrap?.permissions.screenRecording == true
                        ? "Copied text · Image unavailable" : "Copied text · No screen access"
                    self.showTransientBanner(message, tone: .caution)
                    self.syncUIState()
                }
            } catch {
                if !Task.isCancelled, self.isActive, self.session?.id == snapshot.id {
                    self.setPersistentBanner("Couldn’t finish export. \(error.localizedDescription)", tone: .danger)
                    self.syncUIState()
                }
            }
        }
    }

    private func basePermissionBanner(for permissions: PermissionStatus?) -> (message: String?, tone: BannerTone) {
        guard let permissions else { return (nil, .neutral) }
        if bootstrap?.captureError == .userStopped { return ("Screen capture stopped", .neutral) }
        if permissions.screenRecording, bootstrap?.captureError != nil {
            return ("Screenshot unavailable", .caution)
        }
        if !permissions.accessibility && !permissions.screenRecording {
            return ("Area pins · No screenshot", .neutral)
        }
        if !permissions.screenRecording {
            return ("Screen Recording unavailable", .neutral)
        }
        return (nil, .neutral)
    }

    private func setPersistentBanner(_ message: String?, tone: BannerTone) {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        statusBannerMessage = message
        statusBannerTone = tone
    }

    private func showTransientBanner(_ message: String, tone: BannerTone, duration: TimeInterval = 2.0) {
        toastDismissWorkItem?.cancel()
        statusBannerMessage = message
        statusBannerTone = tone

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                let base = self.basePermissionBanner(for: self.bootstrap?.permissions)
                self.statusBannerMessage = base.message
                self.statusBannerTone = base.tone
                self.toastDismissWorkItem = nil
                self.syncUIState()
            }
        }
        toastDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    enum LastCopyResult: Equatable {
        case copied, empty, unsaved, superseded, unavailable
    }

    /// Capture the intended pin and clipboard owner in the menu event. A
    /// Return immediately followed by Escape can precede the pin's first write.
    func copyLastPromptWhenInactive() -> Task<LastCopyResult, Never> {
        let requested = latestSubmission
        let revision = exporter.pasteboardRevision
        let generation = captureGeneration
        let level = verbosity
        inactiveCopy?.cancel()
        let copy = Task { @MainActor [weak self] () -> LastCopyResult in
            guard let self, !self.isActive else { return .superseded }
            @MainActor func stillCurrent() -> Bool {
                !Task.isCancelled && self.captureGeneration == generation && !self.isActive
                    && self.exporter.ownsPasteboard(revision)
            }
            await self.flushPendingPersistence()
            guard stillCurrent() else { return .superseded }
            if let requested = requested ?? self.latestSubmission,
               self.uncommittedPins.contains(where: { $0.pin.id == requested.pin }) {
                return .unsaved
            }
            let snapshot: StoreSnapshot
            do {
                snapshot = try await self.store.readSnapshotForReview()
            } catch {
                return stillCurrent() ? .unavailable : .superseded
            }
            guard stillCurrent() else { return .superseded }
            let latest: AnnotationSession?
            if let requested {
                latest = snapshot.sessions.first { session in
                    session.id == requested.session && session.annotations.contains {
                        $0.id == requested.pin && $0.status != .dismissed
                    }
                }
            } else {
                latest = PasteboardExporter.latestFeedback(in: snapshot.sessions)
            }
            guard let latest else { return .empty }
            return self.exporter.copyStoredFeedback(latest, verbosity: level, replacing: revision)
                ? .copied : .unavailable
        }
        inactiveCopy = copy
        return copy
    }

    // MARK: - Window & Panel Management

    private func presentOverlayWindows(
        for capture: CaptureSessionBootstrap,
        keepToolbarPosition: Bool = false,
        makeCanvasKey: Bool = false
    ) {
        let appKitFrame = AXInspector.cgToAppKit(rect: capture.displayBounds)

        let canvasPanel: OverlayCanvasPanel
        if let existing = overlayPanel {
            canvasPanel = existing
            canvasPanel.setFrame(appKitFrame, display: true)
        } else {
            canvasPanel = OverlayCanvasPanel(contentRect: appKitFrame, coordinator: self)
            overlayPanel = canvasPanel
        }
        updateCanvasInputInterception()
        canvasPanel.orderFrontRegardless()
        reconcileLiveWheelMonitor()
        focusCanvasIfNeeded(requested: makeCanvasKey)

        let toolbar: ToolbarPanel
        if let existingToolbar = toolbarPanel {
            toolbar = existingToolbar
            if !keepToolbarPosition {
                toolbar.centerAboveBottomEdge(of: appKitFrame)
            }
        } else {
            toolbar = ToolbarPanel(coordinator: self, anchorScreenRect: appKitFrame)
            toolbarPanel = toolbar
        }
        toolbar.orderFrontRegardless()
    }

    /// A pointer-only tap cannot deliver Escape. Keep the canvas ready for
    /// keyboard input without taking focus away from a draft or Interact.
    func focusCanvasIfNeeded(requested: Bool = false) {
        guard isCapturingInput, requested || frozen || !tapIncludesKeys || !hasWorkingMouseTap,
              !isComposerVisible, let canvas = overlayPanel else { return }
        if canvas.isVisible { canvas.makeKey() }
        canvas.makeFirstResponder(canvas.canvasView)
    }

    private func ensurePopoverPanel() -> PopoverComposerPanel {
        if let existing = popoverPanel {
            return existing
        }
        let panel = PopoverComposerPanel(coordinator: self)
        panel.onClosed = { [weak self] in
            self?.handlePopoverClosed()
        }
        self.popoverPanel = panel
        return panel
    }

    private func cancelOpenDraft() {
        if let openToken = pendingDraftContextID {
            nearbyText.cancel(openToken)
            if draftEnrichmentID == openToken {
                draftEnrichmentTask?.cancel()
                draftEnrichmentTask = nil
                draftEnrichmentID = nil
            }
            pendingDraftAnchorsByToken.removeValue(forKey: openToken)
        }
        pendingDraftContextID = nil
    }

    private func handlePopoverClosed() {
        cancelOpenDraft()
        activeAnnotationID = nil
        pendingDraft = nil
        pendingDraftPinNumber = nil
        overlayPanel?.canvasView.needsDisplay = true
        if CFAbsoluteTimeGetCurrent() >= suppressPopoverCloseReactivationUntil {
            focusCanvasIfNeeded(requested: frozen)
        }
    }

    private func syncUIState() {
        overlayPanel?.canvasView.needsDisplay = true
        if let overlayPanel {
            overlayPanel.invalidateCursorRects(for: overlayPanel.canvasView)
        }
        toolbarPanel?.refreshControls()
        onSessionStateChanged?()
    }

    private func replaceAnnotationInSession(_ updated: Annotation) {
        guard var current = session else { return }
        if let idx = current.annotations.firstIndex(where: { $0.id == updated.id }) {
            current.annotations[idx] = updated
            session = current
            sessionCacheByWindowKey[windowSessionKey(for: current.surface)] = current
        }
    }

    private func hitTestAnnotationPin(atCGPoint cgPoint: CGPoint) -> Annotation? {
        guard !markersHidden, let canvas = overlayPanel?.canvasView else { return nil }
        for item in projectedAnnotationsForActiveCanvas().reversed() where item.visibility == .visible {
            // Use the same anchor and viewport clamping as the drawn badge, including grouped pins.
            let pinRect = canvas.pinHitRectCG(for: item)
            guard !pinRect.isEmpty, pinRect.insetBy(dx: -4, dy: -4).contains(cgPoint) else { continue }
            if let viewport = item.viewport, !viewport.isEmpty, !viewport.cgRect.contains(cgPoint) {
                continue
            }
            return item.annotation
        }
        return nil
    }

    // MARK: - Keyboard Shortcut Gating

    private func installKeyMonitors(access: OverlayInputAccess) {
        removeKeyMonitors()

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalKeyDown(event) ? nil : event
        }

        guard access.canMonitorKeys else { return }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modsRaw = event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue
            Task { @MainActor [weak self] in
                guard let self, self.isActive, !self.isBlockedByTransientShieldApp() else { return }
                let mods = NSEvent.ModifierFlags(rawValue: modsRaw)
                let scrollKeyCodes: Set<UInt16> = [49, 115, 116, 119, 121, 125, 126]
                if !self.frozen && scrollKeyCodes.contains(keyCode) {
                    self.handleLiveScrollDetected()
                }
                if !self.frozen && self.session?.surface.surfaceKind == .webBrowser && (mods.contains(.command) || mods.contains(.control)) {
                    self.scheduleBrowserTabPoll(after: 0.12)
                }
                // Only handle Esc globally when overlay is capturing input so we never swallow typing in other apps.
                if self.isCapturingInput && keyCode == 53 {
                    if self.popoverPanel?.isPresented == true {
                        self.popoverPanel?.closeComposer()
                    } else {
                        self.dismissOverlay()
                    }
                }
            }
        }
    }

    private func removeKeyMonitors() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
    }

    /// Returns `true` if the event was consumed by an overlay shortcut.
    public func handleLocalKeyDown(_ event: NSEvent) -> Bool {
        guard isActive else { return false }

        // Gate single-key shortcuts cleanly: never intercept typing inside any text editor.
        if let responder = NSApp.keyWindow?.firstResponder,
           responder is NSTextView || responder is NSTextField {
            // Escape belongs to the input method while it is composing text.
            if event.keyCode == 53, isComposerVisible,
               (responder as? NSTextView)?.hasMarkedText() != true {
                popoverPanel?.closeComposer()
                activeAnnotationID = nil
                overlayPanel?.canvasView.needsDisplay = true
                return true
            }
            return false
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return handleOverlayShortcut(
            keyCode: event.keyCode,
            modifiersRaw: mods.rawValue,
            charactersLowercased: event.charactersIgnoringModifiers?.lowercased()
        )
    }

    private func handleOverlayShortcut(
        keyCode: UInt16,
        modifiersRaw: UInt,
        charactersLowercased: String?
    ) -> Bool {
        let mods = NSEvent.ModifierFlags(rawValue: modifiersRaw).intersection(.deviceIndependentFlagsMask)

        if keyCode == 53 { // Esc
            if popoverPanel?.isPresented == true {
                popoverPanel?.closeComposer()
                activeAnnotationID = nil
                overlayPanel?.canvasView.needsDisplay = true
            } else if !multiSelectedEntries.isEmpty {
                clearMultiSelection()
            } else {
                dismissOverlay()
            }
            return true
        }

        if mods == .command, charactersLowercased == "d", !multiSelectedEntries.isEmpty {
            selectSimilarElements()
            return true
        }

        if mods == [.command, .shift], charactersLowercased == "c" {
            if copyablePinCount > 0 {
                copyAllToPasteboard(andDismiss: true)
                return true
            }
            return false
        }

        if mods == .command, charactersLowercased == "c" {
            if copyablePinCount > 0 {
                copyAllToPasteboard(andDismiss: false)
                return true
            }
            return false
        }

        if mods == .command, charactersLowercased == "z", isCapturingInput, canUndoRemoval {
            undoRemoval()
            return true
        }

        if mods == .command, keyCode == 51 { // Cmd+Delete clears annotations
            if session?.annotations.isEmpty == false {
                clearAnnotations()
                return true
            }
            return false
        }

        if (keyCode == 36 || keyCode == 76), !multiSelectedEntries.isEmpty {
            commitMultiSelectionDraft()
            return true
        }

        guard popoverPanel?.isPresented != true, singleKeyShortcutsEnabled, mods.isEmpty else { return false }
        guard let ch = charactersLowercased else { return false }

        switch ch {
        case "1", "i":
            setMode(.cursor)
            return true
        case "2", "v":
            setMode(.element)
            return true
        case "3", "m":
            setMode(mode == .multiSelect ? .element : .multiSelect)
            return true
        case "4", "t":
            setMode(mode == .text ? .element : .text)
            return true
        case "5", "r":
            setMode(mode == .region ? .element : .region)
            return true
        case "6", "l":
            setMode(mode == .layout ? .element : .layout)
            return true
        case "p", "f":
            toggleFreeze()
            return true
        case "h":
            toggleMarkersVisibility()
            return true
        case "c":
            if copyablePinCount > 0 {
                copyAllToPasteboard(andDismiss: false)
                return true
            }
            return false
        case "x":
            if !multiSelectedEntries.isEmpty {
                clearMultiSelection()
                return true
            }
            if session?.annotations.isEmpty == false {
                clearAnnotations()
                return true
            }
            return false
        default:
            return false
        }
    }

    // MARK: - Live Two-Way Store Sync (< 100ms)

    private func startStoreSync() {
        stopStoreSync()

        try? SecurityFS.ensureSecureDir(store.homeDir)
        recordObservedStoreStat()
        let fd = Darwin.open(store.homeDir, O_EVTONLY)
        if fd >= 0 {
            self.dirMonitorFD = fd
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.scheduleDebouncedStoreReload()
                }
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            self.dirDispatchSource = source
            source.resume()
        }

        if !darwinObserverRegistered {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let name = ReticleConstants.darwinStoreChangedNotification as CFString
            let observerPtr = UnsafeMutableRawPointer(bitPattern: darwinToken)
            CFNotificationCenterAddObserver(
                center,
                observerPtr,
                Self.darwinNotificationCallback,
                name,
                nil,
                .deliverImmediately
            )
            darwinObserverRegistered = true
        }
    }

    private func stopStoreSync() {
        syncDebounceWorkItem?.cancel()
        syncDebounceWorkItem = nil
        lastObservedStoreMTimeSec = 0
        lastObservedStoreMTimeNSec = 0
        lastObservedStoreSize = -1

        if let dirDispatchSource {
            dirDispatchSource.cancel()
            self.dirDispatchSource = nil
            self.dirMonitorFD = -1
        } else if dirMonitorFD >= 0 {
            Darwin.close(dirMonitorFD)
            dirMonitorFD = -1
        }

        if darwinObserverRegistered {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            let observerPtr = UnsafeMutableRawPointer(bitPattern: darwinToken)
            CFNotificationCenterRemoveObserver(
                center,
                observerPtr,
                CFNotificationName(ReticleConstants.darwinStoreChangedNotification as CFString),
                nil
            )
            darwinObserverRegistered = false
        }
    }

    private func scheduleDebouncedStoreReload() {
        syncDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.reloadSessionFromStoreIfChanged()
            }
        }
        syncDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25), execute: work)
    }

    private func recordObservedStoreStat() {
        var st = Darwin.stat()
        guard stat(store.storeFilePath, &st) == 0 else {
            lastObservedStoreMTimeSec = 0
            lastObservedStoreMTimeNSec = 0
            lastObservedStoreSize = -1
            return
        }
        lastObservedStoreMTimeSec = st.st_mtimespec.tv_sec
        lastObservedStoreMTimeNSec = st.st_mtimespec.tv_nsec
        lastObservedStoreSize = st.st_size
    }

    private func pollStoreFileStatIfNeeded() {
        var st = Darwin.stat()
        guard stat(store.storeFilePath, &st) == 0 else { return }
        if st.st_mtimespec.tv_sec != lastObservedStoreMTimeSec ||
            st.st_mtimespec.tv_nsec != lastObservedStoreMTimeNSec ||
            st.st_size != lastObservedStoreSize {
            lastObservedStoreMTimeSec = st.st_mtimespec.tv_sec
            lastObservedStoreMTimeNSec = st.st_mtimespec.tv_nsec
            lastObservedStoreSize = st.st_size
            reloadSessionFromStoreIfChanged(force: true)
        }
    }

    private static func externalUpdateBannerMessage(
        previous: [Annotation],
        incoming: [Annotation]
    ) -> String? {
        let prevByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for ann in incoming {
            guard let prev = prevByID[ann.id] else { continue }
            if prev.status != ann.status {
                switch ann.status {
                case .resolved:
                    return "#\(ann.pinNumber) resolved ✓"
                case .acknowledged:
                    return "#\(ann.pinNumber) acknowledged"
                case .dismissed:
                    return "#\(ann.pinNumber) dismissed"
                case .pending:
                    break
                }
            }
            if ann.thread.count > prev.thread.count, ann.thread.last?.author == "agent" {
                return "Reply on #\(ann.pinNumber)"
            }
        }
        return nil
    }

    private func reloadSessionFromStoreIfChanged(force: Bool = false) {
        guard isActive else { return }
        if let id = session?.id, pendingEdits[id] != nil { return }
        guard let snapshot = try? store.readSnapshot() else { return }
        recordObservedStoreStat()
        guard force || snapshot.lastEventSeq != lastKnownEventSeq else { return }
        applyStoreSnapshot(snapshot)
    }

    private func applyStoreSnapshot(_ snapshot: StoreSnapshot) {
        lastKnownEventSeq = snapshot.lastEventSeq

        let preserveLocal = hasUnpersistedSessionChanges || !uncommittedPins.isEmpty ||
            persistenceChainTask != nil || draftEnrichmentTask != nil
        let storedByID = Dictionary(snapshot.sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })

        for (key, cachedSession) in sessionCacheByWindowKey {
            guard pendingEdits[cachedSession.id] == nil else { continue }
            guard let stored = storedByID[cachedSession.id] else { continue }
            let isCurrentActive = (cachedSession.id == session?.id)
            sessionCacheByWindowKey[key] = SessionSyncPolicy.mergeStoreSession(
                applyingUnsavedEdits(to: stored),
                into: cachedSession,
                preserveUnsavedLocalAnnotations: isCurrentActive && preserveLocal
            )
        }

        guard let activeSession = session,
              let stored = storedByID[activeSession.id] else {
            return
        }
        let storedActive = applyingUnsavedEdits(to: stored)
        let bannerMessage = Self.externalUpdateBannerMessage(
            previous: activeSession.annotations,
            incoming: storedActive.annotations
        )
        let merged = SessionSyncPolicy.mergeStoreSession(
            storedActive,
            into: activeSession,
            preserveUnsavedLocalAnnotations: preserveLocal
        )
        guard merged != activeSession else { return }

        self.session = merged
        self.sessionCacheByWindowKey[windowSessionKey(for: merged.surface)] = merged
        self.sessionPersistedInStore = true
        if !preserveLocal {
            self.hasUnpersistedSessionChanges = false
        }

        if let openID = popoverPanel?.currentAnnotationID,
           let updatedAnn = merged.annotations.first(where: { $0.id == openID }) {
            popoverPanel?.updateDisplayedAnnotation(updatedAnn)
        }
        if let bannerMessage {
            showTransientBanner(bannerMessage, tone: .accent, duration: 1.8)
        }
        syncUIState()
    }

    private static let mouseEventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let token = UInt(bitPattern: userInfo)
        if type == .keyDown {
            let shouldInspectKey = MainActor.assumeIsolated { () -> Bool in
                OverlayCoordinator.darwinLock.lock()
                let coordinator = OverlayCoordinator.activeCoordinators[token]?.coordinator
                OverlayCoordinator.darwinLock.unlock()
                guard let coordinator else { return false }
                return coordinator.isCapturingInput &&
                    !coordinator.isBlockedByTransientShieldApp() &&
                    coordinator.popoverPanel?.isPresented != true &&
                    ReticleTheme.popupMenuDepth == 0
            }
            guard shouldInspectKey, let nsEvent = NSEvent(cgEvent: event) else {
                return Unmanaged.passUnretained(event)
            }
            let keyCode = nsEvent.keyCode
            let modsRaw = nsEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue
            let charsLower = nsEvent.charactersIgnoringModifiers?.lowercased()
            let shouldSwallowKey = MainActor.assumeIsolated { () -> Bool in
                OverlayCoordinator.darwinLock.lock()
                let coordinator = OverlayCoordinator.activeCoordinators[token]?.coordinator
                OverlayCoordinator.darwinLock.unlock()
                guard let coordinator,
                      coordinator.isCapturingInput,
                      coordinator.popoverPanel?.isPresented != true,
                      ReticleTheme.popupMenuDepth == 0 else {
                    return false
                }
                let scrollKeyCodes: Set<UInt16> = [49, 115, 116, 119, 121, 125, 126]
                let mods = NSEvent.ModifierFlags(rawValue: modsRaw)
                if !coordinator.frozen && !mods.contains(.command) && scrollKeyCodes.contains(keyCode) {
                    coordinator.scheduleLiveAXPositionSync(includeSettle: true)
                    return false
                }
                let swallowed = coordinator.handleOverlayShortcut(
                    keyCode: keyCode,
                    modifiersRaw: modsRaw,
                    charactersLowercased: charsLower
                )
                if !swallowed,
                   !coordinator.frozen,
                   coordinator.session?.surface.surfaceKind == .webBrowser,
                   (mods.contains(.command) || mods.contains(.control)) {
                    coordinator.scheduleBrowserTabPoll(after: 0.12)
                }
                return swallowed
            }
            return shouldSwallowKey ? nil : Unmanaged.passUnretained(event)
        }

        let location = event.location
        let flags = CGEventFlags(rawValue: event.flags.rawValue)
        let wheel = type == .scrollWheel ? WheelSample(event) : nil
        let shouldSwallow = MainActor.assumeIsolated { () -> Bool in
            OverlayCoordinator.darwinLock.lock()
            let coordinator = OverlayCoordinator.activeCoordinators[token]?.coordinator
            OverlayCoordinator.darwinLock.unlock()
            guard let coordinator else { return false }
            return coordinator.handleMouseTapEvent(
                type: type,
                locationCG: location,
                flags: flags,
                wheel: wheel
            )
        }
        return shouldSwallow ? nil : Unmanaged.passUnretained(event)
    }

    // MARK: - Offscreen AppKit tests

    func configureOffscreenSession(
        _ snapshot: AnnotationSession,
        canvas: OverlayCanvasPanel,
        mode: OverlayMode,
        draft: AnnotationDraft? = nil,
        toolbar: ToolbarPanel? = nil,
        composer: PopoverComposerPanel? = nil,
        persisted: Bool = false,
        clearAfterCopy: Bool = false,
        capture: CaptureSessionBootstrap? = nil,
        enrichRegion: Bool = false
    ) {
        var current = snapshot
        if let capture {
            bootstrap = capture
            currentFrameID = registerCaptureFrame(from: capture, into: &current)
        }
        session = current
        overlayPanel = canvas
        self.mode = mode
        isActive = true
        markerColor = .blue
        clickMarkerToDelete = false
        frozen = snapshot.frozen
        pendingDraft = draft
        pendingDraftContextID = draft.map { _ in UUID() }
        pendingDraftFrameID = frozen ? currentFrameID : nil
        pendingDraftPinNumber = draft.map { _ in (snapshot.annotations.map(\.pinNumber).max() ?? 0) + 1 }
        if let toolbar { toolbarPanel = toolbar }
        if let composer {
            popoverPanel = composer
            activeAnnotationID = composer.currentAnnotationID
        }
        sessionPersistedInStore = persisted
        self.clearAfterCopy = clearAfterCopy
        if enrichRegion, let draft, let token = pendingDraftContextID {
            beginBackgroundDraftEnrichment(
                token: token, pointCG: draft.bounds.cgRect.origin, rectHint: draft.bounds,
                initialSurface: draft.surface, inspectElement: false, isTextExtraction: false, preserveBounds: true
            )
        }
    }

    public func injectLiveWheelTickForTesting(at locationCG: CGPoint, dx: Double, dy: Double) {
        handleLiveScrollEvent(at: locationCG, dx: dx, dy: dy)
    }

    public func scrollVerificationDiagnostics() -> (contentShift: CGPoint, relayCount: Int, relayFrames: [RectF]) {
        (currentContentShift, scrollRelayPool.count, scrollRelayPool.map(\.lastLiveFrame))
    }

    private static let darwinNotificationCallback: CFNotificationCallback = { _, observer, _, _, _ in
        guard let observer else { return }
        let token = UInt(bitPattern: observer)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                OverlayCoordinator.darwinLock.lock()
                let coordinator = OverlayCoordinator.activeCoordinators[token]?.coordinator
                OverlayCoordinator.darwinLock.unlock()
                coordinator?.scheduleDebouncedStoreReload()
            }
        }
    }
}
