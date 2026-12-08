/*
 Jottre: Minimalistic jotting for iPhone, iPad and Mac.
 Copyright (C) 2021-2026 Anton Lorani

 This program is free software: you can redistribute it and/or modify
 it under the terms of the GNU General Public License as published by
 the Free Software Foundation, either version 3 of the License, or
 (at your option) any later version.

 This program is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 GNU General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with this program.  If not, see <https://www.gnu.org/licenses/>.
*/

import PDFKit
@preconcurrency import PencilKit
import SwiftUI
import UIKit

extension DefaultsKey where T == Bool {
    fileprivate static let drawAndHoldShapeConversionEnabled: DefaultsKey =
        "editor.drawAndHoldShapeConversionEnabled"
}

#if !targetEnvironment(macCatalyst)
/// A stable responder for PencilKit's picker that is not recycled with PDF pages.
private final class PersistentToolPickerAnchorView: UIView {
    var preservesFirstResponder = false

    override var canBecomeFirstResponder: Bool { true }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    override func resignFirstResponder() -> Bool {
        guard preservesFirstResponder else { return super.resignFirstResponder() }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.preservesFirstResponder, !self.isFirstResponder else { return }
            _ = self.becomeFirstResponder()
        }
        return false
    }
}
#endif

@MainActor
final class EditJotViewController: UIViewController, @preconcurrency PDFPageOverlayViewProvider {

    #if !targetEnvironment(macCatalyst)
    private struct ToolSelection {
        let tool: any PKTool
        let itemIdentifier: String
    }

    private lazy var toolPicker = PKToolPicker()
    private lazy var pencilInteraction = UIPencilInteraction(delegate: self)
    private let persistentCanvasAnchor = PersistentToolPickerAnchorView(frame: .zero)
    private var selectedToolItemIdentifier: String?
    private var lastSelectedNonEraserTool: ToolSelection?
    private var previousSelectedTool: ToolSelection?
    private var isToolPickerObserverAttached = false
    private var isRestoringToolPicker = false
    private weak var activeLassoCanvas: JotCanvasView?
    #endif

    private let pdfView: JotPDFView = {
        let view = JotPDFView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.backgroundColor = .adaptiveBlackWhite
        view.usePageViewController(false, withViewOptions: nil)
        view.autoScales = true
        return view
    }()
#if DEBUG
    private lazy var zoomCoordinator = JotCanvasZoomCoordinator(
        refresh: { [weak self] in self?.updatePageOverlayRendererZoom() },
        updateVisibleRegion: { [weak self] in self?.updatePageOverlayVisibleRegions() },
        debugEventHandler: { [weak self] eventName in self?.recordPageOverlayGeometryDiagnostic(eventName) }
    )
#else
    private lazy var zoomCoordinator = JotCanvasZoomCoordinator(
        refresh: { [weak self] in self?.updatePageOverlayRendererZoom() },
        updateVisibleRegion: { [weak self] in self?.updatePageOverlayVisibleRegions() }
    )
#endif
    private lazy var gestureCoordinator: JotEditorGestureCoordinator = {
        let coordinator = JotEditorGestureCoordinator(
            pdfView: pdfView,
            fingerNavigationGestureHost: view,
            updateVisibleRegionAfterFallbackPan: { [weak self] in
                self?.updatePageOverlayVisibleRegions()
            }
        )
        return coordinator
    }()

    private let overlayStore = JotPageOverlayStore()
    private var pageCanvases: [Int: JotCanvasView] { overlayStore.canvases }
    private var pageOverlays: [Int: JotPDFPageCanvasOverlay] { overlayStore.overlays }
    private var pageIndexByCanvas: [ObjectIdentifier: Int] { overlayStore.indices }
    private var isApplyingOverlayDrawing = false
    private var isInstallingPDFDocument = false
    private let shapeCoordinator = JotPageShapeCoordinator()
    private let inkCanvasCoordinator = JotEditorDrawingState()
    private lazy var pageInk = JotPageInkPrefetchCoordinator(state: inkCanvasCoordinator)
    private var inkPrefetchTask: Task<Void, Never>?
    private var isInkPrefetchActive = false
    private var lastInkAppearance: UIUserInterfaceStyle?
    private var lastTileTargets: [Int: JotPageInkPrefetchCoordinator.TileTarget] = [:]
    private var canvasAppearance: UIUserInterfaceStyle = .unspecified
    private var selectedCanvasTool: any PKTool = PKInkingTool(.pen)
    #if !targetEnvironment(macCatalyst)
    private var cachedRulerActive = false
    private var isApplyingPageInputState = false
    #endif
    private var drawingWidth = CGFloat.zero
    private var currentPageSize = JotPageLayout.defaultSize
    private var applicationBackgroundFlushTask: Task<Void, Never>?
    private var applicationBackgroundTaskIdentifier = UIBackgroundTaskIdentifier.invalid
    private var applicationBackgroundTaskGeneration: UUID?
    private var isEditingEnabled = false
    private var toolUndoManager: UndoManager?
    private var scribbleUndoManagersByPage: [Int: UndoManager] = [:]
    private var activeScribbleUndoManager: UndoManager?
    private var activeScribbleUndoPageIndex: Int?
    private var pendingScribbleUndoEvents: [Int: [(EditJotViewModel.ScribbleEraseEvent, UndoManager?)]] = [:]
    #if DEBUG
    private var undoDebugSequence: UInt64 = 0
    #endif

    #if !targetEnvironment(macCatalyst)
    private var didSelectInitialPenTool = false
    private var selectedToolUpdateTask: Task<Void, Never>?
    #endif

    private lazy var swipeBackGesture: UIScreenEdgePanGestureRecognizer = {
        let gesture = UIScreenEdgePanGestureRecognizer(
            target: self,
            action: #selector(handleSwipeBack)
        )
        gesture.edges = .left
        gesture.isEnabled = false
        return gesture
    }()

    private lazy var loadingProgressView: UIProgressView = {
        let bar = UIProgressView(progressViewStyle: .bar)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.progress = 0
        return bar
    }()

    private var pendingScrollPage: Int?
    private var isEditingTask: Task<Void, Never>?
    private var drawingTask: Task<Void, Never>?
    private var backButtonTask: Task<Void, Never>?
    private var backgroundTask: Task<Void, Never>?
    private var loadingProgressTask: Task<Void, Never>?

    private let viewModel: EditJotViewModel
    private let symbolBarButtonItemFactory: SymbolBarButtonItemFactory
    private let defaultsService: DefaultsServiceProtocol

    init(
        viewModel: EditJotViewModel,
        symbolBarButtonItemFactory: SymbolBarButtonItemFactory,
        defaultsService: DefaultsServiceProtocol
    ) {
        self.viewModel = viewModel
        self.symbolBarButtonItemFactory = symbolBarButtonItemFactory
        self.defaultsService = defaultsService
        super.init(nibName: nil, bundle: nil)

        isEditingTask = Task { @MainActor [weak self] in
            for await isEditing in viewModel.isEditing {
                self?.handleEditing(isEditing: isEditing)
            }
        }
        drawingTask = Task { @MainActor [weak self] in
            for await drawing in viewModel.drawing {
                guard let self else { return }
                drawingWidth = drawing.width
                applyViewModelDrawing(drawing)
                if pendingScrollPage == nil { pendingScrollPage = defaultsService.getValue(lastPageKey) }
            }
        }
        viewModel.onScribbleErase = { [weak self] event in
            self?.receiveScribbleEraseEvent(event)
        }
        backButtonTask = Task { @MainActor [weak self] in
            for await showsBackButton in viewModel.showsBackButton {
                self?.handleBackButton(showsBackButton: showsBackButton)
            }
        }
        backgroundTask = Task { @MainActor [weak self] in
            for await background in viewModel.background {
                await self?.applyBackground(background)
            }
        }
        loadingProgressTask = Task { @MainActor [weak self] in
            for await progress in viewModel.loadingProgress {
                self?.handleLoadingProgress(progress)
            }
        }
    }

    private func receiveScribbleEraseEvent(_ event: EditJotViewModel.ScribbleEraseEvent) {
        drawingWidth = event.result.width
        if pendingScrollPage == nil { pendingScrollPage = defaultsService.getValue(lastPageKey) }
        let undoManager = scribbleUndoManagersByPage.removeValue(forKey: event.pageIndex)
            ?? pageCanvases[event.pageIndex]?.undoManager
            ?? toolUndoManager
        if let undoManager, toolUndoManager === undoManager {
            debugScribbleUndoState("Scribble erase queued until PencilKit tool gesture closes", pageIndex: event.pageIndex, manager: undoManager)
            pendingScribbleUndoEvents[event.pageIndex, default: []].append((event, undoManager))
            return
        }
        applyScribbleEraseEvent(event, undoManager: undoManager)
    }

    private func applyScribbleEraseEvent(
        _ event: EditJotViewModel.ScribbleEraseEvent,
        undoManager: UndoManager?
    ) {
        activeScribbleUndoManager = undoManager
        activeScribbleUndoPageIndex = event.pageIndex
        debugScribbleUndoState("Scribble erase event delivered after tool group", pageIndex: event.pageIndex, manager: undoManager)
        applyViewModelDrawing(event.result)
        // PencilKit owns the Scribble stroke action; this action represents Erase only.
        registerDrawingUndo(
            snapshot: event.scribbleDrawing,
            inverse: event.result,
            manager: undoManager,
            pageIndex: event.pageIndex,
            action: "Scribble erase"
        )
        #if DEBUG
        EditorInteractionFixture.didApplyScribbleErase()
        #endif
        debugScribbleUndoState("Scribble erase applied", pageIndex: event.pageIndex, manager: undoManager)
    }

    private func applyPendingScribbleUndoEvents(pageIndex: Int) {
        let pending = pendingScribbleUndoEvents.removeValue(forKey: pageIndex) ?? []
        for (event, undoManager) in pending {
            applyScribbleEraseEvent(event, undoManager: undoManager)
        }
    }

