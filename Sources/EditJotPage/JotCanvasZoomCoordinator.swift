@preconcurrency import PencilKit
import PDFKit
import UIKit

/// Owns finger double-tap zoom and observes document zoom changes. The PDF page
/// transform carries ink during zoom; PencilKit tiles refresh after it settles.
@MainActor
final class JotCanvasZoomCoordinator: NSObject, UIGestureRecognizerDelegate {
    struct PageFitScales: Equatable {
        let shortSide: CGFloat
        let longSide: CGFloat
    }

    struct ScaleRange: Equatable {
        let minimum: CGFloat
        let maximum: CGFloat
    }

    private let refresh: @MainActor () -> Void
    private let updateVisibleRegion: @MainActor () -> Void
#if DEBUG
    private let debugEventHandler: @MainActor (String) -> Void
#endif
    private var settleTask: Task<Void, Never>?
    private let pinches = NSHashTable<UIPinchGestureRecognizer>.weakObjects()
    private let pans = NSHashTable<UIPanGestureRecognizer>.weakObjects()
    private weak var observedScrollView: UIScrollView?
    private var scrollOffsetObservation: NSKeyValueObservation?
    var didScrollViewport: (@MainActor (CGFloat) -> Void)?
    private let nativeDoubleTapStates = NSMapTable<UITapGestureRecognizer, NSNumber>.weakToStrongObjects()
    private weak var doubleTapHost: PDFView?
    private(set) var doubleTapRecognizer: UITapGestureRecognizer?
    private var lastZoomScaleBucket: Int?
    private var isPinchZoomInProgress = false
    private var isDoubleTapZoomInProgress = false
    var didSettleGeometry: (@MainActor () -> Void)?
    var isZoomChanging: Bool { isPinchZoomInProgress || isDoubleTapZoomInProgress || settleTask != nil }

    private static let minimumPinchMaximumScale: CGFloat = 16
    private static let pinchMaximumScalePerFit: CGFloat = 4
    private static let preferredPinchMaximumScale: CGFloat = 64
    private static let fitScaleTolerance: CGFloat = 0.005

#if DEBUG
    init(
        refresh: @escaping @MainActor () -> Void,
        updateVisibleRegion: @escaping @MainActor () -> Void = {},
        debugEventHandler: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        self.refresh = refresh
        self.updateVisibleRegion = updateVisibleRegion
        self.debugEventHandler = debugEventHandler
    }
#else
    init(
        refresh: @escaping @MainActor () -> Void,
        updateVisibleRegion: @escaping @MainActor () -> Void = {}
    ) {
        self.refresh = refresh
        self.updateVisibleRegion = updateVisibleRegion
    }
#endif
    deinit {
        settleTask?.cancel()
    }

