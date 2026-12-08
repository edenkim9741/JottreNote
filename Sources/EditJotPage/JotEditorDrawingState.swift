@preconcurrency import PencilKit
import os

/// Canonical document ink and page-level change tracking.
@MainActor
final class JotEditorDrawingState {
    private var materializedDrawing = PKDrawing()
    private var materializedIndices: [Int] = []
    // Old positions of edited pages are discarded, then edited pages are
    // appended in replacement order within each ink layer, as before.
    private var replacementOrder: [Int: UInt64] = [:]
    private var changeSequence: UInt64 = 0

    var committedDrawing: PKDrawing {
        materialize()
        return materializedDrawing
    }

    var committedStrokePageIndices: [Int] {
        materialize()
        return materializedIndices
    }

    private(set) var strokeCount = 0
    private(set) var pageRevisions: [Int: UInt64] = [:]
    private(set) var pageStrokes: [Int: [PKStroke]] = [:]

    @discardableResult
    func load(drawing: PKDrawing, strokePageIndices: [Int]) -> Set<Int> {
        let partition = JotDrawingLayerPartition(drawing: drawing, strokePageIndices: strokePageIndices)
        materializedDrawing = partition.combined
        materializedIndices = partition.combinedPageIndices
        replacementOrder.removeAll()
        let grouped = Self.groupStrokes(materializedDrawing, indices: materializedIndices) { _ in 0 }
        let changed = Self.changedPages(from: pageStrokes, to: grouped)
        pageStrokes = grouped
        strokeCount = materializedIndices.count
        for page in changed { pageRevisions[page, default: 0] &+= 1 }
        return changed
    }

    @discardableResult
    func replacePage(_ drawing: PKDrawing, at pageIndex: Int) -> Bool {
        let strokes = drawing.strokes
        let ordered = strokes.filter { $0.ink.inkType == .marker } + strokes.filter { $0.ink.inkType != .marker }
        let previous = pageStrokes[pageIndex] ?? []
        guard !Self.strokesMatch(previous, ordered) else { return false }
        pageStrokes[pageIndex] = ordered.isEmpty ? nil : ordered
        strokeCount += ordered.count - previous.count
        changeSequence &+= 1
        replacementOrder[pageIndex] = changeSequence
        pageRevisions[pageIndex, default: 0] &+= 1
        return true
    }

    private func materialize() {
        guard !replacementOrder.isEmpty else { return }
        var strokes: [PKStroke] = []
        var indices: [Int] = []
        strokes.reserveCapacity(strokeCount)
        indices.reserveCapacity(strokeCount)
        for (stroke, page) in zip(materializedDrawing.strokes, materializedIndices) where replacementOrder[page] == nil {
            strokes.append(stroke)
            indices.append(page)
        }
        for (page, _) in replacementOrder.sorted(by: { $0.value < $1.value }) {
            guard let replacement = pageStrokes[page] else { continue }
            strokes.append(contentsOf: replacement)
            indices.append(contentsOf: repeatElement(page, count: replacement.count))
        }
        let partition = JotDrawingLayerPartition(drawing: PKDrawing(strokes: strokes), strokePageIndices: indices)
        materializedDrawing = partition.combined
        materializedIndices = partition.combinedPageIndices
        replacementOrder.removeAll()
    }

    static func groupStrokes(
        _ drawing: PKDrawing, indices: [Int], fallbackPage: (PKStroke) -> Int
    ) -> [Int: [PKStroke]] {
        var groups: [Int: [PKStroke]] = [:]
        for (index, stroke) in drawing.strokes.enumerated() {
            let page = indices.indices.contains(index) ? indices[index] : fallbackPage(stroke)
            groups[page, default: []].append(stroke)
        }
        return groups
    }

    static func changedPages(from previous: [Int: [PKStroke]], to current: [Int: [PKStroke]]) -> Set<Int> {
        Set(previous.keys).union(current.keys).filter {
            !strokesMatch(previous[$0] ?? [], current[$0] ?? [])
        }
    }

    static func drawingsMatch(_ lhs: PKDrawing, _ rhs: PKDrawing) -> Bool {
        lhs == rhs || strokesMatch(lhs.strokes, rhs.strokes)
    }