    #if DEBUG
    private func publishInteractionFixture(canvas: JotCanvasView, pageIndex: Int) {
        EditorInteractionFixture.publish(
            canvas: canvas,
            index: pageIndex,
            pdfView: pdfView,
            host: view,
            drawingStateProvider: { [weak self] in
                (
                    committed: self?.inkCanvasCoordinator.committedDrawing ?? PKDrawing(),
                    model: self?.viewModel.currentDrawing ?? PKDrawing()
                )
            },
            activeCanvasCountsProvider: { [weak self] in
                (canvases: self?.pageCanvases.count ?? 0, overlays: self?.pageOverlays.count ?? 0)
            },
            onProgrammaticMiddleRemoval: { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                removeMiddleStrokeForFixture(canvas, whileDetached: false, suppressDelegate: false)
            },
            onDetachedProgrammaticMiddleRemoval: { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                removeMiddleStrokeForFixture(canvas, whileDetached: true, suppressDelegate: false)
            },
            onCanvasOnlyMiddleRemoval: { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                removeMiddleStrokeForFixture(canvas, whileDetached: false, suppressDelegate: true)
            }
        )
    }

    private func removeMiddleStrokeForFixture(
        _ canvas: JotCanvasView,
        whileDetached: Bool,
        suppressDelegate: Bool
    ) {
        let strokes = canvas.drawing.strokes
        guard strokes.count >= 3, let parent = canvas.superview,
              let originalIndex = parent.subviews.firstIndex(of: canvas) else { return }
        let originalFrame = canvas.frame
        let originalManager = canvas.undoManager.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let originalDelegate = canvas.delegate
        if suppressDelegate { canvas.delegate = nil }
        if whileDetached { canvas.removeFromSuperview() }
        let managerDuringReplacement = canvas.undoManager.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let withoutMiddleStroke = strokes.enumerated().compactMap { index, stroke in
            index == 1 ? nil : stroke
        }
        canvas.drawing = PKDrawing(strokes: withoutMiddleStroke)
        if whileDetached {
            parent.insertSubview(canvas, at: originalIndex)
            canvas.frame = originalFrame
        }
        if suppressDelegate { canvas.delegate = originalDelegate }
        #if DEBUG
        EditorInteractionFixture.recordUndoTrace(
            "programmatic middle removal detached=\(whileDetached) suppressDelegate=\(suppressDelegate) managerBefore=\(originalManager) managerDuring=\(managerDuringReplacement) managerAfter=\(canvas.undoManager.map { String(describing: ObjectIdentifier($0)) } ?? "nil")"
        )
        #endif
    }
    #endif

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        assertionFailure("\(#function) has not been implemented")
        return nil
    }

    deinit {
        applicationBackgroundFlushTask?.cancel()
        if applicationBackgroundTaskIdentifier != .invalid {
            let identifier = applicationBackgroundTaskIdentifier
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(identifier)
            }
        }
        isEditingTask?.cancel()
        drawingTask?.cancel()
        backButtonTask?.cancel()
        backgroundTask?.cancel()
        loadingProgressTask?.cancel()
        #if !targetEnvironment(macCatalyst)
        selectedToolUpdateTask?.cancel()
        MainActor.assumeIsolated {
            if isViewLoaded, isToolPickerObserverAttached {
                toolPicker.removeObserver(self)
            }
        }
        #endif
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        isInkPrefetchActive = true
        viewModel.onFlushCanvas = { [weak self] in self?.flushPendingDrawingChange() }
        viewModel.onPersistenceActivityChanged = { [weak self] in self?.updateInkWorkAdmission() }
        zoomCoordinator.didSettleGeometry = { [weak self] in self?.scheduleInkPrefetch() }
        zoomCoordinator.didScrollViewport = { [weak self] delta in
            guard let self else { return }
            if !self.zoomCoordinator.isZoomChanging { self.pageInk.recordScroll(delta) }
            if abs(delta) > 0.5 { self.viewModel.navigationChanged() }
            self.scheduleInkPrefetch()
        }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: EditJotViewController, _) in
            controller.updateInkAppearance()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(pdfVisiblePagesChanged), name: .PDFViewVisiblePagesChanged, object: pdfView
        )
        setUpNavigationBar()
        setUpViews()
        restorePenTool()
        shapeCoordinator.isEnabled = isDrawAndHoldShapeConversionEnabled
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWillTerminate),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(pdfPageChanged),
            name: Notification.Name.PDFViewPageChanged,
            object: pdfView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(pdfScaleDidChange),
            name: Notification.Name.PDFViewScaleChanged,
            object: pdfView
        )
        viewModel.didLoad()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        JottreDiagnostics.shared.record("editor.opened")
        #if !targetEnvironment(macCatalyst)
        pencilInteraction.isEnabled = true
        synchronizeSelectedToolFromPicker()
        if !isToolPickerObserverAttached {
            toolPicker.addObserver(self)
            isToolPickerObserverAttached = true
        }
        cachedRulerActive = toolPicker.isRulerActive
        synchronizePageInputState()
        persistentCanvasAnchor.preservesFirstResponder = CanvasTouchRouting.usesPersistentResponder(
            isEditing: isEditingEnabled, tool: selectedToolFromPickerIfAvailable())
        guard isEditingEnabled, persistentCanvasAnchor.becomeFirstResponder() else { return }
        toolPicker.setVisible(true, forFirstResponder: persistentCanvasAnchor)
        #endif
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isInkPrefetchActive = true
        viewModel.setAutomaticPersistenceEnabled(true)
        scheduleInkPrefetch()
        (navigationController?.navigationBar as? JottreNavigationBar)?
            .passesThroughBackgroundTouches = true
        gestureCoordinator.installUndoDoubleTapGesture(
            target: self,
            action: #selector(handleTwoFingerDoubleTap(_:))
        )
        synchronizePageInputState()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        JottreDiagnostics.shared.record("editor.closed")
        zoomCoordinator.stopObservingDoubleTapZoom()
        gestureCoordinator.removeUndoDoubleTapGesture()
        (navigationController?.navigationBar as? JottreNavigationBar)?
            .passesThroughBackgroundTouches = false
        gestureCoordinator.update(
            isEditing: false,
            tool: selectedCanvasTool,
            rulerActive: false,
            activePageIndex: nil,
            overlays: pageOverlays
        )
        flushPendingDrawingChange()
        isInkPrefetchActive = false
        inkPrefetchTask?.cancel()
        inkPrefetchTask = nil
        pageInk.stop()
        viewModel.setAutomaticPersistenceEnabled(false)
        for canvas in pageCanvases.values { finishPageInput(on: canvas) }
        saveScrollPosition()
        Task { @MainActor [viewModel] in await viewModel.didDisappear() }
        #if !targetEnvironment(macCatalyst)
        persistentCanvasAnchor.preservesFirstResponder = false
        if isToolPickerObserverAttached {
            toolPicker.removeObserver(self)
            isToolPickerObserverAttached = false
        }
        if let canvas = activeLassoCanvas {
            toolPicker.removeObserver(canvas)
            toolPicker.setVisible(false, forFirstResponder: canvas)
            _ = canvas.resignFirstResponder()
        }
        activeLassoCanvas = nil
        toolPicker.setVisible(false, forFirstResponder: persistentCanvasAnchor)
        _ = persistentCanvasAnchor.resignFirstResponder()
        #endif
    }

    private func setUpNavigationBar() {
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.title = nil
        navigationItem.backButtonDisplayMode = .minimal

        let transparentAppearance = UINavigationBarAppearance()
        transparentAppearance.configureWithTransparentBackground()
        transparentAppearance.backgroundColor = .clear
        transparentAppearance.backgroundEffect = nil
        transparentAppearance.shadowColor = .clear
        navigationItem.standardAppearance = transparentAppearance
        navigationItem.scrollEdgeAppearance = transparentAppearance
        navigationItem.compactAppearance = transparentAppearance
        navigationItem.compactScrollEdgeAppearance = transparentAppearance

        navigationController?.navigationBar.isTranslucent = true
        setContentScrollView(nil, for: .top)
        edgesForExtendedLayout = .all
        extendedLayoutIncludesOpaqueBars = true
        view.accessibilityLabel = viewModel.title
    }

    private func handleBackButton(showsBackButton: Bool) {
        guard showsBackButton else { return }
        navigationItem.leftBarButtonItem = symbolBarButtonItemFactory.make(
            symbolName: "chevron.left",
            primaryAction: .action(
                UIAction { [weak self] _ in
                    self?.viewModel.didTapBackButton()
                }
            )
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        zoomCoordinator.updateScaleRange(in: pdfView)
        gestureCoordinator.refreshPDFScrollRoutingIfNavigationViewChanged()
        zoomCoordinator.observe(gestureCoordinator.pdfNavigationScrollViews())
    }

    private func setUpViews() {
        view.backgroundColor = .adaptiveBlackWhite
        view.addGestureRecognizer(swipeBackGesture)
        pdfView.pageOverlayViewProvider = self
        view.addSubview(pdfView)
        NSLayoutConstraint.activate([
            pdfView.topAnchor.constraint(equalTo: view.topAnchor),
            pdfView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pdfView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        #if !targetEnvironment(macCatalyst)
        view.addInteraction(pencilInteraction)
        persistentCanvasAnchor.translatesAutoresizingMaskIntoConstraints = false
        persistentCanvasAnchor.backgroundColor = .clear
        persistentCanvasAnchor.isAccessibilityElement = false
        persistentCanvasAnchor.accessibilityElementsHidden = true
        view.addSubview(persistentCanvasAnchor)
        NSLayoutConstraint.activate([
            persistentCanvasAnchor.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            persistentCanvasAnchor.topAnchor.constraint(equalTo: view.topAnchor),
            persistentCanvasAnchor.widthAnchor.constraint(equalToConstant: 1),
            persistentCanvasAnchor.heightAnchor.constraint(equalToConstant: 1),
        ])
        #endif
        view.addSubview(loadingProgressView)
        NSLayoutConstraint.activate([
            loadingProgressView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            loadingProgressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            loadingProgressView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    func pdfView(_ pdfView: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        synchronizePageInputState()
        guard let document = pdfView.document else { return nil }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { return nil }
        if let canvas = pageCanvases[pageIndex],
            pageIndexByCanvas[ObjectIdentifier(canvas)] == pageIndex,
            let overlay = pageOverlays[pageIndex]
        {
            gestureCoordinator.configure(canvas, overlay: overlay, pageIndex: pageIndex)
            preparePageInk(overlay, page: page, index: pageIndex, applyDrawing: false)
            return overlay
        }

        let pageSize = PDFAnnotationConverter.displaySize(
            for: page.bounds(for: .cropBox),
            rotation: page.rotation
        )
        let overlay =
            overlayStore.overlay(for: page)
            ?? JotPDFPageCanvasOverlay(
                canvas: JotCanvasView(frame: .zero),
                pageSize: pageSize,
                drawingWidth: currentPageSize.width
            )
        guard let canvas = overlay.canvas as? JotCanvasView else { return nil }
        gestureCoordinator.configure(canvas, overlay: overlay, pageIndex: pageIndex)
        overlay.bounds = CGRect(origin: .zero, size: pageSize)
        overlay.prepareForPage(size: pageSize, drawingWidth: currentPageSize.width)
        overlay.configure(in: pdfView, pdfScaleFactor: pdfView.scaleFactor)
        canvas.delegate = self
        observePageInput(on: canvas)
        shapeCoordinator.attach(canvas)
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.clipsToBounds = true
        canvas.overrideUserInterfaceStyle = canvasAppearance
        canvas.isScrollEnabled = false
        canvas.bounces = false
        canvas.contentInset = .zero
        overlayStore.register(overlay, page: page, index: pageIndex)
        updatePageCanvasRenderer(for: canvas)
        synchronizePageInputState()
        preparePageInk(overlay, page: page, index: pageIndex, applyDrawing: false)

        return overlay
    }

    func pdfView(
        _ pdfView: PDFView,
        willDisplayOverlayView overlayView: UIView,
        for page: PDFPage
    ) {
        guard let overlay = overlayView as? JotPDFPageCanvasOverlay,
            let canvas = overlay.canvas as? JotCanvasView,
            let document = pdfView.document
        else { return }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { return }
        synchronizePageInputState()
        gestureCoordinator.configure(canvas, overlay: overlay, pageIndex: pageIndex)
        canvas.backgroundColor = .clear
        canvas.delegate = self
        shapeCoordinator.attach(canvas)
        overlayStore.register(overlay, page: page, index: pageIndex)
        if overlay.bounds.width > 0, overlay.bounds.height > 0 {
            overlay.prepareForPage(size: overlay.bounds.size, drawingWidth: currentPageSize.width)
        }
        updatePageCanvasRenderer(for: canvas)
        overlay.beginDisplayingInk()
        preparePageInk(overlay, page: page, index: pageIndex, applyDrawing: true)
        scheduleInkPrefetch()
#if DEBUG
        overlay.beginGeometryDiagnosticTracking()
        overlay.recordGeometryDiagnostic("pdf.pageDisplayed.drawingLoaded", includeCoordinateProbes: true)
#endif
        #if DEBUG
        publishInteractionFixture(canvas: canvas, pageIndex: pageIndex)
        #endif
        updatePageCanvasRenderer(for: canvas)
        synchronizePageInputState()

        // PDFKit may finish applying the page transform immediately after
        // willDisplayOverlayView. Re-measure once the overlay has its settled
        // frame so the initial fit scale cannot remain cached on the canvas.
        Task { @MainActor [weak self, weak canvas] in
            await Task.yield()
            guard let self, let canvas,
                pageIndexByCanvas[ObjectIdentifier(canvas)] == pageIndex
            else { return }
            canvas.layoutIfNeeded()
            updatePageCanvasRenderer(for: canvas)
            #if DEBUG
            overlay.recordGeometryDiagnostic("pdf.pageDisplayed.settled", includeCoordinateProbes: true)
            publishInteractionFixture(canvas: canvas, pageIndex: pageIndex)
            #endif

        }
    }

    func pdfView(
        _ pdfView: PDFView,
        willEndDisplayingOverlayView overlayView: UIView,
        for page: PDFPage
    ) {
        // PDFKit recycles overlay views as pages leave the viewport. Remove
        // the old page mapping so a reused canvas cannot remain registered
        // under both its former and its current page index.
        guard let overlay = overlayView as? JotPDFPageCanvasOverlay,
            let canvas = overlay.canvas as? JotCanvasView
        else { return }
        guard overlayStore.overlay(for: page) === overlay else { return }
#if DEBUG
        overlay.endGeometryDiagnosticTracking()
#endif
        // Capture any final sample before detaching. A scroll alone must not
        // round-trip an unchanged, possibly legacy, drawing through the adapter.
        if overlay.hasUncommittedInk { canvasViewDrawingDidChange(canvas) }
        finishPageInput(on: canvas)
        #if DEBUG
        if EditorInteractionFixture.tool != nil, let index = pageIndexByCanvas[ObjectIdentifier(canvas)] {
            view.subviews.first { $0.accessibilityIdentifier == "editor.page.\(index)" }?.removeFromSuperview()
        }
        #endif
        guard overlayStore.remove(overlay, page: page) else { return }
        scheduleInkPrefetch()
        if activeLassoCanvas === canvas {
            toolPicker.removeObserver(canvas)
            _ = canvas.resignFirstResponder()
            activeLassoCanvas = nil
            restorePersistentToolPickerIfNeeded()
        }
        gestureCoordinator.detach(canvas)
        shapeCoordinator.detach(canvas)
        synchronizePageInputState()
    }

    private func synchronizePageInputState() {
        zoomCoordinator.observe(gestureCoordinator.pdfNavigationScrollViews())
        // Keep PDF navigation available while the ruler is active. Ruler
        // manipulation remains PencilKit's responsibility on the active page.
        zoomCoordinator.observeDoubleTapZoom(in: pdfView)
        #if !targetEnvironment(macCatalyst)
        isApplyingPageInputState = true
        defer { isApplyingPageInputState = false }
        #endif
        gestureCoordinator.update(
            isEditing: isEditingEnabled,
            tool: selectedToolFromPickerIfAvailable(),
            rulerActive: cachedRulerActive,
            activePageIndex: currentPDFPageIndex,
            overlays: pageOverlays
        )
        #if !targetEnvironment(macCatalyst)
        // PKCanvasView.isRulerActive can notify the shared picker while the
        // coordinator deactivates the old page. Restore the picker-owned value
        // after all page-local canvas states have been applied.
        if toolPicker.isRulerActive != cachedRulerActive {
            toolPicker.isRulerActive = cachedRulerActive
        }
        #endif
        #if DEBUG
        EditorInteractionFixture.pickerRulerActive = cachedRulerActive
        if EditorInteractionFixture.tool != nil {
            for (index, canvas) in pageCanvases {
                publishInteractionFixture(canvas: canvas, pageIndex: index)
            }
        }
        #endif
    }

    private func selectedToolFromPickerIfAvailable() -> any PKTool {
        #if !targetEnvironment(macCatalyst)
        return selectedToolFromPicker()
        #else
        return selectedCanvasTool
        #endif
    }

    private func canonicalDrawing(
        from localDrawing: PKDrawing,
        pageIndex: Int,
        overlay: JotPDFPageCanvasOverlay
    ) -> PKDrawing {
        let interval = EditorInkPerformance.begin("Page Ink Conversion")
        defer { interval.end() }
#if DEBUG
        let started = ProcessInfo.processInfo.systemUptime
        var mappingSampleCount = 0
        var interpolationSampleCount = 0
        var originalPointCount = 0
        var mappedPointCount = 0
        var interpolatedPointCount = 0
        let result = JotPageCanvasCoordinateAdapter.documentConversion(
            from: localDrawing,
            pageIndex: pageIndex,
            overlaySize: overlay.drawingSize,
            normalizedPageSize: currentPageSize,
            pageSpacing: JotPageLayout.pageSpacing,
            previous: overlay.documentConversion,
            onStrokeMapped: { sample in
                EditorInteractionFixture.recordMappedStroke(sample)
                mappingSampleCount += 1
                originalPointCount += sample.inputPointCount
                mappedPointCount += sample.outputPointCount
                if sample.interpolated {
                    interpolationSampleCount += 1
                    interpolatedPointCount += sample.outputPointCount
                }
            }
        )
        let elapsedMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - started) * 1_000
        EditorInteractionFixture.recordCanonicalConversion(milliseconds: elapsedMilliseconds)
        JottreDiagnostics.shared.recordDrawingPipelineMetrics([
            "canonicalConversionCount": 1,
            "canonicalConversionMilliseconds": elapsedMilliseconds,
            "mappedStrokeCount": Double(mappingSampleCount),
            "interpolationStrokeCount": Double(interpolationSampleCount),
            "originalPathPointCount": Double(originalPointCount),
            "mappedPathPointCount": Double(mappedPointCount),
            "interpolatedPathPointCount": Double(interpolatedPointCount)
        ])
#else
        let result = JotPageCanvasCoordinateAdapter.documentConversion(
            from: localDrawing,
            pageIndex: pageIndex,
            overlaySize: overlay.drawingSize,
            normalizedPageSize: currentPageSize,
            pageSpacing: JotPageLayout.pageSpacing,
            previous: overlay.documentConversion
        )
#endif
        overlay.documentConversion = result.conversion
        return result.drawing
    }

    private func restorePenTool() {
        #if !targetEnvironment(macCatalyst)
        let widthKey = DefaultsKey<Double>("editor.penWidth")
        let colorKey = DefaultsKey<String>("editor.penColorHex")
        if let width = defaultsService.getValue(widthKey) {
            let color = defaultsService.getValue(colorKey).flatMap { UIColor(hex: $0) } ?? .label
            let pen = PKInkingTool(.pen, color: color, width: CGFloat(width))
            selectedCanvasTool = pen
            selectToolInPicker(pen)
            let selection = ToolSelection(
                tool: selectedToolFromPicker(),
                itemIdentifier: toolPicker.selectedToolItemIdentifier
            )
            selectedCanvasTool = selection.tool
            selectedToolItemIdentifier = selection.itemIdentifier
            lastSelectedNonEraserTool = selection
            previousSelectedTool = selection
            didSelectInitialPenTool = true
        }
        #endif
    }

    @objc
    private func handleSwipeBack(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture.state == .ended else { return }
        viewModel.didTapBackButton()
    }

    @objc
    private func applicationDidEnterBackground() {
        guard viewIfLoaded?.window != nil else { return }
        flushPendingDrawingChange()
        isInkPrefetchActive = false
        pageInk.stop()
        viewModel.setAutomaticPersistenceEnabled(false)
        for canvas in pageCanvases.values { finishPageInput(on: canvas) }
        saveScrollPosition()

        applicationBackgroundFlushTask?.cancel()
        finishApplicationBackgroundTask()
        let generation = UUID()
        applicationBackgroundTaskGeneration = generation
        applicationBackgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask(
            withName: "Persist open jot"
        ) { [weak self, generation] in
            Task { @MainActor [weak self] in
                guard self?.applicationBackgroundTaskGeneration == generation else { return }
                self?.applicationBackgroundFlushTask?.cancel()
                _ = self?.finishApplicationBackgroundTask(generation: generation)
            }
        }
        applicationBackgroundFlushTask = Task { @MainActor [weak self, generation] in
            guard let self else { return }
            await viewModel.didEnterBackground()
            if finishApplicationBackgroundTask(generation: generation) {
                applicationBackgroundFlushTask = nil
            }
        }
    }

    @objc
    private func applicationDidBecomeActive() {
        // The system Pencil-only preference can change while Jottre is
        // suspended. Refresh document navigation before the next gesture.
        guard viewIfLoaded?.window != nil else { return }
        isInkPrefetchActive = true
        viewModel.setAutomaticPersistenceEnabled(true)
        synchronizePageInputState()
    }

    @objc
    private func applicationWillTerminate() {
        flushPendingDrawingChange()
        viewModel.setAutomaticPersistenceEnabled(false)
        applicationBackgroundFlushTask?.cancel()
        Task { @MainActor [viewModel] in await viewModel.applicationWillTerminate() }
    }

    @discardableResult
    private func finishApplicationBackgroundTask(generation: UUID? = nil) -> Bool {
        if let generation, generation != applicationBackgroundTaskGeneration { return false }
        guard applicationBackgroundTaskIdentifier != .invalid else { return false }
        UIApplication.shared.endBackgroundTask(applicationBackgroundTaskIdentifier)
        applicationBackgroundTaskIdentifier = .invalid
        applicationBackgroundTaskGeneration = nil
        return true
    }

    @objc private func pdfScaleDidChange() {
        zoomCoordinator.scaleChanged()
    }

    @objc private func handleTwoFingerDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .recognized,
              pdfView.document != nil,
              isEditingEnabled,
              let undoManager = inkUndoManager,
              undoManager.canUndo else { return }
        debugScribbleUndoState("two finger undo invoked", pageIndex: currentPDFPageIndex, manager: undoManager)
        undoManager.undo()
        debugScribbleUndoState("two finger undo completed", pageIndex: currentPDFPageIndex, manager: undoManager)
    }

    private func updatePageOverlayRendererZoom() {
        for canvas in pageCanvases.values {
            updatePageCanvasRenderer(for: canvas)

        }
    }

    private func updatePageOverlayVisibleRegions() {
        for overlay in pageOverlays.values {
            overlay.updateCanvasVisibleRegion(recordDiagnostics: false)
        }
        scheduleInkPrefetch()
    }

#if DEBUG
    private func recordPageOverlayGeometryDiagnostic(_ eventName: String) {
        for overlay in pageOverlays.values {
            overlay.recordPDFGeometryDiagnostic(eventName)
        }
    }
#endif

    private func updatePageCanvasRenderer(for canvas: PKCanvasView) {
        guard let pageIndex = pageIndexByCanvas[ObjectIdentifier(canvas)],
            let overlay = pageOverlays[pageIndex]
        else { return }
        overlay.configure(in: pdfView, pdfScaleFactor: pdfView.scaleFactor)
    }

    private var inkAppearance: UIUserInterfaceStyle {
        canvasAppearance == .unspecified ? traitCollection.userInterfaceStyle : canvasAppearance
    }

    private func pageInkKey(_ page: PDFPage, index: Int, size: CGSize? = nil) -> JotPageInkKey? {
        guard let key = pageInk.key(for: page, index: index, normalizedSize: currentPageSize, size: size)
        else { return nil }
        return JotPageInkKey(drawing: key, appearance: inkAppearance)
    }

    private func preparePageInk(
        _ overlay: JotPDFPageCanvasOverlay, page: PDFPage, index: Int, applyDrawing: Bool
    ) {
        guard let key = pageInkKey(page, index: index, size: overlay.drawingSize) else { return }
        if let applied = overlay.appliedInkKey, applied != key {
            overlay.showNativeInk()
        } else {
            overlay.prepareCachedInk(pageInk.presentation(for: key), for: key)
        }
        guard applyDrawing else { return }
        let previous = overlay.appliedInkKey
        if previous == key {
            overlay.prepareNativeRender(for: key)
            return
        }
        defer { overlay.recordSynchronizedDrawing() }
        let drawing = pageInk.drawing(for: key.drawing)
        overlay.documentConversion = nil
        overlay.prepareNativeRender(for: key)
        guard previous?.drawing != key.drawing,
              !JotEditorDrawingState.drawingsMatch(overlay.canvas.drawing, drawing) else { return }
        isApplyingOverlayDrawing = true
        overlay.canvas.drawing = drawing
        isApplyingOverlayDrawing = false
    }

    private func applyViewModelDrawing(_ drawing: EditJotViewModel.Drawing) {
        viewModel.materializePageDrawing()
        let changed = inkCanvasCoordinator.load(
            drawing: drawing.value,
            strokePageIndices: drawing.strokePageIndices
        )
        guard !changed.isEmpty else { return }
        pageInk.invalidate(changed)
        for index in changed {
            guard let overlay = pageOverlays[index], let page = pdfView.document?.page(at: index) else { continue }
            preparePageInk(overlay, page: page, index: index, applyDrawing: true)
        }
        scheduleInkPrefetch()
    }

    private func observePageInput(on canvas: JotCanvasView) {
        let identity = ObjectIdentifier(canvas)
        canvas.onPencilContactChanged = { [weak self, weak canvas] active in
            guard let self, let canvas, let index = self.pageIndexByCanvas[identity] else { return }
            self.viewModel.setInput(.pencilContact, active: active, canvas: identity)
            if !active, self.pageOverlays[index]?.hasUncommittedInk == true {
                self.canvasViewDrawingDidChange(canvas)
            }
        }
        canvas.onDrawingGestureTerminated = { [weak self, weak canvas] state in
            guard let self, let canvas, let index = self.pageIndexByCanvas[identity] else { return }
            if self.pageOverlays[index]?.hasUncommittedInk == true { self.canvasViewDrawingDidChange(canvas) }
            if state == .ended {
                self.viewModel.setInput(.pencilKitTool, active: false, canvas: identity)
            } else {
                self.finishPageInput(on: canvas)
            }
        }
        canvas.observeEditingGesture()
    }

    private func finishPageInput(on canvas: JotCanvasView) {
        let identity = ObjectIdentifier(canvas)
        canvas.resetPencilContacts()
        viewModel.detachInputCanvas(identity)
        if toolUndoManager === canvas.undoManager { toolUndoManager = nil }
        if let index = pageIndexByCanvas[identity] { applyPendingScribbleUndoEvents(pageIndex: index) }
    }

    private func updateInkWorkAdmission() {
        let suspended = viewModel.activity.isInputActive || viewModel.isPersisting
        pageInk.setWorkSuspended(suspended)
        if !suspended { scheduleInkPrefetch() }
    }

    @objc private func pdfVisiblePagesChanged() { scheduleInkPrefetch() }

    private func scheduleInkPrefetch() {
        guard isInkPrefetchActive, !isInstallingPDFDocument, !viewModel.activity.isInputActive,
              !viewModel.isPersisting, inkPrefetchTask == nil else { return }
        inkPrefetchTask = Task { @MainActor [weak self] in
            // Coalesce PDFKit's layout, visibility and page change notifications.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.inkPrefetchTask = nil
            self.refreshInkPrefetch()
        }
    }

    private func refreshInkPrefetch() {
        guard !viewModel.activity.isInputActive, !viewModel.isPersisting,
              let document = pdfView.document, let current = currentPDFPageIndex else { return }
        let visiblePages = pdfView.visiblePages
        let visible = Set(visiblePages.map { document.index(for: $0) })
        if !zoomCoordinator.isZoomChanging, let window = pdfView.window {
            let scale = pdfView.scaleFactor * window.screen.nativeScale
            let viewport = pdfView.bounds
            var tiles: [Int: JotPageInkPrefetchCoordinator.TileTarget] = [:]
            for index in visible.union([current - 1, current, current + 1])
                where (0..<document.pageCount).contains(index) {
                guard let page = document.page(at: index),
                      let key = pageInkKey(page, index: index)?.drawing else { continue }
                let pageRect = pdfView.convert(key.cropBox, from: page).standardized
                guard pageRect.width > 0, pageRect.height > 0 else { continue }
                // For neighbors prepare only the part approaching the viewport.
                let interest = visible.contains(index) ? viewport : viewport.insetBy(dx: 0, dy: viewport.height / 2)
                let rect = pageRect.intersection(interest)
                guard !rect.isNull, !rect.isEmpty else { continue }
                let x = key.size.width / pageRect.width
                let y = key.size.height / pageRect.height
                let drawingRect = CGRect(
                    x: (rect.minX - pageRect.minX) * x, y: (rect.minY - pageRect.minY) * y,
                    width: rect.width * x, height: rect.height * y
                )
                let pixelsPerPoint = scale * (PDFAnnotationConverter.displaySize(
                    for: key.cropBox, rotation: key.rotation
                ).width / key.size.width)
                // Bucketing avoids replacing tiles because of floating-point noise.
                guard pixelsPerPoint.isFinite, pixelsPerPoint > 0 else { continue }
                let bucket = pow(2, ceil(log2(min(pixelsPerPoint, 64)) * 4) / 4)
                tiles[index] = .init(rect: drawingRect, scale: bucket)
            }
            lastTileTargets = tiles
        }
        pageInk.update(
            in: document, current: current, visible: visible, normalizedSize: currentPageSize,
            appearance: inkAppearance, tiles: lastTileTargets
        ) { [weak self] key in
            guard let self, let overlay = self.pageOverlays[key.drawing.index],
                  overlay.appliedInkKey == key else { return }
            overlay.prepareCachedInk(self.pageInk.presentation(for: key), for: key)
        }
    }

    private func updateInkAppearance() {
        guard inkAppearance != lastInkAppearance else { return }
        lastInkAppearance = inkAppearance
        pageInk.invalidate()
        for (index, overlay) in pageOverlays {
            guard let page = pdfView.document?.page(at: index) else { continue }
            preparePageInk(overlay, page: page, index: index, applyDrawing: true)
        }
        scheduleInkPrefetch()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        pageInk.trim()
        scheduleInkPrefetch()
    }

    private func pageIndex(for stroke: PKStroke) -> Int {
        let stride = currentPageSize.height + JotPageLayout.pageSpacing
        guard stride.isFinite, stride > 0 else { return 0 }
        return max(0, Int(floor(max(0, stroke.renderBounds.midY) / stride)))
    }

    private func registerDrawingUndo(
        snapshot: EditJotViewModel.Drawing,
        inverse: EditJotViewModel.Drawing,
        manager: UndoManager?,
        pageIndex: Int? = nil,
        action: String = "drawing"
    ) {
        guard let manager else { return }
        debugScribbleUndoState("register \(action) undo", pageIndex: pageIndex, manager: manager)
        let shouldCreateGroup = !manager.isUndoing && !manager.isRedoing && manager.groupingLevel == 0
        if !manager.isUndoing && !manager.isRedoing && manager.groupingLevel > 0 {
            debugScribbleUndoState("register \(action) inside enclosing group", pageIndex: pageIndex, manager: manager)
        }
        if shouldCreateGroup {
            manager.beginUndoGrouping()
        }
        manager.registerUndo(withTarget: self) { target in
            target.applyDrawingUndo(snapshot, inverse: inverse, manager: manager)
        }
        if shouldCreateGroup {
            manager.endUndoGrouping()
        }
    }

    private func applyDrawingUndo(
        _ snapshot: EditJotViewModel.Drawing,
        inverse: EditJotViewModel.Drawing,
        manager: UndoManager?
    ) {
        debugScribbleUndoState("apply drawing undo begin", manager: manager)
        applyViewModelDrawing(snapshot)
        viewModel.didChangeDrawing(
            snapshot.value,
            strokePageIndices: snapshot.strokePageIndices,
            detectsScribbleErase: false
        )
        registerDrawingUndo(
            snapshot: inverse,
            inverse: snapshot,
            manager: manager,
            pageIndex: snapshot.strokePageIndices.last,
            action: "undo/redo inverse"
        )
        debugScribbleUndoState(
            "apply drawing undo end",
            pageIndex: snapshot.strokePageIndices.last,
            manager: manager
        )
    }

    #if DEBUG
    private func debugScribbleUndoState(
        _ operation: String,
        pageIndex: Int? = nil,
        manager: UndoManager?
    ) {
        undoDebugSequence &+= 1
        let identity = manager.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let canvas = pageIndex.flatMap { pageCanvases[$0] }
        let canvasIdentity = canvas.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let strokeSeeds = EditorInteractionFixture.tool == nil
            ? [] : inkCanvasCoordinator.committedDrawing.strokes.map(\.randomSeed)
        EditorInteractionFixture.recordUndoTrace(
            "\(operation) page=\(pageIndex.map(String.init) ?? "unknown") canvas=\(canvasIdentity) " +
                "manager=\(identity) groupingLevel=\(manager?.groupingLevel ?? -1) " +
                "groupsByEvent=\(manager?.groupsByEvent ?? false) canUndo=\(manager?.canUndo ?? false) " +
                "canRedo=\(manager?.canRedo ?? false) undoAction=\(manager?.undoActionName ?? "") " +
                "redoAction=\(manager?.redoActionName ?? "") isUndoing=\(manager?.isUndoing ?? false) " +
                "isRedoing=\(manager?.isRedoing ?? false) seeds=\(strokeSeeds)"
        )
        print(
            "[InkUndo #\(undoDebugSequence)] \(operation) page=\(pageIndex.map(String.init) ?? "unknown") " +
            "canvas=\(canvasIdentity) manager=\(identity) strokes=\(inkCanvasCoordinator.strokeCount) " +
            "seeds=\(strokeSeeds) groupsByEvent=\(manager?.groupsByEvent ?? false) " +
            "canUndo=\(manager?.canUndo ?? false) canRedo=\(manager?.canRedo ?? false) " +
            "groupingLevel=\(manager?.groupingLevel ?? -1) " +
            "isUndoing=\(manager?.isUndoing ?? false) isRedoing=\(manager?.isRedoing ?? false)"
        )
    }
#else
    private func debugScribbleUndoState(
        _ operation: String,
        pageIndex: Int? = nil,
        manager: UndoManager?
    ) {}
#endif

    private var inkUndoManager: UndoManager? {
        if let toolUndoManager { return toolUndoManager }
        guard let currentPDFPageIndex else { return nil }
        if activeScribbleUndoPageIndex == currentPDFPageIndex,
            let activeScribbleUndoManager {
            return activeScribbleUndoManager
        }
        return pageCanvases[currentPDFPageIndex]?.undoManager

    }

    private func handleLoadingProgress(_ progress: Double?) {
        guard let progress else {
            UIView.animate(withDuration: 0.4) { self.loadingProgressView.alpha = 0 }
            return
        }
        loadingProgressView.setProgress(Float(progress), animated: progress > 0)
    }

    private var lastPageKey: DefaultsKey<Int> {
        DefaultsKey<Int>("jot.lastPage.\(viewModel.jotFileInfo.url.path)")
    }

    private func saveScrollPosition() {
        guard let page = currentPDFPageIndex else { return }
        defaultsService.set(lastPageKey, value: page)
    }

    private var currentPDFPageIndex: Int? {
        guard let page = pdfView.currentPage,
            let document = pdfView.document
        else { return nil }
        let index = document.index(for: page)
        return index == NSNotFound ? nil : index
    }

    @objc private func pdfPageChanged() {
        guard !isInstallingPDFDocument else { return }
        scheduleInkPrefetch()
        guard let pageIndex = currentPDFPageIndex else { return }
        JottreDiagnostics.shared.recordPage(pageIndex, strokeCount: inkCanvasCoordinator.strokeCount)
        pendingScrollPage = pageIndex
        defaultsService.set(lastPageKey, value: pageIndex)
        #if !targetEnvironment(macCatalyst)
        synchronizePageInputState()
        #endif
    }

}

#if !targetEnvironment(macCatalyst)
// MARK: - PencilKit tool picker

extension EditJotViewController: PKToolPickerObserver {

    func toolPickerIsRulerActiveDidChange(_ toolPicker: PKToolPicker) {
        guard !isApplyingPageInputState else { return }
        cachedRulerActive = toolPicker.isRulerActive
        #if DEBUG
        EditorInteractionFixture.pickerRulerActive = cachedRulerActive
        #endif
        synchronizePageInputState()
    }

    @available(iOS, introduced: 13.0, deprecated: 18.0)
    func toolPickerSelectedToolDidChange(_ toolPicker: PKToolPicker) {
        scheduleSelectedCanvasToolUpdate()
    }

    @available(iOS 18.0, *)
    func toolPickerSelectedToolItemDidChange(_ toolPicker: PKToolPicker) {
        scheduleSelectedCanvasToolUpdate()
    }

    func toolPickerVisibilityDidChange(_ toolPicker: PKToolPicker) {
        synchronizePageInputState()
        if isEditingEnabled && !toolPicker.isVisible {
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.restorePersistentToolPickerIfNeeded()
            }
        }
    }

    private func scheduleSelectedCanvasToolUpdate() {
        selectedToolUpdateTask?.cancel()
        selectedToolUpdateTask = Task { @MainActor [weak self] in
            // PencilKit publishes the item selection after its observer callback.
            await Task.yield()
            guard !Task.isCancelled else { return }
            self?.selectedCanvasToolDidChange()
        }
    }

    private func selectedCanvasToolDidChange() {
        synchronizeSelectedToolFromPicker(recordHistory: true)
        updateCanvasInteraction()
    }

    private func synchronizeSelectedToolFromPicker(recordHistory: Bool = false) {
        let selectedTool = selectedToolFromPicker()
        let selectedIdentifier = toolPicker.selectedToolItemIdentifier
        if let previousIdentifier = selectedToolItemIdentifier,
            previousIdentifier != selectedIdentifier,
            recordHistory
        {
            previousSelectedTool = ToolSelection(
                tool: selectedCanvasTool,
                itemIdentifier: previousIdentifier
            )
        }
        selectedToolItemIdentifier = selectedIdentifier
        if !(selectedTool is PKEraserTool) {
            lastSelectedNonEraserTool = ToolSelection(
                tool: selectedTool,
                itemIdentifier: selectedIdentifier
            )
        }
        selectedCanvasTool = selectedTool
    }

    private func selectedToolFromPicker() -> any PKTool {
        if #available(iOS 18.0, *) {
            let item = toolPicker.selectedToolItem
            if let item = item as? PKToolPickerInkingItem { return item.inkingTool }
            if let item = item as? PKToolPickerEraserItem { return item.eraserTool }
            if let item = item as? PKToolPickerLassoItem { return item.lassoTool }
        }
        if #unavailable(iOS 18.0) {
            return toolPicker.selectedTool
        }
        return PKInkingTool(.pen)
    }

    private func selectToolInPicker(_ selection: ToolSelection) {
        if toolPicker.toolItems.contains(where: { $0.identifier == selection.itemIdentifier }) {
            toolPicker.selectedToolItemIdentifier = selection.itemIdentifier
            return
        }

        // Prefer an exact public-tool match, then fall back to the nearest
        // installed item when the picker no longer contains the old item.
        let exactItem = toolPicker.toolItems.first { Self.matches($0, selection.tool, includeSettings: true) }
        let compatibleItem = exactItem ?? toolPicker.toolItems.first {
            Self.matches($0, selection.tool, includeSettings: false)
        }
        if let compatibleItem { toolPicker.selectedToolItemIdentifier = compatibleItem.identifier }
    }

    private func selectToolInPicker(_ tool: any PKTool) {
        guard let item = toolPicker.toolItems.first(where: {
            Self.matches($0, tool, includeSettings: false)
        }) else { return }
        selectToolInPicker(ToolSelection(tool: tool, itemIdentifier: item.identifier))
    }

    private func selectEraserInPicker() {
        // The system picker uses fixed-width bitmap eraser items on current
        // iPadOS releases; requiring the legacy `.bitmap` type can miss them.
        let eraserItem = toolPicker.toolItems.first { item in
            (item as? PKToolPickerEraserItem)?.eraserTool.eraserType == .bitmap
        } ?? toolPicker.toolItems.first { $0 is PKToolPickerEraserItem }
        guard let eraserItem else { return }
        toolPicker.selectedToolItemIdentifier = eraserItem.identifier
    }

    private static func matches(
        _ item: PKToolPickerItem,
        _ tool: any PKTool,
        includeSettings: Bool
    ) -> Bool {
        if let desired = tool as? PKInkingTool, let candidate = item as? PKToolPickerInkingItem {
            let actual = candidate.inkingTool
            guard actual.inkType == desired.inkType else { return false }
            guard includeSettings else { return true }
            return actual.width == desired.width && actual.color.isEqual(desired.color)
        }
        if let desired = tool as? PKEraserTool, let candidate = item as? PKToolPickerEraserItem {
            let actual = candidate.eraserTool
            guard actual.eraserType == desired.eraserType else { return false }
            return !includeSettings || actual.width == desired.width
        }
        return tool is PKLassoTool && item is PKToolPickerLassoItem
    }

}

