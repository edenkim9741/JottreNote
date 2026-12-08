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

@preconcurrency import PencilKit
import CoreGraphics
import Foundation
import PDFKit
import UIKit

struct JotPDFMetadata: Sendable {
    let pageCount: Int
    let pageAspectRatio: CGFloat

    init(pageCount: Int, pageAspectRatio: CGFloat) {
        self.pageCount = pageCount
        self.pageAspectRatio = pageAspectRatio
    }

    init?(pdfData: Data) {
        guard let provider = CGDataProvider(data: pdfData as CFData),
              let document = CGPDFDocument(provider),
              document.isUnlocked,
              document.numberOfPages > 0,
              let page = document.page(at: 1) else { return nil }
        let bounds = PDFPageRenderer.displayBounds(for: page)
        guard bounds.width.isFinite,
              bounds.height.isFinite,
              bounds.width > 0,
              bounds.height > 0 else { return nil }
        pageCount = document.numberOfPages
        pageAspectRatio = bounds.height / bounds.width
    }
}

struct JotContent: Sendable {
    let drawing: PKDrawing
    let width: CGFloat
    let pdfData: Data?
    let extraPages: Int
    let pdfInsertedPageSlots: [Int]
    let strokePageIndices: [Int]
    let dirtyPageIndices: Set<Int>
    let trashedPages: [TrashedPage]
    let pdfMetadata: JotPDFMetadata?
    let zoteroItemKey: String?
    let zoteroFileName: String?

    init(
        drawing: PKDrawing,
        width: CGFloat,
        pdfData: Data?,
        extraPages: Int,
        pdfInsertedPageSlots: [Int],
        strokePageIndices: [Int],
        dirtyPageIndices: Set<Int> = [],
        trashedPages: [TrashedPage] = [],
        pdfMetadata: JotPDFMetadata? = nil,
        zoteroItemKey: String? = nil,
        zoteroFileName: String? = nil
    ) {
        self.drawing = drawing
        self.width = width
        self.pdfData = pdfData
        self.extraPages = extraPages
        self.pdfInsertedPageSlots = pdfInsertedPageSlots
        self.strokePageIndices = strokePageIndices
        self.dirtyPageIndices = dirtyPageIndices
        self.trashedPages = trashedPages
        self.pdfMetadata = pdfMetadata
        self.zoteroItemKey = zoteroItemKey
        self.zoteroFileName = zoteroFileName
    }
}

protocol EditJotRepositoryProtocol: Sendable {

    func readContent(
        jotFileInfo: JotFile.Info,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> JotContent
    func writeContent(
        jotFileInfo: JotFile.Info,
        content: JotContent
    ) async throws
    func writeEditorContent(
        jotFileInfo: JotFile.Info, content: JotContent
    ) async throws -> EditJotWriteResult
    func getConflictingVersions(jotFileInfo: JotFile.Info) -> [JotFileVersion]?
    func duplicate(jotFileInfo: JotFile.Info) throws -> JotFile.Info
    func saveDeletedPageToTrash(
        strokes: [PKStroke],
        pageStartY: CGFloat,
        width: CGFloat,
        pageName: String,
        pageDeletion: TrashService.PageDeletionInfo
    ) async throws
}

struct EditJotWriteResult: Sendable {
    let pdfBaseline: Data?
    let syncPrepared: Bool
}

extension EditJotRepositoryProtocol {
    func writeEditorContent(jotFileInfo: JotFile.Info, content: JotContent) async throws -> EditJotWriteResult {
        try await writeContent(jotFileInfo: jotFileInfo, content: content)
        return EditJotWriteResult(pdfBaseline: nil, syncPrepared: false)
    }
}

struct EditJotRepository: EditJotRepositoryProtocol {

    private let jotFileService: JotFileServiceProtocol
    private let jotFileConflictService: JotFileConflictServiceProtocol
    private let fileService: FileServiceProtocol
    private let trashService: TrashService
    private let zoteroCacheStore: ZoteroCacheStore
    private let defaultsService: DefaultsServiceProtocol

    init(
        jotFileService: JotFileServiceProtocol,
        jotFileConflictService: JotFileConflictServiceProtocol,
        fileService: FileServiceProtocol,
        trashService: TrashService,
        zoteroCacheStore: ZoteroCacheStore = ZoteroCacheStore(),
        defaultsService: DefaultsServiceProtocol = DefaultsService(userDefaults: .standard)
    ) {
        self.jotFileService = jotFileService
        self.jotFileConflictService = jotFileConflictService
        self.fileService = fileService
        self.trashService = trashService
        self.zoteroCacheStore = zoteroCacheStore
        self.defaultsService = defaultsService
    }