    func observe(_ scrollViews: [UIScrollView]) {
        for scrollView in scrollViews {
            if let pinch = scrollView.pinchGestureRecognizer, !pinches.contains(pinch) {
                pinches.add(pinch)
                pinch.addTarget(self, action: #selector(pinchChanged))
            }
            let pan = scrollView.panGestureRecognizer
            if !pans.contains(pan) {
                pans.add(pan)
                pan.addTarget(self, action: #selector(pagePanChanged))
            }
        }
    }

    func observeDoubleTapZoom(in pdfView: PDFView, isEnabled: Bool = true) {
        if doubleTapHost !== pdfView {
            stopObservingDoubleTapZoom()
            doubleTapHost = pdfView
        }

        if let scrollView = documentScrollView(in: pdfView), observedScrollView !== scrollView {
            observedScrollView = scrollView
            scrollOffsetObservation = scrollView.observe(\.contentOffset, options: [.old, .new]) {
                [weak self] _, change in
                guard let old = change.oldValue, let new = change.newValue, old != new else { return }
                MainActor.assumeIsolated { self?.didScrollViewport?(new.y - old.y) }
            }
        }
        suppressNativeDoubleTapRecognizers(in: pdfView)
        if doubleTapRecognizer == nil {
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            recognizer.numberOfTapsRequired = 2
            recognizer.numberOfTouchesRequired = 1
            recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            pdfView.addGestureRecognizer(recognizer)
            doubleTapRecognizer = recognizer
        }
        doubleTapRecognizer?.isEnabled = isEnabled
        updateScaleRange(in: pdfView)
    }

    /// Keep a useful pinch range available after PDFKit recalculates its fit
    /// scale (for example after a page, document, or viewport change).
    func updateScaleRange(in pdfView: PDFView) {
        guard let page = pdfView.currentPage,
              let viewport = displayViewport(in: pdfView),
              let pageScales = scales(for: page, viewport: viewport.size),
              let range = Self.expandedScaleRange(
                minimum: pdfView.minScaleFactor,
                maximum: pdfView.scaleFactor,
                toInclude: pageScales
              ) else { return }
        if abs(pdfView.minScaleFactor - range.minimum) > 0.0001 {
            pdfView.minScaleFactor = range.minimum
        }
        if abs(pdfView.maxScaleFactor - range.maximum) > 0.0001 {
            pdfView.maxScaleFactor = range.maximum
        }
    }

    func stopObservingDoubleTapZoom() {
        settleTask?.cancel()
        settleTask = nil
        isPinchZoomInProgress = false
        isDoubleTapZoomInProgress = false
        scrollOffsetObservation = nil
        observedScrollView = nil
        if let host = doubleTapHost, let doubleTapRecognizer {
            host.removeGestureRecognizer(doubleTapRecognizer)
        }
        let states = nativeDoubleTapStates
        let keys = states.keyEnumerator().allObjects.compactMap { $0 as? UITapGestureRecognizer }
        for recognizer in keys {
            recognizer.isEnabled = states.object(forKey: recognizer)?.boolValue ?? recognizer.isEnabled
        }
        states.removeAllObjects()
        doubleTapRecognizer = nil
        doubleTapHost = nil
    }

    func scaleChanged() {
        guard !pinches.allObjects.contains(where: { $0.state == .began || $0.state == .changed }) else { return }
        if let doubleTapHost {
            updateScaleRange(in: doubleTapHost)
            recordZoomChangeIfNeeded(in: doubleTapHost)
        }
        schedule(delay: .milliseconds(80))
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // The custom recognizer observes the tap while PDFKit's page/scroll
        // recognizers still handle their own navigation and selection work.
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === doubleTapRecognizer else { return true }
        return Self.acceptsDoubleTapTouch(touch.type)
    }

    static func acceptsDoubleTapTouch(_ touchType: UITouch.TouchType) -> Bool {
        touchType == .direct
    }

    static func pageFitScales(pageSize: CGSize, viewportSize: CGSize) -> PageFitScales? {
        guard pageSize.width.isFinite, pageSize.width > 0,
              pageSize.height.isFinite, pageSize.height > 0,
              viewportSize.width.isFinite, viewportSize.width > 0,
              viewportSize.height.isFinite, viewportSize.height > 0 else { return nil }

        // Fit each actual page axis to the corresponding viewport axis. A
        // landscape page's short axis is its height; a portrait page's short
        // axis is its width. The caller supplies rotation-adjusted dimensions.
        let isPortrait = pageSize.height >= pageSize.width
        let short = isPortrait
            ? viewportSize.width / pageSize.width
            : viewportSize.height / pageSize.height
        let long = isPortrait
            ? viewportSize.height / pageSize.height
            : viewportSize.width / pageSize.width
        guard short.isFinite, short > 0, long.isFinite, long > 0 else { return nil }
        return PageFitScales(shortSide: short, longSide: long)
    }

    static func pageFitViewport(_ viewport: CGRect) -> CGRect? {
        guard viewport.origin.x.isFinite, viewport.origin.y.isFinite,
              viewport.width.isFinite, viewport.width > 0,
              viewport.height.isFinite, viewport.height > 0 else { return nil }

        // Preserve a small horizontal gutter so PDFKit rounding and tile
        // layout do not turn a width-fit into horizontal scrolling. Keep the
        // full vertical viewport so a height-fit fills the available height.
        let horizontalInset = viewport.width * 0.015
        let fittedViewport = viewport.insetBy(dx: horizontalInset, dy: 0)
        guard fittedViewport.width > 0, fittedViewport.height > 0 else { return nil }
        return fittedViewport
    }

    static func expandedScaleRange(
        minimum: CGFloat,
        maximum: CGFloat,
        toInclude scales: PageFitScales
    ) -> ScaleRange? {
        guard minimum.isFinite, minimum >= 0,
              maximum.isFinite, maximum > 0, maximum >= minimum,
              scales.shortSide.isFinite, scales.shortSide > 0,
              scales.longSide.isFinite, scales.longSide > 0 else { return nil }
        let fitMaximum = max(scales.shortSide, scales.longSide)
        let requestedPinchMaximum = fitMaximum >= preferredPinchMaximumScale / pinchMaximumScalePerFit
            ? preferredPinchMaximumScale
            : max(minimumPinchMaximumScale, fitMaximum * pinchMaximumScalePerFit)
        // Keep pinch zoom useful without letting tiny PDF page dimensions
        // produce an unbounded UIScrollView/PDFKit rendering scale. A fit
        // target itself is always included, even when it exceeds this
        // preferred ceiling.
        let pinchMaximum = max(fitMaximum, min(preferredPinchMaximumScale, requestedPinchMaximum))
        return ScaleRange(
            minimum: min(minimum, min(scales.shortSide, scales.longSide)),
            maximum: max(maximum, fitMaximum, pinchMaximum)
        )
    }

    static func targetScale(current: CGFloat, scales: PageFitScales) -> CGFloat {
        let lower = min(scales.shortSide, scales.longSide)
        let upper = max(scales.shortSide, scales.longSide)
        guard current.isFinite, current > 0 else { return lower }

        if approximatelyEqual(current, upper) { return lower }
        if approximatelyEqual(current, lower) { return upper }
        return current < lower ? lower : upper
    }

    private static func approximatelyEqual(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
        abs(lhs - rhs) <= max(0.001, max(abs(lhs), abs(rhs)) * fitScaleTolerance)
    }

    @objc private func pinchChanged(_ pinch: UIPinchGestureRecognizer) {
        guard let pdfView = doubleTapHost else { return }
        switch pinch.state {
        case .began, .changed:
            settleTask?.cancel()
            if pinch.state == .began {
                isPinchZoomInProgress = true
                lastZoomScaleBucket = Self.zoomScaleBucket(
                    scaleFactor: pdfView.scaleFactor,
                    fitScaleFactor: pdfView.scaleFactorForSizeToFit
                )
                recordZoom("started", in: pdfView)
#if DEBUG
                debugEventHandler("pdf.zoom.started")
#endif
            } else {
                recordZoomChangeIfNeeded(in: pdfView)
            }
        case .ended:
            finishPinchZoom(in: pdfView)
            schedule(delay: .zero)
        case .cancelled, .failed:
            finishPinchZoom(in: pdfView)
            schedule(delay: .zero)
        default: break
        }
    }

    @objc private func pagePanChanged(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began, .changed:
            // Scroll only moves the drawing viewport through the existing
            // page-coordinate drawing. It must not recalculate PencilKit zoom.
            updateVisibleRegion()
        case .ended, .cancelled:
            // Check whether a concurrent layout/scale change needs a zoom
            // update. Unchanged geometry is a no-op for zoom/contentSize.
            refresh()
        default:
            break
        }
    }

    private func suppressNativeDoubleTapRecognizers(in view: UIView) {
        guard !(view is JotPDFPageCanvasOverlay), !(view is PKCanvasView) else { return }
        for recognizer in view.gestureRecognizers ?? [] {
            guard let tap = recognizer as? UITapGestureRecognizer,
                tap.numberOfTapsRequired == 2,
                tap.numberOfTouchesRequired == 1,
                tap !== doubleTapRecognizer
            else { continue }
            if nativeDoubleTapStates.object(forKey: tap) == nil {
                nativeDoubleTapStates.setObject(NSNumber(value: tap.isEnabled), forKey: tap)
            }
            tap.isEnabled = false
        }
        for child in view.subviews { suppressNativeDoubleTapRecognizers(in: child) }
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .recognized,
              let pdfView = doubleTapHost,
              let page = pdfView.page(for: recognizer.location(in: pdfView), nearest: true),
              let viewport = displayViewport(in: pdfView),
              let pageScales = scales(for: page, viewport: viewport.size) else { return }

        let tapInPDFView = recognizer.location(in: pdfView)
        let scrollView = documentScrollView(in: pdfView)
        let target = Self.targetScale(current: pdfView.scaleFactor, scales: pageScales)
        let tapInPage = pdfView.convert(tapInPDFView, to: page)
        guard let scaleRange = Self.expandedScaleRange(
            minimum: pdfView.minScaleFactor,
            maximum: pdfView.maxScaleFactor,
            toInclude: pageScales
        ) else { return }
        guard abs(target - pdfView.scaleFactor) > 0.001 else { return }

        // PDFKit clamps scaleFactor to this range. Expand it before applying
        // either page-fit target so mixed-size and rotated pages remain valid.
        pdfView.autoScales = false
        pdfView.minScaleFactor = scaleRange.minimum
        pdfView.maxScaleFactor = scaleRange.maximum
        settleTask?.cancel()
        lastZoomScaleBucket = Self.zoomScaleBucket(
            scaleFactor: pdfView.scaleFactor,
            fitScaleFactor: pdfView.scaleFactorForSizeToFit
        )
        recordZoom("started", in: pdfView)
#if DEBUG
        debugEventHandler("pdf.zoom.started")
#endif
        isDoubleTapZoomInProgress = true
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            pdfView.autoScales = false
            pdfView.scaleFactor = target
        } completion: { [weak self] _ in
            // PDFKit updates documentView/contentSize/insets after scaleFactor
            // changes. Anchor against the final page transform, never the
            // stale scroll geometry from the animation block.
            pdfView.setNeedsLayout()
            pdfView.layoutIfNeeded()
            pdfView.documentView?.setNeedsLayout()
            pdfView.documentView?.layoutIfNeeded()
            scrollView?.setNeedsLayout()
            scrollView?.layoutIfNeeded()
            if let scrollView {
                self?.alignPageAfterZoom(
                    page: page,
                    pagePoint: tapInPage,
                    tapPoint: tapInPDFView,
                    viewport: viewport,
                    pdfView: pdfView,
                    scrollView: scrollView
                )
            }
            self?.recordZoom("completed", in: pdfView, sampleMemory: true)
#if DEBUG
            self?.debugEventHandler("pdf.zoom.completed")
#endif
            self?.isDoubleTapZoomInProgress = false
            self?.lastZoomScaleBucket = nil
            self?.schedule(delay: .milliseconds(40))
        }
    }