// MARK: - Apple Pencil double-tap

@available(iOS 17.5, *)
extension EditJotViewController: UIPencilInteractionDelegate {
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard isEditingEnabled else { return }

        switch UIPencilInteraction.preferredTapAction {
        case .switchEraser:
            let selectedTool = selectedToolFromPicker()
            if selectedTool is PKEraserTool {
                if let lastSelectedNonEraserTool {
                    selectToolInPicker(lastSelectedNonEraserTool)
                } else {
                    selectToolInPicker(PKInkingTool(.pen))
                }
            } else {
                let identifier = toolPicker.selectedToolItemIdentifier
                lastSelectedNonEraserTool = ToolSelection(tool: selectedTool, itemIdentifier: identifier)
                selectEraserInPicker()
            }
        case .switchPrevious:
            if let previousSelectedTool {
                selectToolInPicker(previousSelectedTool)
            }
        case .showColorPalette, .showInkAttributes, .showContextualPalette:
            break
        case .ignore, .runSystemShortcut:
            break
        @unknown default:
            break
        }
    }
}
#endif

// MARK: - Navigation

extension EditJotViewController {

    fileprivate func handleEditing(isEditing: Bool?) {
        let rightNavigationBarButtonItems = makeRightNavigationBarButtonItems(isEditing: isEditing)
        isEditingEnabled = isEditing == true

        if let isEditing, isEditing {
            swipeBackGesture.isEnabled = false

            #if !targetEnvironment(macCatalyst)
            if !didSelectInitialPenTool {
                didSelectInitialPenTool = true
                if !(selectedCanvasTool is PKInkingTool) {
                    let pen = PKInkingTool(.pen, color: .label, width: 5)
                    selectedCanvasTool = pen
                    selectToolInPicker(pen)
                }
            }
            #endif
        } else {
            swipeBackGesture.isEnabled = true
            #if !targetEnvironment(macCatalyst)
            if let inking = selectedCanvasTool as? PKInkingTool {
                let widthKey = DefaultsKey<Double>("editor.penWidth")
                let colorKey = DefaultsKey<String>("editor.penColorHex")
                defaultsService.set(widthKey, value: Double(inking.width))
                defaultsService.set(colorKey, value: inking.color.hexString)
            }
            #endif
        }

        #if !targetEnvironment(macCatalyst)
        selectedCanvasToolDidChange()
        #else
        updateCanvasInteraction()
        #endif

        if let firstItem = rightNavigationBarButtonItems.first,
            rightNavigationBarButtonItems.count == 1
        {
            navigationItem.setRightBarButton(firstItem, animated: false)
        } else {
            navigationItem.setRightBarButtonItems(rightNavigationBarButtonItems, animated: false)
        }
    }