    func readContent(
        jotFileInfo: JotFile.Info,
        onProgress: @Sendable (Double) -> Void
    ) async throws -> JotContent {
        let loadStarted = ContinuousClock.now
        onProgress(0.1)
        let file = try jotFileService.readJotFile(jotFileInfo: jotFileInfo)
        onProgress(0.5)
        // The outer .jot is the authoritative editor state. Its embedded PDF
        // attachment is an interchange copy and may be stale after PDF-only edits.
        let sourceJot = file.jot
        let drawing = try PKDrawing(data: sourceJot.drawing)
        let storedPDFData = file.jot.pdfData
        JottreDiagnostics.shared.record("pdf.load.started", details: [
            "pdfSizeBytes": storedPDFData?.count ?? 0
        ])
        JottreDiagnostics.shared.sampleMemoryNow(for: "pdf.load.before")
        let pdfData = storedPDFData.map(HybridPDFManager.pdfData(in:))
        let pageCount = pdfData.flatMap { PDFDocument(data: $0)?.pageCount } ?? 0
        let hasEmbeddedJot = storedPDFData.map { HybridPDFManager.embeddedJotData(in: $0) != nil } ?? false
        print("[Load] PDF Data Size: \(pdfData?.count ?? 0), PageCount: \(pageCount), Embedded Jot Found: \(hasEmbeddedJot), Drawing Strokes: \(drawing.strokes.count)")
        onProgress(0.9)
        let elapsed = loadStarted.duration(to: .now)
        JottreDiagnostics.shared.recordDocument(
            identifier: jotFileInfo.url.lastPathComponent,
            pdfSize: pdfData?.count ?? 0,
            pageCount: pageCount,
            strokeCount: drawing.strokes.count
        )
        JottreDiagnostics.shared.record("pdf.load.completed", details: [
            "durationMilliseconds": JottreDiagnostics.milliseconds(elapsed)
        ])
        JottreDiagnostics.shared.sampleMemoryNow(for: "pdf.load.after")
        return JotContent(
            drawing: drawing,
            width: sourceJot.width,
            pdfData: pdfData,
            extraPages: sourceJot.extraPages,
            pdfInsertedPageSlots: sourceJot.pdfInsertedPageSlots,
            strokePageIndices: sourceJot.strokePageIndices,
            dirtyPageIndices: [],
            trashedPages: sourceJot.trashedPages,
            pdfMetadata: pdfData.flatMap { JotPDFMetadata(pdfData: $0) },
            zoteroItemKey: sourceJot.zoteroItemKey,
            zoteroFileName: sourceJot.zoteroFileName
        )
    }

    func writeContent(
        jotFileInfo: JotFile.Info,
        content: JotContent
    ) async throws {
        _ = try await writeEditorContent(jotFileInfo: jotFileInfo, content: content)
    }

