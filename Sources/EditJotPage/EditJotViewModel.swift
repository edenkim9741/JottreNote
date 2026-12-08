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

import CoreGraphics
@preconcurrency import PencilKit
import PDFKit

@MainActor
final class EditJotViewModel {

    private static let maximumPageCount = 10_000

    struct Drawing: Sendable {
        let value: PKDrawing
        let width: CGFloat
        let strokePageIndices: [Int]

        init(value: PKDrawing, width: CGFloat, strokePageIndices: [Int] = []) {
            self.value = value
            self.width = width
            self.strokePageIndices = strokePageIndices
        }
    }

    struct ScribbleEraseEvent: Sendable {
        let previousDrawing: Drawing
        let scribbleDrawing: Drawing
        let result: Drawing
        let pageIndex: Int
    }

    enum Background: Sendable {
        case ruled(extraPages: Int)
        case pdf(data: Data, extraPages: Int, insertedPageSlots: [Int])
    }

    private(set) lazy var menuConfigurations = menuConfigurationFactory.make(
        onShare: { [weak self] (format: ShareFormat, configurePopoverAnchor: PopoverAnchor?) in
            Task { @MainActor [weak self] in
                guard let self, await self.flushPendingChanges() else { return }
                self.coordinator?.showShareJot(
                    jotFileInfo: self.jotFileInfo,
                    format: format,
                    configurePopoverAnchor: configurePopoverAnchor
                )
            }
        },
        onShowInFiles: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, await self.flushPendingChanges() else { return }
                self.coordinator?.showInFiles(jotFileInfo: self.jotFileInfo)
            }
        },
        onAddPage: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let index = self.visiblePageProvider?()
                self.addPage(afterPageIndex: index)
            }
        },
        onDeletePage: { [weak self] in Task { @MainActor [weak self] in self?.promptDeletePage() } },
        onManagePageTrash: { [weak self] in
            Task { @MainActor [weak self] in self?.onPresentPageTrash?() }
        }
    )

    // When the UI presents the menu we set this to allow insertion after the
    // currently visible page. The controller should set this before accessing
    // `menuConfigurations`.
    var visiblePageProvider: (() -> Int?)?
    var onPresentPageTrash: (() -> Void)?

    var title: String { jotFileInfo.name }

    let drawing: AsyncStream<Drawing>
    private let drawingContinuation: AsyncStream<Drawing>.Continuation

    var onScribbleErase: ((ScribbleEraseEvent) -> Void)?

    let background: AsyncStream<Background>
    private let backgroundContinuation: AsyncStream<Background>.Continuation

    let isEditing: AsyncStream<Bool?>
    private let isEditingContinuation: AsyncStream<Bool?>.Continuation

    let showsBackButton: AsyncStream<Bool>
    private let showsBackButtonContinuation: AsyncStream<Bool>.Continuation

    let loadingProgress: AsyncStream<Double?>
    private let loadingProgressContinuation: AsyncStream<Double?>.Continuation

    private var loadingTask: Task<Void, Never>?
    let activity = JotEditorActivityCoordinator()
    var onPersistenceActivityChanged: (() -> Void)?
    var onFlushCanvas: (() -> Void)?
    private var idleSaveTask: Task<Void, Never>?
    private var idleSaveDeadline: ContinuousClock.Instant?
    private var automaticPersistenceEnabled = true
    private var latestEditRevision: UInt64 = 0
    private var lastSuccessfulLocalRevision: UInt64 = 0
    private var lastPreparedSyncRevision: UInt64 = 0
    private var dirtySince: ContinuousClock.Instant?
    private var retryAfter: ContinuousClock.Instant?
    private var isPersistenceReady = false
    private var isDirty: Bool { latestEditRevision > lastSuccessfulLocalRevision }
    private var persistenceRequests = 0
    var isPersisting: Bool { persistenceRequests > 0 }
    private let persistenceWriter: EditJotPersistenceWriter
    private var pdfBaselineGeneration: UInt64 = 0
    private var savedPDFBaseline: Data?

    var currentPdfData: Data?
    private var currentZoteroItemKey: String?
    private var currentZoteroFileName: String?
    var currentExtraPages: Int = 0
    var currentPdfInsertedPageSlots: [Int] = []
    private var pendingPageDrawing: JotEditorDrawingState?
    private var storedDrawing = PKDrawing()
    private var storedPreviousDrawing = PKDrawing()
    private var storedPageIndices: [Int] = []
    var currentDrawing: PKDrawing {
        get { materializePageDrawing(); return storedDrawing }
        set { materializePageDrawing(); storedDrawing = newValue }
    }
    var previousDrawing: PKDrawing {
        get { materializePageDrawing(); return storedPreviousDrawing }
        set { materializePageDrawing(); storedPreviousDrawing = newValue }
    }
    var currentWidth: CGFloat = Jot.defaultWidth
    // These are always aligned with the materialized Drawing.
    var currentStrokePageIndices: [Int] {
        get { materializePageDrawing(); return storedPageIndices }
        set { materializePageDrawing(); storedPageIndices = newValue }
    }
    private var dirtyPages: [Int: UInt64] = [:]
    var dirtyPageIndices: Set<Int> { Set(dirtyPages.keys) }
    private(set) var trashedPages: [TrashedPage] = []
    private var cachedPDFPageAspectRatio: CGFloat?
    private var cachedPDFPageCount: Int?

    let jotFileInfo: JotFile.Info
    let repository: EditJotRepositoryProtocol
    private weak var coordinator: EditJotCoordinatorProtocol?
    private let menuConfigurationFactory: JotMenuConfigurationFactory
    let zoteroDocumentSyncService: ZoteroDocumentSyncService
    let logger: LoggerProtocol

    init(
        jotFileInfo: JotFile.Info,
        repository: EditJotRepositoryProtocol,
        coordinator: EditJotCoordinatorProtocol,
        menuConfigurationFactory: JotMenuConfigurationFactory,
        zoteroDocumentSyncService: ZoteroDocumentSyncService,
        logger: LoggerProtocol
    ) {
        self.jotFileInfo = jotFileInfo
        self.coordinator = coordinator
        self.repository = repository
        self.menuConfigurationFactory = menuConfigurationFactory
        self.zoteroDocumentSyncService = zoteroDocumentSyncService
        self.logger = logger
        persistenceWriter = EditJotPersistenceWriter(
            jotFileInfo: jotFileInfo,
            repository: repository,
            logger: logger
        )
        (isEditing, isEditingContinuation) = AsyncStream.makeStream(
            of: Bool?.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        (drawing, drawingContinuation) = AsyncStream.makeStream(
            of: Drawing.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        (background, backgroundContinuation) = AsyncStream.makeStream(
            of: Background.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        (showsBackButton, showsBackButtonContinuation) = AsyncStream.makeStream(
            of: Bool.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        (loadingProgress, loadingProgressContinuation) = AsyncStream.makeStream(
            of: Double?.self,
            bufferingPolicy: .bufferingNewest(1)
        )

        #if targetEnvironment(macCatalyst)
        isEditingContinuation.yield(nil)
        #else
        isEditingContinuation.yield(true)
        #endif

    }

    func didLoad() {
        showsBackButtonContinuation.yield(coordinator?.canGoBack() ?? false)

        if let jotFileVersions = repository.getConflictingVersions(jotFileInfo: jotFileInfo) {
            coordinator?.showJotConflictPage(
                jotFileInfo: jotFileInfo,
                jotFileVersions: jotFileVersions
            ) { [weak self] (result: JotConflictResult) in
                Task { @MainActor in
                    switch result {
                    case .keepAll: self?.coordinator?.goBack()
                    case let .keep(jotFileInfo): self?.coordinator?.openJot(jotFileInfo: jotFileInfo)
                    }
                }
            }
        } else {
            loadingProgressContinuation.yield(0.0)
            loadingTask?.cancel()
            let progressContinuation = loadingProgressContinuation
            loadingTask = Task { [weak self, repository, jotFileInfo, logger] in
                do {
                    let content = try await repository.readContent(
                        jotFileInfo: jotFileInfo,
                        onProgress: { progressContinuation.yield($0) }
                    )
                    try Task.checkCancellation()
                    guard let self else {
                        return
                    }
                    if let key = content.zoteroItemKey {
                        let gate = ZoteroEditingSessionGate.shared
                        await gate.beginEditing(key: key, sessionID: jotFileInfo.url.standardizedFileURL.path)
                        guard !Task.isCancelled else {
                            _ = await gate.endEditing(sessionID: jotFileInfo.url.standardizedFileURL.path)
                            return
                        }
                    }
                    applyLoadedContent(content)
                    progressContinuation.yield(1.0)
                    do {
                        try await Task.sleep(for: .milliseconds(350))
                    } catch {
                        return
                    }
                    progressContinuation.yield(nil)
                } catch {
                    guard !(error is CancellationError) else { return }
                    progressContinuation.yield(nil)
                    JottreDiagnostics.shared.record("pdf.load.failed", details: [
                        "errorType": String(reflecting: type(of: error))
                    ])
                    logger.error("Failed to read drawing: \(error)")
                }
            }
        }
    }

    func didTapToggleEditingButton(isEditing: Bool) {
        isEditingContinuation.yield(!isEditing)
    }

    func materializePageDrawing() {
        guard let state = pendingPageDrawing else { return }
        pendingPageDrawing = nil
        storedDrawing = state.committedDrawing
        storedPreviousDrawing = storedDrawing
        storedPageIndices = state.committedStrokePageIndices
    }

    func didChangePageDrawing(_ state: JotEditorDrawingState, pageIndex: Int) {
        guard isPersistenceReady else { return }
        pendingPageDrawing = state
        schedulePersistence(changedPages: [pageIndex])
    }

    func didChangeDrawing(
        _ drawing: PKDrawing,
        strokePageIndices: [Int]? = nil,
        detectsScribbleErase: Bool = true,
        changedPageIndices: Set<Int> = [],
        scribbleAddedStrokes: [PKStroke]? = nil
    ) {
        guard isPersistenceReady else { return }
        let prev = previousDrawing
        let priorIndices = currentStrokePageIndices
        let changed = changedPageIndices.isEmpty ? changedPages(
            from: prev, oldPageIndices: priorIndices, to: drawing, newPageIndices: strokePageIndices ?? []
        ) : changedPageIndices
        guard !changed.isEmpty else { return }
        previousDrawing = drawing

        if detectsScribbleErase,
            let result = ScribbleEraseProcessor.process(
                newDrawing: drawing, previousDrawing: prev, addedStrokes: scribbleAddedStrokes
            )
        {
            let processed = result.processedDrawing
            previousDrawing = processed
            currentDrawing = processed
            currentStrokePageIndices = self.strokePageIndices(
                after: result,
                previousDrawing: prev,
                addedPage: scribbleAddedStrokes != nil ? changedPageIndices.first : nil
            )
            let scribblePageIndices: [Int]
            if let strokePageIndices, strokePageIndices.count == drawing.strokes.count {
                scribblePageIndices = normalizedStrokePageIndices(strokePageIndices, for: drawing)
            } else {
                var indices = normalizedStrokePageIndices(priorIndices, for: prev)
                indices.append(contentsOf: drawing.strokes.dropFirst(prev.strokes.count).map(pageIndex(for:)))
                scribblePageIndices = indices
            }
            let scribblePageIndex: Int
            if let page = changedPageIndices.first, scribbleAddedStrokes != nil {
                scribblePageIndex = page
            } else if scribblePageIndices.count > prev.strokes.count {
                scribblePageIndex = scribblePageIndices[prev.strokes.count]
            } else {
                scribblePageIndex = changedPageIndices.sorted().first
                    ?? (currentStrokePageIndices.last ?? 0)
            }
            #if DEBUG
            print(
                "[InkUndo] Scribble recognized page=\(scribblePageIndex) " +
                "before=\(prev.strokes.count) scribble=\(drawing.strokes.count) " +
                "afterErase=\(processed.strokes.count)"
            )
            EditorInteractionFixture.didRecognizeScribble()
            #endif
            let affectedPages = changed.union(changedPages(
                from: prev, oldPageIndices: priorIndices, to: processed, newPageIndices: currentStrokePageIndices
            ))
            schedulePersistence(changedPages: affectedPages)
            onScribbleErase?(
                ScribbleEraseEvent(
                    previousDrawing: Drawing(
                        value: prev,
                        width: currentWidth,
                        strokePageIndices: normalizedStrokePageIndices(priorIndices, for: prev)
                    ),
                    scribbleDrawing: Drawing(
                        value: drawing,
                        width: currentWidth,
                        strokePageIndices: scribblePageIndices
                    ),
                    result: Drawing(
                        value: processed,
                        width: currentWidth,
                        strokePageIndices: currentStrokePageIndices
                    ),
                    pageIndex: scribblePageIndex
                )
            )
            return
        }

        currentDrawing = drawing

        if let strokePageIndices, strokePageIndices.count == drawing.strokes.count {
            currentStrokePageIndices = normalizedStrokePageIndices(strokePageIndices, for: drawing)
        } else if drawing.strokes.count != currentStrokePageIndices.count {
            if drawing.strokes.count > currentStrokePageIndices.count {
                for idx in currentStrokePageIndices.count..<drawing.strokes.count {
                    currentStrokePageIndices.append(pageIndex(for: drawing.strokes[idx]))
                }
            } else {
                currentStrokePageIndices = normalizedStrokePageIndices([], for: drawing)
            }
        }

        schedulePersistence(changedPages: changed)
    }

    func didTapBackButton() {
        Task { @MainActor [weak self] in
            guard let self, await self.flushPendingChanges() else { return }
            if let jotFileVersions = self.repository.getConflictingVersions(
                jotFileInfo: self.jotFileInfo
            ) {
                self.coordinator?.showJotConflictPage(
                    jotFileInfo: self.jotFileInfo,
                    jotFileVersions: jotFileVersions
                ) { [weak self] (_: JotConflictResult) in
                    Task { @MainActor in self?.coordinator?.goBack() }
                }
            } else {
                self.coordinator?.goBack()
            }
        }
    }

    func prepareForUndoRedo(expectedDrawing: PKDrawing) {
        previousDrawing = expectedDrawing
    }

    func didDisappear() async {
        // A quick back/background event can arrive before an asynchronous read
        // completes. Never replace an existing note with the VM's empty defaults.
        guard isPersistenceReady else {
            loadingTask?.cancel()
            await finishZoteroEditingSession(upload: false, requestSynchronization: true)
            return
        }
        let didPersist = await flushPendingChanges(presentsError: false)
        await finishZoteroEditingSession(upload: didPersist, requestSynchronization: didPersist)
    }

    /// Backgrounding saves locally but keeps the remote attachment untouched
    /// while the editor session remains open.
    func didEnterBackground() async {
        _ = await flushPendingChanges(presentsError: false)
    }

    func applicationWillTerminate() async {
        loadingTask?.cancel()
        let didPersist = isPersistenceReady
            ? await flushPendingChanges(presentsError: false)
            : false
        await finishZoteroEditingSession(upload: didPersist, requestSynchronization: false)
    }

    private func finishZoteroEditingSession(upload: Bool, requestSynchronization: Bool) async {
        let sessionID = jotFileInfo.url.standardizedFileURL.path
        if upload, let key = currentZoteroItemKey {
            _ = await zoteroDocumentSyncService.uploadCachedAttachment(
                key: key,
                fallbackModificationDate: jotFileInfo.modificationDate,
                allowingActiveEdit: true
            )
        }
        let endedSession = await ZoteroEditingSessionGate.shared.endEditing(sessionID: sessionID)
        guard let key = endedSession.key, endedSession.shouldSynchronize, requestSynchronization else { return }
        NotificationCenter.default.post(name: .zoteroEditorDidEnd, object: key)
    }

    deinit {
        loadingTask?.cancel()
        isEditingContinuation.finish()
        drawingContinuation.finish()
        backgroundContinuation.finish()
        showsBackButtonContinuation.finish()
        loadingProgressContinuation.finish()
    }
}

// MARK: - Page Management

extension EditJotViewModel {

    func importPDF(data: Data) {
        guard isPersistenceReady else { return }
        onFlushCanvas?()
        currentPdfData = data
        cacheCurrentPDFMetadata()
        guard cachedPDFPageCount != nil else {
            currentPdfData = nil
            cacheCurrentPDFMetadata()
            coordinator?.showInfoAlert(
                title: L10n.EditJot.PDF.Error.importFailed,
                message: ""
            )
            return
        }

        let basePages = basePageCount()
        currentPdfInsertedPageSlots =
            currentExtraPages > 0
            ? Array(basePages..<(basePages + currentExtraPages))
            : []
        yieldBackground()

        persistCurrentContent(structureChanged: true)
    }

    func addPage() { addPage(afterPageIndex: nil) }

    func addPage(afterPageIndex: Int?) {
        guard isPersistenceReady else { return }
        onFlushCanvas?()
        let pageHeight = normalizedPageHeight()
        let pageStride = pageHeight + JotPageLayout.pageSpacing
        let totalPages = logicalPageCount()
        guard totalPages < Self.maximumPageCount else { return }

        let insertIndex = insertionIndex(after: afterPageIndex, totalPages: totalPages)
        do {
            let fallbackPageSize = CGSize(width: currentWidth, height: pageHeight)
            let materialized = try materializedCurrentPDF(pageSize: fallbackPageSize)
            let matchingPageIndex = min(max(0, insertIndex > 0 ? insertIndex - 1 : 0), totalPages - 1)
            let pageSize: CGSize
            if currentPdfData != nil {
                pageSize = try HybridPDFManager.displayedMediaBoxSize(
                    in: materialized,
                    pageIndex: matchingPageIndex
                )
            } else {
                pageSize = fallbackPageSize
            }
            let blankPage = try JotHybridPDFBuilder.makeRuledPDF(pageSize: pageSize, pageCount: 1)
            currentPdfData = try HybridPDFManager.insertingPage(blankPage, into: materialized, at: insertIndex)
            currentPdfInsertedPageSlots = []
            currentExtraPages = 0
            cacheCurrentPDFMetadata()
        } catch {
            coordinator?.showInfoAlert(
                title: String(localized: "editJot.pages.insertFailed"),
                message: error.localizedDescription
            )
            return
        }

        let mutation = drawingByInsertingPage(at: insertIndex, pageStride: pageStride)
        currentDrawing = mutation.drawing
        previousDrawing = mutation.drawing
        currentStrokePageIndices = mutation.indices

        if mutation.didMoveStrokes {
            drawingContinuation.yield(
                Drawing(
                    value: mutation.drawing,
                    width: currentWidth,
                    strokePageIndices: mutation.indices
                )
            )
        }

        yieldBackground()
        persistCurrentContent(structureChanged: true)
    }

    func promptDeletePage() {
        guard isPersistenceReady else { return }
        guard logicalPageCount() > 1 else {
            coordinator?.showInfoAlert(
                title: String(localized: "editJot.pages.keepOnePage"),
                message: ""
            )
            return
        }
        coordinator?.showConfirmAlert(
            title: String(localized: "editJot.pages.moveToTrash"),
            message: String(localized: "editJot.pages.moveToTrashConfirmation"),
            confirmTitle: L10n.Action.delete,
            isDestructive: true
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let visible = self.visiblePageProvider?()
                self.deleteExtraPage(at: visible)
            }
        }
    }

    func deleteLastExtraPage() {
        deleteExtraPage(at: nil)
    }

    /// Remove all ink strokes that were recorded as belonging to the given
    /// logical page. This uses the persisted `currentStrokePageIndices` mapping
    /// so it will remove exactly the ink objects that were created on that
    /// page regardless of their current render position.
    func deleteInkObjects(onPage page: Int) {
        guard isPersistenceReady else { return }
        onFlushCanvas?()
        let strokes = currentDrawing.strokes
        guard !strokes.isEmpty else { return }

        var newStrokes: [PKStroke] = []
        var newIndices: [Int] = []
        newStrokes.reserveCapacity(strokes.count)
        newIndices.reserveCapacity(strokes.count)
        for (idx, stroke) in strokes.enumerated() {
            let pageIndex = resolvedPageIndex(for: stroke, at: idx)
            guard pageIndex != page else { continue }
            newStrokes.append(stroke)
            newIndices.append(pageIndex)
        }

        guard newStrokes.count != strokes.count else { return }
        let newDrawing = PKDrawing(strokes: newStrokes)
        currentDrawing = newDrawing
        previousDrawing = newDrawing
        currentStrokePageIndices = newIndices
        drawingContinuation.yield(
            Drawing(
                value: newDrawing,
                width: currentWidth,
                strokePageIndices: newIndices
            )
        )
        persistCurrentContent(changedPages: [page])
    }

    func deleteInkObjectsForVisiblePage() {
        guard let visible = visiblePageProvider?() else { return }
        deleteInkObjects(onPage: visible)
    }

    func deleteExtraPage(at index: Int?) {
        guard isPersistenceReady else { return }
        onFlushCanvas?()
        let totalPages = logicalPageCount()
        guard totalPages > 1 else { return }

        let pageHeight = normalizedPageHeight()
        let pageStride = pageHeight + JotPageLayout.pageSpacing
        let deleteIndex = index.map { min(max(0, $0), totalPages - 1) } ?? (totalPages - 1)
        let fullPDF: Data
        let pagePDFData: Data
        let reducedPDF: Data
        do {
            let pageSize = CGSize(width: currentWidth, height: pageHeight)
            fullPDF = try materializedCurrentPDF(pageSize: pageSize)
            pagePDFData = try HybridPDFManager.pageData(deleteIndex, in: fullPDF)
            reducedPDF = try HybridPDFManager.removingPage(deleteIndex, from: fullPDF)
        } catch {
            coordinator?.showInfoAlert(
                title: String(localized: "editJot.pages.deleteFailed"),
                message: error.localizedDescription
            )
            return
        }

        let mutation = drawingByDeletingPage(at: deleteIndex, pageStride: pageStride)
        let localTrashDrawing = PKDrawing(strokes: mutation.removedStrokes.map {
            translated($0, byY: -CGFloat(deleteIndex) * pageStride)
        })
        trashedPages.append(
            TrashedPage(
                originalIndex: deleteIndex,
                pdfPageData: pagePDFData,
                drawingData: localTrashDrawing.dataRepresentation()
            )
        )
        currentPdfData = reducedPDF
        currentPdfInsertedPageSlots = []
        currentExtraPages = 0
        cacheCurrentPDFMetadata()
        currentDrawing = mutation.drawing
        previousDrawing = mutation.drawing
        currentStrokePageIndices = mutation.indices
        drawingContinuation.yield(
            Drawing(
                value: mutation.drawing,
                width: currentWidth,
                strokePageIndices: mutation.indices
            )
        )
        yieldBackground()
        persistCurrentContent(structureChanged: true)
    }

    @discardableResult
    func restoreTrashedPage(id: UUID) -> Bool {
        guard isPersistenceReady,
              let trashedPage = trashedPages.first(where: { $0.id == id }) else { return false }
        onFlushCanvas?()
        let pageHeight = normalizedPageHeight()
        let pageStride = pageHeight + JotPageLayout.pageSpacing
        let pageSize = CGSize(width: currentWidth, height: pageHeight)
        let currentPageCount = logicalPageCount()
        let insertionIndex = min(max(0, trashedPage.originalIndex), currentPageCount)
        do {
            let materialized = try materializedCurrentPDF(pageSize: pageSize)
            currentPdfData = try HybridPDFManager.insertingPage(
                trashedPage.pdfPageData,
                into: materialized,
                at: insertionIndex
            )
            let pageDrawing = try PKDrawing(data: trashedPage.drawingData)
            let insertion = drawingByInsertingPage(at: insertionIndex, pageStride: pageStride)
            let restoredStrokes = pageDrawing.strokes.map {
                translated($0, byY: CGFloat(insertionIndex) * pageStride)
            }
            currentDrawing = PKDrawing(strokes: insertion.drawing.strokes + restoredStrokes)
            previousDrawing = currentDrawing
            currentStrokePageIndices = insertion.indices + Array(repeating: insertionIndex, count: restoredStrokes.count)
            currentPdfInsertedPageSlots = []
            currentExtraPages = 0
            trashedPages.removeAll { $0.id == id }
            cacheCurrentPDFMetadata()
            drawingContinuation.yield(
                Drawing(value: currentDrawing, width: currentWidth, strokePageIndices: currentStrokePageIndices)
            )
            yieldBackground()
            persistCurrentContent(structureChanged: true)
            return true
        } catch {
            coordinator?.showInfoAlert(
                title: String(localized: "editJot.pages.restoreFailed"),
                message: error.localizedDescription
            )
            return false
        }
    }

    private func logicalPageCount() -> Int {
        if currentPdfData != nil { return basePageCount() + currentPdfInsertedPageSlots.count }
        return max(1, 1 + currentExtraPages)
    }

    private func materializedCurrentPDF(pageSize: CGSize) throws -> Data {
        try HybridPDFManager.materializePages(
            pdfData: currentPdfData,
            insertedPageSlots: currentPdfInsertedPageSlots,
            blankPageCount: currentPdfData == nil ? currentExtraPages : 0,
            pageSize: pageSize
        )
    }

    private func translated(_ stroke: PKStroke, byY offset: CGFloat) -> PKStroke {
        let transform = stroke.transform.translatedBy(x: 0, y: offset)
        return PKStroke(ink: stroke.ink, path: stroke.path, transform: transform, mask: stroke.mask)
    }
}

// MARK: - Private Helpers

extension EditJotViewModel {

    fileprivate struct PageDeletionMutation {
        let drawing: PKDrawing
        let indices: [Int]
        let removedStrokes: [PKStroke]
    }

    fileprivate func applyLoadedContent(_ content: JotContent) {
        currentZoteroItemKey = content.zoteroItemKey
        currentZoteroFileName = content.zoteroFileName
        currentWidth =
            content.width.isFinite && content.width > 0
            ? content.width
            : Jot.defaultWidth
        currentPdfData = content.pdfData
        trashedPages = content.trashedPages
        cachedPDFPageAspectRatio = content.pdfMetadata?.pageAspectRatio
        cachedPDFPageCount = content.pdfMetadata.map {
            min($0.pageCount, Self.maximumPageCount)
        }

        if currentPdfData != nil {
            let basePages = basePageCount()
            if content.pdfInsertedPageSlots.isEmpty, content.extraPages > 0 {
                let count = min(
                    content.extraPages,
                    max(0, Self.maximumPageCount - basePages)
                )
                currentPdfInsertedPageSlots = Array(basePages..<(basePages + count))
            } else {
                currentPdfInsertedPageSlots = normalizedPDFInsertedPageSlots(
                    content.pdfInsertedPageSlots,
                    basePageCount: basePages
                )
            }
            currentExtraPages = currentPdfInsertedPageSlots.count
        } else {
            currentPdfInsertedPageSlots = []
            currentExtraPages = min(content.extraPages, Self.maximumPageCount - 1)
        }

        let loadedIndices = normalizedStrokePageIndices(
            content.strokePageIndices,
            for: content.drawing
        )
        let layers = JotDrawingLayerPartition(
            drawing: content.drawing,
            strokePageIndices: loadedIndices
        )
        let layeredDrawing = layers.combined
        currentDrawing = layeredDrawing
        previousDrawing = layeredDrawing
        currentStrokePageIndices = layers.combinedPageIndices
        dirtyPages.removeAll()
        lastSuccessfulLocalRevision = latestEditRevision
        dirtySince = nil
        invalidatePDFBaseline()
        isPersistenceReady = true
        drawingContinuation.yield(
            Drawing(
                value: layeredDrawing,
                width: currentWidth,
                strokePageIndices: currentStrokePageIndices
            )
        )
        yieldBackground()
    }

    /// Returns the page height in the same rotation-aware coordinate system used
    /// by `PDFLoadService`, so page operations and the visible PDF stay aligned.
    /// The aspect ratio is cached when `currentPdfData` changes; this method is
    /// called after every newly committed ink stroke and must stay allocation-free.
    fileprivate func normalizedPageHeight() -> CGFloat {
        let aspectRatio = cachedPDFPageAspectRatio ?? (4.0 / 3.0)
        let width = currentWidth.isFinite && currentWidth > 0 ? currentWidth : Jot.defaultWidth
        let height = width * aspectRatio
        return height.isFinite && height > 0 ? height : width * (4.0 / 3.0)
    }

    /// Page boxes do not depend on PDF painting or transparency masks. Read
    /// their geometry directly once instead of constructing the sanitized,
    /// render-ready document for every PencilKit stroke.
    fileprivate func cacheCurrentPDFMetadata() {
        guard let data = currentPdfData else {
            cachedPDFPageAspectRatio = nil
            cachedPDFPageCount = nil
            return
        }

        guard let metadata = JotPDFMetadata(pdfData: data) else {
            cachedPDFPageAspectRatio = 4.0 / 3.0
            cachedPDFPageCount = nil
            return
        }
        cachedPDFPageAspectRatio = metadata.pageAspectRatio
        cachedPDFPageCount = min(metadata.pageCount, Self.maximumPageCount)
    }

    fileprivate func basePageCount() -> Int {
        currentPdfData == nil ? 1 : max(1, cachedPDFPageCount ?? 1)
    }

    fileprivate func normalizedPDFInsertedPageSlots(
        _ slots: [Int],
        basePageCount: Int
    ) -> [Int] {
        var result = Array(Set(slots.lazy.filter { $0 >= 0 })).sorted()
        result = Array(result.prefix(max(0, Self.maximumPageCount - basePageCount)))

        // A high invalid slot can make another high slot appear valid through
        // the count it contributes. Re-filter until the logical page count is
        // stable; malformed persisted arrays are expected to be very small.
        while true {
            let upperBound = basePageCount + result.count
            let filtered = result.filter { $0 < upperBound }
            guard filtered.count != result.count else { return result }
            result = filtered
        }
    }

    fileprivate func normalizedStrokePageIndices(
        _ indices: [Int],
        for drawing: PKDrawing
    ) -> [Int] {
        drawing.strokes.enumerated().map { index, stroke in
            guard index < indices.count,
                indices[index] >= 0,
                indices[index] < Self.maximumPageCount
            else {
                return pageIndex(for: stroke)
            }
            return indices[index]
        }
    }

    fileprivate func strokePageIndices(
        after result: ScribbleEraseProcessor.Result,
        previousDrawing: PKDrawing,
        addedPage: Int? = nil
    ) -> [Int] {
        let previousIndices = normalizedStrokePageIndices(
            currentStrokePageIndices,
            for: previousDrawing
        )
        var resultIndices: [Int] = []
        resultIndices.reserveCapacity(result.processedDrawing.strokes.count)
        for index in result.retainedPreviousStrokeIndices where index < previousIndices.count {
            resultIndices.append(previousIndices[index])
        }
        resultIndices.append(contentsOf: result.retainedAddedStrokes.map { addedPage ?? pageIndex(for: $0) })
        return resultIndices
    }

    fileprivate func resolvedPageIndex(for stroke: PKStroke, at index: Int) -> Int {
        guard index < currentStrokePageIndices.count,
            currentStrokePageIndices[index] >= 0,
            currentStrokePageIndices[index] < Self.maximumPageCount
        else {
            return pageIndex(for: stroke)
        }
        return currentStrokePageIndices[index]
    }

    fileprivate func pageIndex(for stroke: PKStroke) -> Int {
        let stride = normalizedPageHeight() + JotPageLayout.pageSpacing
        guard stride.isFinite, stride > 0 else { return 0 }
        let value = floor(stroke.renderBounds.midY / stride)
        guard value.isFinite, value > 0 else { return 0 }
        return min(Int(min(value, CGFloat(Self.maximumPageCount - 1))), Self.maximumPageCount - 1)
    }

    private func changedPages(
        from oldDrawing: PKDrawing,
        oldPageIndices: [Int],
        to newDrawing: PKDrawing,
        newPageIndices: [Int]
    ) -> Set<Int> {
        let interval = EditorInkPerformance.begin("Changed Ink Pages")
        defer { interval.end() }
        return JotEditorDrawingState.changedPages(
            from: JotEditorDrawingState.groupStrokes(oldDrawing, indices: oldPageIndices, fallbackPage: pageIndex(for:)),
            to: JotEditorDrawingState.groupStrokes(newDrawing, indices: newPageIndices, fallbackPage: pageIndex(for:))
        )
    }

    fileprivate func insertionIndex(after index: Int?, totalPages: Int) -> Int {
        guard let index else { return totalPages }
        guard index < Int.max else { return totalPages }
        return min(max(0, index + 1), totalPages)
    }

    fileprivate func drawingByInsertingPage(
        at insertionIndex: Int,
        pageStride: CGFloat
    ) -> (drawing: PKDrawing, indices: [Int], didMoveStrokes: Bool) {
        let strokes = currentDrawing.strokes
        let indices = normalizedStrokePageIndices(currentStrokePageIndices, for: currentDrawing)
        guard !strokes.isEmpty else { return (currentDrawing, [], false) }

        var transformedStrokes: [PKStroke] = []
        var transformedIndices: [Int] = []
        transformedStrokes.reserveCapacity(strokes.count)
        transformedIndices.reserveCapacity(strokes.count)
        var didMoveStrokes = false

        for (stroke, pageIndex) in zip(strokes, indices) {
            guard pageIndex >= insertionIndex else {
                transformedStrokes.append(stroke)
                transformedIndices.append(pageIndex)
                continue
            }

            didMoveStrokes = true
            let transform = stroke.transform.translatedBy(x: 0, y: pageStride)
            transformedStrokes.append(
                PKStroke(ink: stroke.ink, path: stroke.path, transform: transform, mask: stroke.mask)
            )
            transformedIndices.append(min(pageIndex + 1, Self.maximumPageCount - 1))
        }

        return (
            didMoveStrokes ? PKDrawing(strokes: transformedStrokes) : currentDrawing,
            transformedIndices,
            didMoveStrokes
        )
    }

    fileprivate func drawingByDeletingPage(
        at deletionIndex: Int,
        pageStride: CGFloat
    ) -> PageDeletionMutation {
        let strokes = currentDrawing.strokes
        let indices = normalizedStrokePageIndices(currentStrokePageIndices, for: currentDrawing)
        var transformedStrokes: [PKStroke] = []
        var transformedIndices: [Int] = []
        var removedStrokes: [PKStroke] = []
        transformedStrokes.reserveCapacity(strokes.count)
        transformedIndices.reserveCapacity(strokes.count)

        for (stroke, pageIndex) in zip(strokes, indices) {
            if pageIndex == deletionIndex {
                removedStrokes.append(stroke)
            } else if pageIndex > deletionIndex {
                let transform = stroke.transform.translatedBy(x: 0, y: -pageStride)
                transformedStrokes.append(
                    PKStroke(ink: stroke.ink, path: stroke.path, transform: transform, mask: stroke.mask)
                )
                transformedIndices.append(pageIndex - 1)
            } else {
                transformedStrokes.append(stroke)
                transformedIndices.append(pageIndex)
            }
        }

        return PageDeletionMutation(
            drawing: PKDrawing(strokes: transformedStrokes),
            indices: transformedIndices,
            removedStrokes: removedStrokes
        )
    }

    fileprivate func schedulePageTrashSave(
        strokes: [PKStroke],
        deleteIndex: Int,
        pageStride: CGFloat
    ) {
        let startY = CGFloat(deleteIndex) * pageStride
        let pageName = "Page \(deleteIndex + 1) from \(jotFileInfo.name)"
        let width = currentWidth
        let repository = repository
        let logger = logger
        let pageDeletion = TrashService.PageDeletionInfo(
            sourceJotPath: jotFileInfo.url.path,
            deletedPageIndex: deleteIndex,
            pageStride: pageStride
        )
        Task {
            do {
                try await repository.saveDeletedPageToTrash(
                    strokes: strokes,
                    pageStartY: startY,
                    width: width,
                    pageName: pageName,
                    pageDeletion: pageDeletion
                )
            } catch {
                logger.error("Failed to save deleted page to trash: \(error)")
            }
        }
    }

    func setInput(_ source: JotEditorActivityCoordinator.InputSource, active: Bool, canvas: ObjectIdentifier) {
        if activity.setInput(source, active: active, canvas: canvas) { inputTransition() }
    }

    func detachInputCanvas(_ canvas: ObjectIdentifier) {
        if activity.detach(canvas) { inputTransition() }
    }

    private func inputTransition() {
        jotInkDiagnostic(activity.isInputActive ? "ink.input.started" : "ink.input.ended", [
            "saveInProgress": isPersisting
        ])
        if activity.isInputActive, isDirty {
            jotInkDiagnostic("persistence.deferredWhileInputActive", ["revision": latestEditRevision])
        }
        onPersistenceActivityChanged?()
        scheduleIdleSave()
    }

    func navigationChanged() {
        activity.navigationChanged()
        scheduleIdleSave()
    }

    func setAutomaticPersistenceEnabled(_ enabled: Bool) {
        automaticPersistenceEnabled = enabled
        if !enabled { activity.resetInput() }
        onPersistenceActivityChanged?()
        scheduleIdleSave()
    }

    private func invalidatePDFBaseline() {
        pdfBaselineGeneration &+= 1
        savedPDFBaseline = nil
        activity.invalidate()
    }

    private func recordEdit(changedPages: Set<Int>) {
        if !isDirty { dirtySince = .now }
        latestEditRevision &+= 1
        for page in changedPages { dirtyPages[page] = latestEditRevision }
        activity.drawingChanged()
        retryAfter = nil
    }

    private func schedulePersistence(changedPages: Set<Int>) {
        recordEdit(changedPages: changedPages)
        scheduleIdleSave()
    }

    private var eligibleSaveDeadline: ContinuousClock.Instant? {
        guard automaticPersistenceEnabled, isPersistenceReady, isDirty, !isPersisting,
              !activity.isInputActive, let dirtySince else { return nil }
        let inputEnd = activity.lastInputEndedAt ?? dirtySince
        let lastEdit = activity.lastDrawingChangedAt ?? dirtySince
        let lastChange = max(inputEnd, lastEdit)
        let normalDeadline = lastChange + .seconds(2)
        // Under continuous writing, take the next quiet stroke boundary
        // after 30s, leaving a short window for PencilKit's final callback.
        let checkpoint = max(dirtySince + .seconds(30), lastChange + .milliseconds(120))
        return max(min(normalDeadline, checkpoint), activity.navigationUntil ?? dirtySince, retryAfter ?? dirtySince)
    }

    private func scheduleIdleSave() {
        let deadline = eligibleSaveDeadline
        guard deadline != idleSaveDeadline else { return }
        idleSaveTask?.cancel()
        idleSaveTask = nil
        idleSaveDeadline = deadline
        guard let deadline else { return }
        idleSaveTask = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self else { return }
            idleSaveTask = nil
            idleSaveDeadline = nil
            guard let eligible = eligibleSaveDeadline, eligible <= .now else {
                scheduleIdleSave()
                return
            }
            onFlushCanvas?()
            guard let eligible = eligibleSaveDeadline, eligible <= .now else {
                scheduleIdleSave()
                return
            }
            let permit = activity.permit
            let snapshot = makePersistenceSnapshot()
            do {
                try await save(snapshot, permit: permit)
            } catch {
                retryAfter = .now + .seconds(5)
            }
            scheduleIdleSave()
        }
    }

    private func persistCurrentContent(structureChanged: Bool = false, changedPages: Set<Int> = []) {
        guard isPersistenceReady else { return }
        if structureChanged {
            invalidatePDFBaseline()
            dirtyPages.removeAll()
        }
        let pages = structureChanged ? Set(0..<logicalPageCount()) : changedPages
        recordEdit(changedPages: pages)
        let snapshot = makePersistenceSnapshot()
        Task { [weak self] in
            guard let self else { return }
            do { try await save(snapshot) } catch { scheduleIdleSave() }
        }
    }

    private func save(_ snapshot: EditJotPersistenceSnapshot, permit: JotIdleSavePermit? = nil) async throws {
        persistenceRequests += 1
        onPersistenceActivityChanged?()
        scheduleIdleSave()
        defer {
            persistenceRequests -= 1
            onPersistenceActivityChanged?()
            scheduleIdleSave()
        }
        if let commit = try await persistenceWriter.commit(snapshot, permit: permit) {
            markPersisted(commit)
        }
    }

    private func markPersisted(_ commit: EditJotLocalCommit) {
        guard commit.revision > lastSuccessfulLocalRevision else { return }
        lastSuccessfulLocalRevision = commit.revision
        dirtySince = isDirty ? .now : nil
        if commit.result.syncPrepared { lastPreparedSyncRevision = commit.revision }
        guard commit.baselineGeneration == pdfBaselineGeneration else { return }
        if let baseline = commit.result.pdfBaseline {
            savedPDFBaseline = baseline
        } else if currentPdfData != nil {
            // A repository that cannot return a baseline still committed
            // locally, but PDF annotation dirt must carry forward.
            return
        }
        dirtyPages = dirtyPages.filter { $0.value > commit.revision }
    }

    fileprivate func flushPendingChanges(presentsError: Bool = true) async -> Bool {
        onFlushCanvas?()
        guard isPersistenceReady else { return !isDirty }
        defer { scheduleIdleSave() }
        while isDirty {
            let snapshot = makePersistenceSnapshot()
            do {
                try await save(snapshot)
            } catch {
                logger.error("Failed to flush jot: \(error)")
                if presentsError {
                    coordinator?.showInfoAlert(
                        title: String(localized: "editJot.save.error", defaultValue: "Unable to Save"),
                        message: error.localizedDescription
                    )
                }
                return false
            }
            onFlushCanvas?()
        }
        return true
    }

    fileprivate func makePersistenceSnapshot() -> EditJotPersistenceSnapshot {
#if DEBUG
        let snapshotStarted = ProcessInfo.processInfo.systemUptime
#endif
        let interval = EditorInkPerformance.begin("Persistence Snapshot")
        defer { interval.end() }
        let content = JotContent(
            drawing: currentDrawing,
            width: currentWidth,
            pdfData: savedPDFBaseline ?? currentPdfData,
            extraPages: currentExtraPages,
            pdfInsertedPageSlots: currentPdfInsertedPageSlots,
            strokePageIndices: currentStrokePageIndices,
            dirtyPageIndices: dirtyPageIndices,
            trashedPages: trashedPages,
            pdfMetadata: cachedPDFPageCount.map {
                JotPDFMetadata(
                    pageCount: $0,
                    pageAspectRatio: cachedPDFPageAspectRatio ?? (4.0 / 3.0)
                )
            },
            zoteroItemKey: currentZoteroItemKey,
            zoteroFileName: currentZoteroFileName
        )
        let snapshot = EditJotPersistenceSnapshot(
            revision: latestEditRevision, content: content, baselineGeneration: pdfBaselineGeneration
        )
#if DEBUG
        let snapshotMilliseconds = max(0, ProcessInfo.processInfo.systemUptime - snapshotStarted) * 1_000
        EditorInteractionFixture.recordPersistenceSnapshot(milliseconds: snapshotMilliseconds)
        JottreDiagnostics.shared.recordDrawingPipelineMetrics([
            "persistenceSnapshotCount": 1,
            "persistenceSnapshotMilliseconds": snapshotMilliseconds
        ])
#endif
        return snapshot
    }

    fileprivate func yieldBackground() {
        if let data = currentPdfData {
            backgroundContinuation.yield(
                .pdf(data: data, extraPages: currentExtraPages, insertedPageSlots: currentPdfInsertedPageSlots)
            )
        } else {
            backgroundContinuation.yield(.ruled(extraPages: currentExtraPages))
        }
    }

}