    private func updateCanvasInteraction() {
        synchronizePageInputState()
        #if !targetEnvironment(macCatalyst)
        persistentCanvasAnchor.preservesFirstResponder = CanvasTouchRouting.usesPersistentResponder(
            isEditing: isEditingEnabled, tool: selectedToolFromPickerIfAvailable())
        if isEditingEnabled { restorePersistentToolPickerIfNeeded() }
        #endif
    }



    #if !targetEnvironment(macCatalyst)

    private func activateLassoCanvas(_ canvas: JotCanvasView) {
        guard isEditingEnabled, selectedToolFromPickerIfAvailable() is PKLassoTool,
            canvas.window != nil, pageIndexByCanvas[ObjectIdentifier(canvas)] != nil else { return }
        // PencilKit can move focus into its native selection responder. Once
        // this page owns the lasso session, preserve that internal focus.
        if activeLassoCanvas === canvas { return }
        persistentCanvasAnchor.preservesFirstResponder = false
        _ = persistentCanvasAnchor.resignFirstResponder()
        if activeLassoCanvas !== canvas { _ = activeLassoCanvas?.resignFirstResponder() }
        if let previousCanvas = activeLassoCanvas, previousCanvas !== canvas {
            toolPicker.removeObserver(previousCanvas)
        }
        activeLassoCanvas = canvas
        // PKCanvasView handles picker attribute changes (including recoloring
        // its active lasso selection) only while it observes this picker.
        toolPicker.addObserver(canvas)
        if canvas.firstResponderInHierarchy == nil {
            _ = canvas.becomeFirstResponder()
        }
        if let responder = canvas.firstResponderInHierarchy {
            toolPicker.setVisible(true, forFirstResponder: responder)
        }
        #if DEBUG
        if let index = pageIndexByCanvas[ObjectIdentifier(canvas)] {
            publishInteractionFixture(canvas: canvas, pageIndex: index)
        }
        #endif
    }