    nonisolated private static func strokesMatch(_ lhs: [PKStroke], _ rhs: [PKStroke]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { strokeMatches($0, $1) }
    }

    nonisolated static func strokeMatches(_ left: PKStroke, _ right: PKStroke) -> Bool {
        guard left.randomSeed == right.randomSeed,
            left.transform == right.transform,
            left.ink.inkType == right.ink.inkType,
            left.ink.color.isEqual(right.ink.color),
            left.path.count == right.path.count,
            left.path.creationDate == right.path.creationDate
        else { return false }
        switch (left.mask, right.mask) {
        case (nil, nil): break
        case let (left?, right?): if left.cgPath != right.cgPath { return false }
        default: return false
        }
        // Pressure samples may change while the path keeps its seed and
        // point count. Compare every public sample attribute without
        // serializing or compressing a drawing on the main thread.
        for index in 0..<left.path.count {
            let a = left.path[index]
            let b = right.path[index]
            guard a.location == b.location, a.size == b.size,
                a.timeOffset == b.timeOffset, a.opacity == b.opacity,
                a.force == b.force, a.azimuth == b.azimuth, a.altitude == b.altitude
            else { return false }
            if #available(iOS 26.0, *), a.threshold != b.threshold { return false }
            if #available(iOS 27.0, *), a.lateralJitter != b.lateralJitter { return false }
            if a.secondaryScale != b.secondaryScale { return false }
        }
        return true
    }
}


/// Shared admission token: the writer checks it without an actor hop at the
/// point it takes ownership of a save. An admitted write is never cancelled.
struct JotIdleSavePermit: Sendable {
    fileprivate let gate: OSAllocatedUnfairLock<UInt64>
    fileprivate let generation: UInt64

    var isCurrent: Bool { gate.withLock { $0 == generation } }
}

@MainActor
final class JotEditorActivityCoordinator {
    enum InputSource: Hashable { case pencilContact, pencilKitTool }

    private let gate = OSAllocatedUnfairLock(initialState: UInt64.zero)
    private var activeEditingCanvases: [ObjectIdentifier: Set<InputSource>] = [:]
    private(set) var lastInputEndedAt: ContinuousClock.Instant?
    private(set) var lastDrawingChangedAt: ContinuousClock.Instant?
    private(set) var navigationUntil: ContinuousClock.Instant?
    var isInputActive: Bool { !activeEditingCanvases.isEmpty }
    var isNavigationActive: Bool { navigationUntil.map { $0 > .now } ?? false }

    var permit: JotIdleSavePermit {
        JotIdleSavePermit(gate: gate, generation: gate.withLock { $0 })
    }

    // Return true only on a document-wide transition, not for repeated
    // notifications from PencilKit and the same physical Pencil contact.
    func setInput(_ source: InputSource, active: Bool, canvas: ObjectIdentifier) -> Bool {
        let wasActive = isInputActive
        if active {
            activeEditingCanvases[canvas, default: []].insert(source)
        } else {
            activeEditingCanvases[canvas]?.remove(source)
            if activeEditingCanvases[canvas]?.isEmpty == true { activeEditingCanvases[canvas] = nil }
        }
        return updateInputTransition(wasActive: wasActive)
    }

    func detach(_ canvas: ObjectIdentifier) -> Bool {
        let wasActive = isInputActive
        activeEditingCanvases[canvas] = nil
        return updateInputTransition(wasActive: wasActive)
    }

    func resetInput() {
        let wasActive = isInputActive
        activeEditingCanvases.removeAll()
        _ = updateInputTransition(wasActive: wasActive)
        invalidate()
    }

    func drawingChanged() {
        lastDrawingChangedAt = .now
        invalidate()
    }

    func navigationChanged() {
        navigationUntil = .now + .milliseconds(200)
        invalidate()
    }

    func invalidate() { gate.withLock { $0 &+= 1 } }

    private func updateInputTransition(wasActive: Bool) -> Bool {
        guard wasActive != isInputActive else { return false }
        if !isInputActive { lastInputEndedAt = .now }
        invalidate()
        return true
    }
}