    private func recordZoomChangeIfNeeded(in pdfView: PDFView) {
        let bucket = Self.zoomScaleBucket(
            scaleFactor: pdfView.scaleFactor,
            fitScaleFactor: pdfView.scaleFactorForSizeToFit
        )
        guard bucket != lastZoomScaleBucket else { return }
        lastZoomScaleBucket = bucket
        recordZoom("changed", in: pdfView, sampleMemory: true)
#if DEBUG
        debugEventHandler("pdf.zoom.changed")
#endif
    }

    private func finishPinchZoom(in pdfView: PDFView) {
        guard isPinchZoomInProgress else { return }
        recordZoom("completed", in: pdfView, sampleMemory: true)
#if DEBUG
        debugEventHandler("pdf.zoom.completed")
#endif
        isPinchZoomInProgress = false
        lastZoomScaleBucket = nil
    }

    private func recordZoom(_ event: String, in pdfView: PDFView, sampleMemory: Bool = false) {
        guard let page = pdfView.currentPage,
              let document = pdfView.document else { return }
        let cropBox = page.bounds(for: .cropBox)
        let displayedPageSize = PDFAnnotationConverter.displaySize(for: cropBox, rotation: page.rotation)
        let viewport = displayViewport(in: pdfView)?.size ?? pdfView.bounds.size
        let details: [String: Any] = [
            "pageIndex": document.index(for: page),
            "pdfScaleFactor": pdfView.scaleFactor,
            "fitScaleFactor": pdfView.scaleFactorForSizeToFit,
            "relativeZoom": pdfView.scaleFactor / max(pdfView.scaleFactorForSizeToFit, 0.01),
            "pageDimensions": [displayedPageSize.width, displayedPageSize.height],
            "cropBox": [cropBox.minX, cropBox.minY, cropBox.width, cropBox.height],
            "pageRotation": page.rotation,
            "viewport": [viewport.width, viewport.height]
        ]
        JottreDiagnostics.shared.updateCanvasMemoryContext(details)
        JottreDiagnostics.shared.record("zoom.\(event)", details: details)
        if sampleMemory {
            JottreDiagnostics.shared.sampleMemoryNow(for: "canvas.memorySample", details: details)
        }
    }