    private func restorePersistentToolPickerIfNeeded() {
        guard isEditingEnabled, isToolPickerObserverAttached,
            persistentCanvasAnchor.window != nil, !isRestoringToolPicker else { return }
        isRestoringToolPicker = true
        defer { isRestoringToolPicker = false }
        if selectedToolFromPickerIfAvailable() is PKLassoTool, let canvas = activeLassoCanvas,
            canvas.window != nil {
            if let responder = canvas.firstResponderInHierarchy {
                if !toolPicker.isVisible { toolPicker.setVisible(true, forFirstResponder: responder) }
            } else if !toolPicker.isVisible {
                _ = canvas.becomeFirstResponder()
                toolPicker.setVisible(true, forFirstResponder: canvas)
            }
            return
        }
        if let canvas = activeLassoCanvas {
            toolPicker.removeObserver(canvas)
            _ = canvas.resignFirstResponder()
        }
        activeLassoCanvas = nil
        if !persistentCanvasAnchor.isFirstResponder { _ = persistentCanvasAnchor.becomeFirstResponder() }
        if !toolPicker.isVisible { toolPicker.setVisible(true, forFirstResponder: persistentCanvasAnchor) }
    }
    #endif

    private var isDrawAndHoldShapeConversionEnabled: Bool {
        defaultsService.getValue(.drawAndHoldShapeConversionEnabled) ?? true
    }