    func writeEditorContent(jotFileInfo: JotFile.Info, content: JotContent) async throws -> EditJotWriteResult {
        let strokes = content.drawing.strokes
        JottreDiagnostics.shared.record("persistence.snapshot.encoded", details: [
            "strokeCount": strokes.count,
            "pdfSizeBytes": content.pdfData?.count ?? 0
        ])
        let drawingData = content.drawing.dataRepresentation()
        let strokePageIndices = content.strokePageIndices.count == strokes.count
            ? content.strokePageIndices.map { max(0, $0) }
            : []
        let insertedPageSlots = Array(
            Set(content.pdfInsertedPageSlots.lazy.filter { $0 >= 0 })
        ).sorted()
        let jot = Jot(
            version: Jot.currentVersion,
            drawing: drawingData,
            width: content.width,
            pdfData: content.pdfData,
            extraPages: max(0, content.extraPages),
            pdfInsertedPageSlots: insertedPageSlots,
            strokePageIndices: strokePageIndices,
            trashedPages: content.trashedPages,
            zoteroItemKey: content.zoteroItemKey,
            zoteroFileName: content.zoteroFileName
        )
        let savedPDF: Data?
        if content.pdfData != nil {
            // Commit native Ink annotations into the PDF once. Later saves can
            // replace annotations only on pages marked dirty by the editor.
            savedPDF = try JotHybridPDFBuilder.buildHybridPDF(
                jot: jot, drawing: content.drawing,
                dirtyPageIndices: content.dirtyPageIndices
            )
        } else {
            // nil pdfData is the persisted representation of a ruled-paper note.
            // Storing a synthetic white PDF here changes its background to blank
            // when the editor is reopened.
            savedPDF = nil
        }
        print("[Save] Original PDF Size: \(content.pdfData?.count ?? 0), New PDF Size: \(savedPDF?.count ?? 0), Dirty Pages: \(content.dirtyPageIndices.count), Drawing Strokes: \(strokes.count)")
        let jotFile = JotFile(
            info: jotFileInfo,
            jot: Jot(
                version: Jot.currentVersion,
                drawing: drawingData,
                width: content.width,
                pdfData: savedPDF,
                extraPages: max(0, content.extraPages),
                pdfInsertedPageSlots: insertedPageSlots,
                strokePageIndices: strokePageIndices,
                trashedPages: content.trashedPages,
                zoteroItemKey: content.zoteroItemKey,
                zoteroFileName: content.zoteroFileName
            )
        )
        try jotFileService.write(jotFile: jotFile)
#if DEBUG
        JottreDiagnostics.shared.record("persistence.localCommitCompleted", details: [:])
#endif

        var syncPrepared = false
        if let key = content.zoteroItemKey,
           let userID = defaultsService.getValue(DefaultsKey<String>.zoteroUserID),
           !userID.isEmpty {
            do {
                let hybridPDF = try savedPDF ?? JotHybridPDFBuilder.buildHybridPDF(
                    jot: jotFile.jot, drawing: content.drawing,
                    dirtyPageIndices: content.dirtyPageIndices
                )
                let cacheURL = try zoteroCacheStore.saveEditedPDF(
                    key: key,
                    data: hybridPDF,
                    userID: userID
                )
                syncPrepared = true
#if DEBUG
                JottreDiagnostics.shared.record("persistence.syncPreparationCompleted", details: [:])
#endif
                print("[ZoteroSave] Successfully saved hybrid PDF to cache: \(cacheURL.path), bytes: \(hybridPDF.count)")
                NotificationCenter.default.post(name: .zoteroAttachmentCacheChanged, object: key)
            } catch {
                // The .jot is the local commit point. Record that sync payload
                // preparation must be retried, but do not report local save as
                // failed or allow an older cache to be marked clean.
                try? zoteroCacheStore.recordLocalPDFPreparationFailure(
                    key: key,
                    message: error.localizedDescription,
                    userID: userID
                )
                JottreDiagnostics.shared.record("zotero.localPDFPreparation.failed", details: [
                    "attachmentID": String(ZoteroSyncService.md5Hex(Data(key.utf8)).prefix(12)),
                    "errorDomain": (error as NSError).domain,
                    "errorCode": (error as NSError).code
                ])
                NotificationCenter.default.post(name: .zoteroAttachmentCacheChanged, object: key)
            }
        }
        // The same PDF bytes committed to disk contain the new annotations.
        return EditJotWriteResult(pdfBaseline: savedPDF, syncPrepared: syncPrepared)
    }

    func getConflictingVersions(jotFileInfo: JotFile.Info) -> [JotFileVersion]? {
        jotFileConflictService.getConfictingVersions(jotFileInfo: jotFileInfo)
    }

    func duplicate(jotFileInfo: JotFile.Info) throws -> JotFile.Info {
        try jotFileService.duplicate(jotFileInfo: jotFileInfo)
    }

    func saveDeletedPageToTrash(
        strokes: [PKStroke],
        pageStartY: CGFloat,
        width: CGFloat,
        pageName: String,
        pageDeletion: TrashService.PageDeletionInfo
    ) async throws {
        let shiftedStrokes = strokes.map { stroke in
            let shifted = stroke.transform.translatedBy(x: 0, y: -pageStartY)
            return PKStroke(ink: stroke.ink, path: stroke.path, transform: shifted, mask: stroke.mask)
        }
        let drawing = PKDrawing(strokes: shiftedStrokes)
        let jot = Jot(
            version: Jot.currentVersion,
            drawing: drawing.dataRepresentation(),
            width: width
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(jot)
        try await trashService.saveJotDataToTrash(
            data: data,
            name: pageName,
            pageDeletion: pageDeletion,
            fileService: fileService
        )
    }

}

struct EditJotPersistenceSnapshot: Sendable {
    let revision: UInt64
    let content: JotContent
    var baselineGeneration: UInt64 = 0
}

struct EditJotLocalCommit: Sendable {
    let revision: UInt64
    let baselineGeneration: UInt64
    let result: EditJotWriteResult
}

/// A single writer per editor. The editor owns the idle timer; the writer
/// rechecks admission at each drain boundary and keeps only the newest request.
actor EditJotPersistenceWriter {
    private struct Request {
        let snapshot: EditJotPersistenceSnapshot
        var permit: JotIdleSavePermit?
    }

    private struct Waiter {
        let revision: UInt64
        let continuation: CheckedContinuation<EditJotLocalCommit?, any Error>
    }

    private let jotFileInfo: JotFile.Info
    private let repository: EditJotRepositoryProtocol
    private let logger: LoggerProtocol
    private var highestAcceptedRevision: UInt64 = 0
    private var lastSuccessfulCommit: EditJotLocalCommit?
    private var lastFailure: (any Error)?
    private var pending: Request?
    private var activeSaveRevision: UInt64?
    private var forceActiveSave = false
    private var waiters: [Waiter] = []
    private var drainTask: Task<Void, Never>?

    init(jotFileInfo: JotFile.Info, repository: EditJotRepositoryProtocol, logger: LoggerProtocol) {
        self.jotFileInfo = jotFileInfo
        self.repository = repository
        self.logger = logger
    }

    func saveImmediately(_ snapshot: EditJotPersistenceSnapshot) async throws {
        _ = try await commit(snapshot)
    }

    /// nil means the automatic request lost its idle window, not that its
    /// edit revision was persisted. Explicit requests never require a permit.
    func commit(
        _ snapshot: EditJotPersistenceSnapshot, permit: JotIdleSavePermit? = nil
    ) async throws -> EditJotLocalCommit? {
        let revision = snapshot.revision
        if let lastSuccessfulCommit, lastSuccessfulCommit.revision >= revision { return lastSuccessfulCommit }
        if permit?.isCurrent == false { return nil }
        if permit == nil, let activeSaveRevision, revision <= activeSaveRevision {
            forceActiveSave = true
        }
        if revision >= highestAcceptedRevision {
            highestAcceptedRevision = revision
            if revision != activeSaveRevision {
                let force = permit == nil || (pending != nil && pending?.permit == nil)
                pending = Request(snapshot: snapshot, permit: force ? nil : permit)
            }
        } else if activeSaveRevision == nil && pending == nil {
            // Never write an older snapshot after a newer attempt failed.
            if let lastFailure { throw lastFailure }
            return nil
        } else if permit == nil {
            // A forced flush waiting on a newer queued revision must not be
            // left waiting for the idle window belonging to that request.
            pending?.permit = nil
        }

        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(Waiter(revision: revision, continuation: continuation))
            if drainTask == nil {
                drainTask = Task { await drain() }
            }
        }
    }