    private static func zoomScaleBucket(scaleFactor: CGFloat, fitScaleFactor: CGFloat) -> Int {
        let relativeZoom = scaleFactor / max(fitScaleFactor, 0.01)
        return Int(floor(log2(max(relativeZoom, 0.01))))
    }

    private func alignPageAfterZoom(
        page: PDFPage,
        pagePoint: CGPoint,
        tapPoint: CGPoint,
        viewport: CGRect,
        pdfView: PDFView,
        scrollView: UIScrollView
    ) {
        let pageRect = pdfView.convert(page.bounds(for: .cropBox), from: page)
        let pointInPDFView = pdfView.convert(pagePoint, from: page)
        let pointInScrollView = pdfView.convert(pointInPDFView, to: scrollView)

        // PDFKit centers axes whose content is smaller than the viewport. Keep
        // that native policy; only adjust axes that actually scroll.
        let visibleScrollRect = scrollView.bounds.inset(by: scrollView.adjustedContentInset)
        let scrollsHorizontally = pageRect.width > viewport.width + 0.5
            && scrollView.contentSize.width > visibleScrollRect.width + 0.5
        let scrollsVertically = pageRect.height > viewport.height + 0.5
            && scrollView.contentSize.height > visibleScrollRect.height + 0.5
        guard scrollsHorizontally || scrollsVertically else { return }

        let targetInPDFView = CGPoint(
            x: scrollsHorizontally ? tapPoint.x : pageRect.midX,
            y: scrollsVertically ? tapPoint.y : pageRect.midY
        )
        let targetInScrollView = pdfView.convert(targetInPDFView, to: scrollView)
        let delta = CGPoint(
            x: scrollsHorizontally ? pointInScrollView.x - targetInScrollView.x : 0,
            y: scrollsVertically ? pointInScrollView.y - targetInScrollView.y : 0
        )
        let inset = scrollView.adjustedContentInset
        let minimumOffset = CGPoint(x: -inset.left, y: -inset.top)
        let maximumOffset = CGPoint(
            x: max(minimumOffset.x, scrollView.contentSize.width - scrollView.bounds.width + inset.right),
            y: max(minimumOffset.y, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
        )
        let desiredOffset = CGPoint(
            x: min(max(scrollView.contentOffset.x + delta.x, minimumOffset.x), maximumOffset.x),
            y: min(max(scrollView.contentOffset.y + delta.y, minimumOffset.y), maximumOffset.y)
        )
        if abs(desiredOffset.x - scrollView.contentOffset.x) > 0.5
            || abs(desiredOffset.y - scrollView.contentOffset.y) > 0.5
        {
            scrollView.setContentOffset(desiredOffset, animated: false)
            pdfView.layoutIfNeeded()
            scrollView.layoutIfNeeded()
        }
    }

    private func displayViewport(in pdfView: PDFView) -> CGRect? {
        let visibleRect = pdfView.bounds.inset(by: pdfView.safeAreaInsets)
        return Self.pageFitViewport(visibleRect)
    }

    private func scales(for page: PDFPage, viewport: CGSize) -> PageFitScales? {
        let cropBounds = page.bounds(for: .cropBox)
        let displayedSize = PDFAnnotationConverter.displaySize(for: cropBounds, rotation: page.rotation)
        return Self.pageFitScales(pageSize: displayedSize, viewportSize: viewport)
    }

    private func documentScrollView(in pdfView: PDFView) -> UIScrollView? {
        guard let documentView = pdfView.documentView else { return nil }
        var ancestor = documentView.superview
        while let view = ancestor {
            if let scrollView = view as? UIScrollView { return scrollView }
            ancestor = view.superview
        }
        return nil
    }

    private func schedule(delay: Duration) {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            refresh()
#if DEBUG
            debugEventHandler("pdf.geometry.stable")
#endif
            settleTask = nil
            didSettleGeometry?()
        }
    }
}