    @discardableResult
    private func toggleDrawAndHoldShapeConversion() -> Bool {
        let isEnabled = !isDrawAndHoldShapeConversionEnabled
        defaultsService.set(.drawAndHoldShapeConversionEnabled, value: isEnabled)
        shapeCoordinator.isEnabled = isEnabled

        return isEnabled
    }

    private func makeDrawAndHoldShapeConversionMenuElement() -> UIDeferredMenuElement {
        UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else {
                completion([])
                return
            }
            let action = UIAction(
                title: L10n.EditJot.ShapeSnap.title,
                image: UIImage(systemName: "square.on.circle"),
                state: isDrawAndHoldShapeConversionEnabled ? .on : .off
            ) { [weak self] action in
                guard let self else { return }
                let isEnabled = toggleDrawAndHoldShapeConversion()
                action.state = isEnabled ? .on : .off
            }
            completion([action])
        }
    }

    fileprivate func makeRightNavigationBarButtonItems(isEditing: Bool?) -> [UIBarButtonItem] {
        var barButtonItems = [UIBarButtonItem]()

        weak var moreBarButtonItemRef: UIBarButtonItem?
        viewModel.visiblePageProvider = { [weak self] in
            self?.currentPDFPageIndex
        }
        viewModel.onPresentPageTrash = { [weak self] in self?.presentPageTrash() }
        let menuConfigurations = viewModel.menuConfigurations.make(popoverAnchorProvider: {
            guard let barButtonItem = moreBarButtonItemRef else { return nil }
            return { $0.barButtonItem = barButtonItem }
        })
        let baseMenu = UIMenu.make(jotMenuConfigurations: menuConfigurations)
        var menuChildren = baseMenu.children
        let shapeConversionIndex = min(3, menuChildren.endIndex)
        menuChildren.insert(
            makeDrawAndHoldShapeConversionMenuElement(),
            at: shapeConversionIndex
        )
        let menu = baseMenu.replacingChildren(menuChildren)
        let moreBarButtonItem = symbolBarButtonItemFactory.make(
            symbolName: "ellipsis",
            primaryAction: .menu(menu)
        )
        moreBarButtonItemRef = moreBarButtonItem
        barButtonItems.append(moreBarButtonItem)
        barButtonItems.append(
            symbolBarButtonItemFactory.make(
                symbolName: "doc.badge.plus",
                primaryAction: .action(
                    UIAction(title: L10n.EditJot.PDF.Action.addPage) { [weak self] _ in
                        guard let self else { return }
                        let visiblePage = viewModel.visiblePageProvider?()
                        pendingScrollPage = visiblePage
                        viewModel.addPage(afterPageIndex: visiblePage)
                    }
                )
            )
        )

        if let isEditing {
            barButtonItems.append(
                symbolBarButtonItemFactory.make(
                    symbolName: isEditing ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle",
                    primaryAction: .action(
                        UIAction { [weak self] _ in
                            self?.viewModel.didTapToggleEditingButton(isEditing: isEditing)
                        }
                    )
                )
            )
        }

        return barButtonItems
    }

    private func presentPageTrash() {
        let controller = UIHostingController(
            rootView: PageTrashSheet(pages: viewModel.trashedPages) { [weak self] id in
                self?.viewModel.restoreTrashedPage(id: id) ?? false
            }
        )
        controller.modalPresentationStyle = .pageSheet
        if let sheet = controller.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(controller, animated: true)
    }
}