    private func drain() async {
        while let request = pending {
            pending = nil
            let snapshot = request.snapshot
            // Skip invalid work here, then check again on the utility
            // executor before serialization starts.
            guard request.permit?.isCurrent != false else {
#if DEBUG
                JottreDiagnostics.shared.record("persistence.deferredWhileInputActive", details: [
                    "revision": snapshot.revision
                ])
#endif
                finishWaiters(through: snapshot.revision, with: .success(nil))
                continue
            }
            activeSaveRevision = snapshot.revision
            forceActiveSave = false
            let started = ContinuousClock.now
            let strokeCount = snapshot.content.strokePageIndices.count
            let completion: Result<EditJotLocalCommit?, any Error>
            do {
                let result = try await Task.detached(priority: .utility) { [repository, jotFileInfo] in
                    guard request.permit?.isCurrent != false else { return nil as EditJotWriteResult? }
#if DEBUG
                    if request.permit != nil {
                        JottreDiagnostics.shared.record(
                            "persistence.idleSaveStarted", details: ["revision": snapshot.revision]
                        )
                    }
#endif
                    JottreDiagnostics.shared.recordPersistenceStarted(
                        identifier: jotFileInfo.url.lastPathComponent, revision: snapshot.revision,
                        strokeCount: strokeCount, pdfSizeBytes: snapshot.content.pdfData?.count ?? 0
                    )
                    return try await repository.writeEditorContent(jotFileInfo: jotFileInfo, content: snapshot.content)
                }.value
                guard let result else {
                    activeSaveRevision = nil
                    if forceActiveSave {
                        if pending == nil { pending = Request(snapshot: snapshot, permit: nil) }
                        pending?.permit = nil
                    } else if pending == nil {
                        finishWaiters(through: snapshot.revision, with: .success(nil))
                    }
                    continue
                }
                let commit = EditJotLocalCommit(
                    revision: snapshot.revision, baselineGeneration: snapshot.baselineGeneration, result: result
                )
                lastSuccessfulCommit = commit
                lastFailure = nil
                completion = .success(commit)
            } catch {
                lastFailure = error
                logger.error("Failed to persist jot: \(error)")
                completion = .failure(error)
            }

            JottreDiagnostics.shared.recordPersistence(
                identifier: jotFileInfo.url.lastPathComponent, revision: snapshot.revision, strokeCount: strokeCount,
                result: lastFailure == nil ? "success" : "failure",
                durationMilliseconds: JottreDiagnostics.milliseconds(started.duration(to: .now)),
                errorType: lastFailure.map { String(reflecting: type(of: $0)) }
            )
            activeSaveRevision = nil
            finishWaiters(through: snapshot.revision, with: completion)
        }
        drainTask = nil
    }

    private func finishWaiters(
        through revision: UInt64, with result: Result<EditJotLocalCommit?, any Error>
    ) {
        waiters.removeAll { waiter in
            guard waiter.revision <= revision else { return false }
            waiter.continuation.resume(with: result)
            return true
        }
    }
}