private struct PageTrashSheet: View {
    @Environment(\.dismiss) private var dismiss
    let pages: [TrashedPage]
    let onRestore: (UUID) -> Bool

    var body: some View {
        NavigationStack {
            List {
                if pages.isEmpty {
                    ContentUnavailableView(
                        String(localized: "editJot.pages.trashEmpty"),
                        systemImage: "trash"
                    )
                } else {
                    ForEach(pages.sorted { $0.deletedAt > $1.deletedAt }) { page in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(
                                    String.localizedStringWithFormat(
                                        String(localized: "editJot.pages.trashedPage"),
                                        page.originalIndex + 1
                                    )
                                )
                                Text(page.deletedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(String(localized: "editJot.pages.restore")) {
                                if onRestore(page.id) { dismiss() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "editJot.pages.trash"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "action.done")) { dismiss() }
                }
            }
        }
    }
}

// MARK: - Background

extension EditJotViewController {

    fileprivate func applyBackground(_ background: EditJotViewModel.Background) async {
        let defaultSize = JotPageLayout.defaultSize
        do {
            let prepared: (Data, CGSize) = try await Task.detached(priority: .utility) {
                switch background {
                case let .ruled(extraPages):
                    return (
                        try JotHybridPDFBuilder.makeRuledPDF(pageSize: defaultSize, pageCount: 1 + extraPages),
                        defaultSize
                    )
                case let .pdf(data, _, slots):
                    guard let metadata = JotPDFMetadata(pdfData: data) else {
                        throw PDFLoadService.Failure.couldNotParse
                    }
                    let size = CGSize(
                        width: defaultSize.width,
                        height: defaultSize.width * metadata.pageAspectRatio
                    )
                    return (
                        try HybridPDFManager.materializePages(
                            pdfData: data,
                            insertedPageSlots: slots,
                            blankPageCount: 0,
                            pageSize: size
                        ), size
                    )
                }
            }.value
            guard !Task.isCancelled else { return }
            currentPageSize = prepared.1
            if case .pdf = background {
                applyDocumentAppearance(isPDFBacked: true)
            } else {
                applyDocumentAppearance(isPDFBacked: false)
            }
            installPDFDocument(prepared.0)
        } catch {
            viewModel.logger.error("Failed to prepare editor PDF: \(error)")
        }
    }

    private func installPDFDocument(_ data: Data) {
        guard let document = PDFDocument(data: data), document.pageCount > 0 else { return }
        // Setting a fresh PDF makes PDFView briefly report page zero. Preserve
        // the pre-install page before that notification can replace the saved
        // index, then restore it after the new document is attached.
        let preservedPageIndex =
            JotPDFPageRestorationPolicy.targetIndex(
                pendingIndex: pendingScrollPage,
                currentIndex: currentPDFPageIndex,
                pageCount: document.pageCount
            ) ?? 0
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            page.annotations
                .filter { $0.contents == PDFAnnotationConverter.marker }
                .forEach(page.removeAnnotation)
        }
        for canvas in pageCanvases.values { finishPageInput(on: canvas) }
        overlayStore.reset()
        pageInk.reset()
        lastTileTargets = [:]
        isInstallingPDFDocument = true
        pdfView.document = document
        pdfView.autoScales = true
        if let page = document.page(at: preservedPageIndex) {
            pdfView.go(to: page)
        }
        pendingScrollPage = preservedPageIndex
        isInstallingPDFDocument = false
        scheduleInkPrefetch()
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.synchronizePageInputState()
        }
    }

    /// PencilKit interprets its black/white palette relative to the canvas's
    /// appearance. PDF pages always use their authored (light) appearance, so
    /// the picker must create colors for a light canvas even when its own UI is
    /// dark. Plain notes keep PencilKit's normal adaptive appearance.
    fileprivate func applyDocumentAppearance(isPDFBacked: Bool) {
        let canvasStyle: UIUserInterfaceStyle = isPDFBacked ? .light : .unspecified
        canvasAppearance = canvasStyle
        pageCanvases.values.forEach { $0.overrideUserInterfaceStyle = canvasStyle }
        #if !targetEnvironment(macCatalyst)
        toolPicker.colorUserInterfaceStyle = canvasStyle
        #endif
        updateInkAppearance()
    }
}

// MARK: - UIColor hex

extension UIColor {

    fileprivate convenience init?(hex: String) {
        var str = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.hasPrefix("#") { str.removeFirst() }
        guard str.count == 6 || str.count == 8 else { return nil }
        var value: UInt64 = 0
        guard Scanner(string: str).scanHexInt64(&value) else { return nil }
        if str.count == 6 {
            let red = CGFloat((value & 0xFF0000) >> 16) / 255.0
            let green = CGFloat((value & 0x00FF00) >> 8) / 255.0
            let blue = CGFloat(value & 0x0000FF) / 255.0
            self.init(red: red, green: green, blue: blue, alpha: 1)
        } else {
            let alpha = CGFloat((value & 0xFF00_0000) >> 24) / 255.0
            let red = CGFloat((value & 0x00FF_0000) >> 16) / 255.0
            let green = CGFloat((value & 0x0000_FF00) >> 8) / 255.0
            let blue = CGFloat(value & 0x0000_00FF) / 255.0
            self.init(red: red, green: green, blue: blue, alpha: alpha)
        }
    }

    fileprivate var hexString: String {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let redByte = UInt8(round(red * 255))
        let greenByte = UInt8(round(green * 255))
        let blueByte = UInt8(round(blue * 255))
        guard alpha >= 1.0 else {
            let alphaByte = UInt8(round(alpha * 255))
            return String(format: "%02X%02X%02X%02X", alphaByte, redByte, greenByte, blueByte)
        }
        return String(format: "%02X%02X%02X", redByte, greenByte, blueByte)
    }
}

// MARK: - PKCanvasViewDelegate

extension EditJotViewController: PKCanvasViewDelegate {

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        if let pageIndex = pageIndexByCanvas[ObjectIdentifier(canvasView)] {
            guard !isApplyingOverlayDrawing else { return }
#if DEBUG
            let callbackStarted = ProcessInfo.processInfo.systemUptime
            if canvasView.tool is PKLassoTool {
                pageOverlays[pageIndex]?.recordLassoDrawingStateIfChanged()
            }
            EditorInteractionFixture.recordDrawingChangeCallback()
            guard EditorInteractionFixture.drawingPipelineEnabled else {
                JottreDiagnostics.shared.recordDrawingPipelineMetrics([
                    "drawingChangeCallbackCount": 1,
                    "drawingChangePipelineDisabledCallbackCount": 1
                ])
                return
            }
            let shapeStarted = ProcessInfo.processInfo.systemUptime
#endif
            shapeCoordinator.drawingDidChange(canvasView)
#if DEBUG
            let shapeMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - shapeStarted) * 1_000
            EditorInteractionFixture.recordShapeProcessing(milliseconds: shapeMilliseconds)
#endif
            #if DEBUG
            if let canvas = canvasView as? JotCanvasView {
                publishInteractionFixture(canvas: canvas, pageIndex: pageIndex)
            }
            #endif
            guard let overlay = pageOverlays[pageIndex], overlay.hasUncommittedInk else { return }
            let converted = canonicalDrawing(from: canvasView.drawing, pageIndex: pageIndex, overlay: overlay)
            let undoManager = canvasView.undoManager
            let isUndoRedoReplay = undoManager?.isUndoing == true || undoManager?.isRedoing == true
            let previousCount = inkCanvasCoordinator.pageStrokes[pageIndex]?.count ?? 0
            let added = converted.strokes.dropFirst(previousCount)
            let scribbleCandidate = !isUndoRedoReplay && !added.isEmpty
                && ScribbleEraseProcessor.hasCandidate(in: Array(added))
            if scribbleCandidate { viewModel.materializePageDrawing() }

            let interval = EditorInkPerformance.begin("Page Ink Replacement")
#if DEBUG
            let replaceStarted = ProcessInfo.processInfo.systemUptime
#endif
            let didReplacePage = inkCanvasCoordinator.replacePage(converted, at: pageIndex)
            interval.end()
#if DEBUG
            let pageReplaceMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - replaceStarted) * 1_000
            EditorInteractionFixture.recordPageReplace(milliseconds: pageReplaceMilliseconds)
#endif
            overlay.recordSynchronizedDrawing()
            guard didReplacePage else { return }
            pageInk.invalidate([pageIndex])
            if let overlay = pageOverlays[pageIndex], let page = pdfView.document?.page(at: pageIndex),
               let key = pageInkKey(page, index: pageIndex, size: overlay.drawingSize) {
                overlay.recordNativeEdit(for: key)
            }
            scheduleInkPrefetch()
            if isUndoRedoReplay {
                debugScribbleUndoState(
                    "drawing changed during Undo/Redo replay",
                    pageIndex: pageIndex,
                    manager: undoManager
                )
            }
#if DEBUG
            let viewModelChangeStarted = ProcessInfo.processInfo.systemUptime
#endif
            if scribbleCandidate {
                viewModel.didChangeDrawing(
                    inkCanvasCoordinator.committedDrawing,
                    strokePageIndices: inkCanvasCoordinator.committedStrokePageIndices,
                    changedPageIndices: [pageIndex], scribbleAddedStrokes: Array(added)
                )
            } else {
                viewModel.didChangePageDrawing(inkCanvasCoordinator, pageIndex: pageIndex)
            }
#if DEBUG
            let viewModelChangeMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - viewModelChangeStarted) * 1_000
            EditorInteractionFixture.recordViewModelChange(milliseconds: viewModelChangeMilliseconds)
            JottreDiagnostics.shared.recordDrawingPipelineMetrics([
                "drawingChangeCallbackCount": 1,
                "drawingChangeCallbackMilliseconds": max(0, ProcessInfo.processInfo.systemUptime - callbackStarted) * 1_000,
                "shapeProcessingMilliseconds": shapeMilliseconds,
                "pageReplaceMilliseconds": pageReplaceMilliseconds,
                "viewModelChangeMilliseconds": viewModelChangeMilliseconds
            ])
#endif
            JottreDiagnostics.shared.updateInkState(strokeCount: inkCanvasCoordinator.strokeCount)
            return
        }
    }

    func canvasViewDidFinishRendering(_ canvasView: PKCanvasView) {
        guard !isApplyingOverlayDrawing,
              let index = pageIndexByCanvas[ObjectIdentifier(canvasView)],
              let overlay = pageOverlays[index], overlay.canvas === canvasView,
              let page = pdfView.document?.page(at: index), overlayStore.overlay(for: page) === overlay,
              let key = pageInkKey(page, index: index, size: overlay.drawingSize) else { return }
        overlay.nativeInkDidFinish(for: key, drawing: pageInk.drawing(for: key.drawing))
    }

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        gestureCoordinator.stopFingerNavigationDeceleration()
        if let canvas = canvasView as? JotCanvasView,
            pageIndexByCanvas[ObjectIdentifier(canvas)] != nil
        {
            if let index = pageIndexByCanvas[ObjectIdentifier(canvas)] {
                viewModel.setInput(.pencilKitTool, active: true, canvas: ObjectIdentifier(canvas))
                pageOverlays[index]?.showNativeInk()
            }
            if canvas.tool is PKLassoTool { activateLassoCanvas(canvas) }
            #if DEBUG
            if let index = pageIndexByCanvas[ObjectIdentifier(canvas)] {
                pageOverlays[index]?.recordGeometryDiagnostic(
                    "pencil.contact.started",
                    includeCoordinateProbes: true,
                    extra: [
                        "touchType": canvas.diagnosticTouchStartType as Any? ?? NSNull(),
                        "touchWindowPoint": canvas.diagnosticTouchStartInWindow.map {
                            [Double($0.x), Double($0.y)]
                        } ?? [],
                        "strokeCountAtTouchStart": canvas.diagnosticStrokeCountAtTouchStart
                    ]
                )
                if canvas.tool is PKLassoTool {
                    pageOverlays[index]?.recordGeometryDiagnostic("lasso.toolContactStarted", extra: [
                        "selectionLifecycleObservable": false
                    ])
                }
                EditorInteractionFixture.beginDrawingPipelineStroke()
                publishInteractionFixture(canvas: canvas, pageIndex: index)
                recordCanvasTouchStart(canvas, pageIndex: index)
            }
            #endif
            toolUndoManager = canvasView.undoManager
            if let activeScribbleUndoManager,
                let canvasUndoManager = canvasView.undoManager,
                activeScribbleUndoManager !== canvasUndoManager {
                self.activeScribbleUndoManager = nil
                activeScribbleUndoPageIndex = nil
            }
            if let pageIndex = pageIndexByCanvas[ObjectIdentifier(canvasView)] {
                scribbleUndoManagersByPage[pageIndex] = canvasView.undoManager
            }
            debugScribbleUndoState(
                "tool stroke began",
                pageIndex: pageIndexByCanvas[ObjectIdentifier(canvasView)],
                manager: canvasView.undoManager
            )
            // PencilKit owns ordinary gesture grouping. Jottre does not wrap
            // native stroke registrations in another UndoManager group.
            return
        }
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        if let canvas = canvasView as? JotCanvasView,
            pageIndexByCanvas[ObjectIdentifier(canvas)] != nil
        {
            let pageIndex = pageIndexByCanvas[ObjectIdentifier(canvasView)]
#if DEBUG
            if let pageIndex {
                pageOverlays[pageIndex]?.recordGeometryDiagnostic(
                    "pencil.contact.ended",
                    includeCoordinateProbes: true,
                    extra: [
                        "touchType": canvas.diagnosticTouchEndType as Any? ?? NSNull(),
                        "touchWindowPoint": canvas.diagnosticTouchEndInWindow.map {
                            [Double($0.x), Double($0.y)]
                        } ?? []
                    ]
                )
                if canvas.tool is PKLassoTool {
                    pageOverlays[pageIndex]?.recordGeometryDiagnostic("lasso.toolContactEnded", extra: [
                        "selectionLifecycleObservable": false
                    ])
                }
                recordCommittedCanvasStroke(canvas, pageIndex: pageIndex)
            }
#endif
            debugScribbleUndoState(
                "tool stroke ended",
                pageIndex: pageIndex,
                manager: canvasView.undoManager
            )
            if let pageIndex, pageOverlays[pageIndex]?.hasUncommittedInk == true {
                canvasViewDrawingDidChange(canvas)
            }
            toolUndoManager = nil
            if let pageIndex { applyPendingScribbleUndoEvents(pageIndex: pageIndex) }
            viewModel.setInput(.pencilKitTool, active: false, canvas: ObjectIdentifier(canvas))
            scheduleInkPrefetch()
            return
        }
    }

#if DEBUG
    private func recordCanvasTouchStart(_ canvas: JotCanvasView, pageIndex: Int) {
        guard let window = view.window,
              let point = canvas.diagnosticTouchStartInWindow,
              let overlay = pageOverlays[pageIndex] else { return }
        let touchInPDFView = pdfView.convert(point, from: window)
        let touchInOverlay = overlay.convert(point, from: window)
        let touchInPage = pdfView.document?.page(at: pageIndex).map {
            pdfView.convert(touchInPDFView, to: $0)
        }
        let viewport = overlay.convert(overlay.bounds, to: window)
        let canvasPoint = canvas.convert(point, from: window)
        JottreDiagnostics.shared.record("canvas.touchBegan", details: [
            "pageIndex": pageIndex,
            "touchWindow": [point.x, point.y],
            "touchPDFView": [touchInPDFView.x, touchInPDFView.y],
            "touchPage": touchInPage.map { [$0.x, $0.y] } ?? [],
            "touchOverlay": [touchInOverlay.x, touchInOverlay.y],
            "touchCanvas": [canvasPoint.x, canvasPoint.y],
            "pdfScaleFactor": pdfView.scaleFactor,
            "measuredDisplayScale": overlay.displayScale,
            "canvasZoomScale": canvas.zoomScale,
            "canvasBounds": [canvas.bounds.width, canvas.bounds.height],
            "contentSize": [canvas.contentSize.width, canvas.contentSize.height],
            "contentOffset": [canvas.contentOffset.x, canvas.contentOffset.y],
            "viewportTransform": [overlay.viewportHostTransform.a, overlay.viewportHostTransform.d],
            "overlayBounds": [overlay.bounds.width, overlay.bounds.height],
            "viewportOnScreen": [viewport.minX, viewport.minY, viewport.width, viewport.height]
        ])
    }

    private func recordCommittedCanvasStroke(_ canvas: JotCanvasView, pageIndex: Int) {
        guard let window = view.window,
              let touchPoint = canvas.diagnosticTouchStartInWindow,
              canvas.drawing.strokes.count > canvas.diagnosticStrokeCountAtTouchStart,
              let overlay = pageOverlays[pageIndex],
              let stroke = canvas.drawing.strokes.last,
              overlay.bounds.width.isFinite, overlay.bounds.width > 0,
              overlay.bounds.height.isFinite, overlay.bounds.height > 0,
              overlay.drawingSize.width.isFinite, overlay.drawingSize.width > 0,
              overlay.drawingSize.height.isFinite, overlay.drawingSize.height > 0 else { return }
        let overlayPoint = overlay.convert(touchPoint, from: window)
        let touchInPDFView = pdfView.convert(touchPoint, from: window)
        let page = pdfView.document?.page(at: pageIndex)
        let touchInPage = page.map { pdfView.convert(touchInPDFView, to: $0) }
        let expectedDrawingPoint = CGPoint(
            x: overlayPoint.x * overlay.drawingSize.width / overlay.bounds.width,
            y: overlayPoint.y * overlay.drawingSize.height / overlay.bounds.height
        )
        let strokePoint = stroke.path.first?.location.applying(stroke.transform) ?? .zero
        let actualOverlayPoint = CGPoint(
            x: strokePoint.x * overlay.bounds.width / overlay.drawingSize.width,
            y: strokePoint.y * overlay.bounds.height / overlay.drawingSize.height
        )
        let actualWindowPoint = overlay.convert(actualOverlayPoint, to: window)
        let screenError = hypot(actualWindowPoint.x - touchPoint.x, actualWindowPoint.y - touchPoint.y)
            * window.screen.scale
        let details: [String: Any] = [
            "pageIndex": pageIndex,
            "touchWindow": [touchPoint.x, touchPoint.y],
            "touchEndWindow": canvas.diagnosticTouchEndInWindow.map { [$0.x, $0.y] } ?? [],
            "touchPDFView": [touchInPDFView.x, touchInPDFView.y],
            "touchPage": touchInPage.map { [$0.x, $0.y] } ?? [],
            "touchOverlay": [overlayPoint.x, overlayPoint.y],
            "expectedDrawingPoint": [expectedDrawingPoint.x, expectedDrawingPoint.y],
            "actualStrokePoint": [strokePoint.x, strokePoint.y],
            "screenErrorPixels": screenError,
            "pdfScaleFactor": pdfView.scaleFactor,
            "measuredDisplayScale": overlay.displayScale,
            "canvasZoomScale": canvas.zoomScale,
            "canvasBounds": [canvas.bounds.width, canvas.bounds.height],
            "contentSize": [canvas.contentSize.width, canvas.contentSize.height],
            "contentOffset": [canvas.contentOffset.x, canvas.contentOffset.y],
            "viewportTransform": [overlay.viewportHostTransform.a, overlay.viewportHostTransform.d],
            "overlayBounds": [overlay.bounds.width, overlay.bounds.height],
            "pageRotation": page?.rotation ?? 0,
            "cropBox": page.map { [$0.bounds(for: .cropBox).minX, $0.bounds(for: .cropBox).minY,
                                    $0.bounds(for: .cropBox).width, $0.bounds(for: .cropBox).height] } ?? []
        ]
        JottreDiagnostics.shared.record("canvas.strokeCommitted", details: details)
        if screenError > 2 {
            JottreDiagnostics.shared.record("canvas.coordinateMismatch", details: details)
        }
        canvas.resetDiagnosticTouches()
    }
#endif

    private func flushPendingDrawingChange() {
        // Page callbacks commit synchronously to the model. Capture a final
        // snapshot only if PencilKit has delivered an unreported last sample.
        for overlay in pageOverlays.values where overlay.hasUncommittedInk {
            canvasViewDrawingDidChange(overlay.canvas)
        }
    }

}
