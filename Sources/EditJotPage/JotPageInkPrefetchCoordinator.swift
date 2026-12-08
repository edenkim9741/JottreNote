@preconcurrency import PencilKit
import PDFKit
import UIKit

struct JotPageDrawingKey: Equatable {
    let generation: UInt64
    let identity: ObjectIdentifier
    let index: Int
    let revision: UInt64
    let size: CGSize
    let normalizedSize: CGSize
    let rotation: Int
    let cropBox: CGRect

    var bounds: CGRect { CGRect(origin: .zero, size: size) }
}

@MainActor
final class JotPageDrawingCache {
    private var entries: [Int: (key: JotPageDrawingKey, drawing: PKDrawing)] = [:]

    func drawing(for key: JotPageDrawingKey, state: JotEditorDrawingState) -> PKDrawing {
        if let entry = entries[key.index], entry.key == key { return entry.drawing }
        let drawing = JotPageCanvasCoordinateAdapter.localDrawing(
            pageStrokes: state.pageStrokes[key.index] ?? [],
            pageIndex: key.index,
            overlaySize: key.size,
            normalizedPageSize: key.normalizedSize,
            pageSpacing: JotPageLayout.pageSpacing
        )
        entries[key.index] = (key, drawing)
        return drawing
    }

    func retain(_ range: ClosedRange<Int>) {
        entries = entries.filter { range.contains($0.key) }
    }

    func reset() { entries.removeAll() }
}

struct JotPageInkKey: Equatable {
    let drawing: JotPageDrawingKey
    let appearance: UIUserInterfaceStyle
}

struct JotPageInkTile: Equatable {
    let rect: CGRect
    let scale: CGFloat
}

/// Retained by both the cache and any overlay presenting these pixels.
final class JotPageInkBitmap {
    let image: CGImage
    let rect: CGRect
    let bytes: Int

    init(image: CGImage, rect: CGRect) {
        self.image = image
        self.rect = rect
        // Allow for the decoded backing plus a presentation copy.
        bytes = image.bytesPerRow * image.height * 2
    }
}

@MainActor
final class JotPageInkRenderCache {
    struct Entry {
        let key: JotPageInkKey
        let tile: JotPageInkTile?
        let bitmap: JotPageInkBitmap?
    }

    private struct Allocation {
        weak var bitmap: JotPageInkBitmap?
        let bytes: Int
    }

    static let budget = 128 * 1_024 * 1_024
    private(set) var entries: [Entry] = []
    private var allocations: [Allocation] = []

    func entry(for key: JotPageInkKey, tile: JotPageInkTile? = nil) -> Entry? {
        entries.first { $0.key == key && $0.tile == tile }
    }

    func insert(_ entry: Entry) {
        entries.append(entry)
        if let bitmap = entry.bitmap {
            allocations.append(Allocation(bitmap: bitmap, bytes: bitmap.bytes))
        }
        jotInkDiagnostic("ink.memory.cacheBytes", [
            "cacheBytes": liveBytes, "cachedPageCount": Set(entries.map { $0.key.drawing.index }).count
        ])
    }

    private var liveBytes: Int {
        allocations.removeAll { $0.bitmap == nil }
        return allocations.reduce(0) { $0 + $1.bytes }
    }

    func makeRoom(for reservedBytes: Int, evicting candidates: [Entry]) -> Bool {
        for candidate in candidates where liveBytes + reservedBytes > Self.budget {
            evict { $0.key == candidate.key && $0.tile == candidate.tile }
        }
        let bytes = liveBytes
        guard bytes + reservedBytes <= Self.budget else {
            jotInkDiagnostic("ink.memory.cacheBudgetExceeded", [
                "cacheBytes": bytes, "reservedBytes": reservedBytes
            ])
            return false
        }
        return true
    }

    func evict(where shouldEvict: (Entry) -> Bool) {
        entries.removeAll { entry in
            guard shouldEvict(entry) else { return false }
            jotInkDiagnostic("ink.cache.evicted", ["pageIndex": entry.key.drawing.index, "tile": entry.tile != nil])
            return true
        }
    }
}

@MainActor
final class JotPageInkPrefetchCoordinator {
    private static let radius = 10
    private static let tilePixels: CGFloat = 512
    private let state: JotEditorDrawingState
    private let drawings = JotPageDrawingCache()
    private let renders = JotPageInkRenderCache()
    private(set) var generation: UInt64 = 0
    private var worker: Task<Void, Never>?
    private var pages: [JotPageInkKey] = []
    private var visible: Set<Int> = []
    private var tileTargets: [Int: TileTarget] = [:]
    private var workSuspended = false
    private var lastPage: Int?
    private var direction = 1
    private var range: ClosedRange<Int>?
    private var memoryPressure = false
    private var pagePlan: PagePlan?

    private struct PagePlan: Equatable {
        let range: ClosedRange<Int>
        let current: Int
        let direction: Int
        let visible: Set<Int>
        let normalizedSize: CGSize
        let appearance: UIUserInterfaceStyle
    }

    struct TileTarget: Equatable {
        let rect: CGRect
        let scale: CGFloat
    }

    init(state: JotEditorDrawingState) { self.state = state }
    deinit { worker?.cancel() }

    func key(for page: PDFPage, index: Int, normalizedSize: CGSize, size: CGSize? = nil) -> JotPageDrawingKey? {
        let cropBox = page.bounds(for: .cropBox)
        let pageSize = PDFAnnotationConverter.displaySize(for: cropBox, rotation: page.rotation)
        guard [pageSize.width, pageSize.height, normalizedSize.width, normalizedSize.height]
            .allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let drawingSize = size ?? CGSize(
            width: normalizedSize.width, height: normalizedSize.width * pageSize.height / pageSize.width
        )
        guard [drawingSize.width, drawingSize.height, cropBox.minX, cropBox.minY].allSatisfy(\.isFinite),
              drawingSize.width > 0, drawingSize.height > 0 else { return nil }
        return JotPageDrawingKey(
            generation: generation, identity: ObjectIdentifier(page), index: index,
            revision: state.pageRevisions[index, default: 0], size: drawingSize,
            normalizedSize: normalizedSize, rotation: page.rotation, cropBox: cropBox
        )
    }

    func drawing(for key: JotPageDrawingKey) -> PKDrawing { drawings.drawing(for: key, state: state) }

    func presentation(for key: JotPageInkKey) -> [JotPageInkRenderCache.Entry] {
        let base = renders.entry(for: key)
        jotInkDiagnostic(base == nil ? "ink.cache.miss" : "ink.cache.hit", details(key))
        guard let base, base.bitmap != nil else { return [] }
        guard let target = tileTargets[key.drawing.index] else { return [base] }
        let tiles = renders.entries.filter { entry in
            guard entry.key == key, let tile = entry.tile else { return false }
            return tile.rect.intersects(target.rect)
        }
        let current = tiles.filter { $0.tile?.scale == target.scale }
        // Do not drop the previous resolution before we have any replacement.
        // Never combine mismatched grids: their interiors can overlap.
        let fallbackScale = tiles.last?.tile?.scale
        return [base] + (current.isEmpty ? tiles.filter { $0.tile?.scale == fallbackScale } : current)
    }

    func invalidate(_ indices: Set<Int>? = nil) {
        pages.removeAll { indices?.contains($0.drawing.index) ?? true }
        pagePlan = nil
        if !workSuspended || indices == nil {
            renders.evict { entry in indices?.contains(entry.key.drawing.index) ?? true }
        }
        jotInkDiagnostic("ink.cache.invalidated", ["generation": generation, "pages": indices?.sorted() as Any])
    }

    func reset() {
        stop()
        generation &+= 1
        lastPage = nil
        direction = 1
        range = nil
        visible = []
        memoryPressure = false
        drawings.reset()
        invalidate()
    }

    func stop() {
        if worker != nil { jotInkDiagnostic("ink.prefetch.cancelled", ["generation": generation]) }
        worker?.cancel()
        worker = nil
        pages = []
        pagePlan = nil
        tileTargets = [:]
    }

    func setWorkSuspended(_ suspended: Bool) {
        guard suspended != workSuspended else { return }
        workSuspended = suspended
        if suspended {
            worker?.cancel()
            worker = nil
        }
        jotInkDiagnostic(suspended ? "ink.prefetch.paused" : "ink.prefetch.resumed", ["generation": generation])
    }

    func recordScroll(_ delta: CGFloat) {
        guard delta.isFinite, abs(delta) >= 0.5 else { return }
        direction = delta > 0 ? 1 : -1
    }

    func trim() {
        stop()
        memoryPressure = true
        renders.evict { !visible.contains($0.key.drawing.index) || $0.tile != nil }
    }

    func update(
        in document: PDFDocument, current: Int, visible indices: Set<Int>, normalizedSize: CGSize,
        appearance: UIUserInterfaceStyle, tiles: [Int: TileTarget],
        didRender: @escaping @MainActor (JotPageInkKey) -> Void
    ) {
        guard !workSuspended, (0..<document.pageCount).contains(current) else { return }
        let indices = Set(indices.filter { (0..<document.pageCount).contains($0) })
        if let lastPage, lastPage != current {
            direction = current > lastPage ? 1 : -1
            memoryPressure = false
        }
        lastPage = current
        let visible = indices.isEmpty ? [current] : indices
        let radius = memoryPressure ? 2 : Self.radius
        let lower = max(0, min(current, visible.min() ?? current) - radius)
        let upper = min(document.pageCount - 1, max(current, visible.max() ?? current) + radius)
        let nextRange = lower...upper
        if range != nextRange {
            jotInkDiagnostic("ink.prefetch.rangeChanged", [
                "generation": generation, "lower": nextRange.lowerBound, "upper": nextRange.upperBound,
                "memoryPressure": memoryPressure
            ])
            range = nextRange
            drawings.retain(nextRange)
        }
        self.visible = visible
        self.tileTargets = memoryPressure ? [:] : tiles
        let plan = PagePlan(
            range: nextRange, current: current, direction: direction, visible: visible,
            normalizedSize: normalizedSize, appearance: appearance
        )
        if pagePlan != plan {
            pagePlan = plan
            preparePages(in: document, plan: plan)
        }
        startWorker(didRender: didRender)
    }

    private func preparePages(in document: PDFDocument, plan: PagePlan) {
        pages = plan.range.sorted { lhs, rhs in
            if plan.visible.contains(lhs) != plan.visible.contains(rhs) { return plan.visible.contains(lhs) }
            let left = abs(lhs - plan.current), right = abs(rhs - plan.current)
            return left == right ? (plan.direction > 0 ? lhs > rhs : lhs < rhs) : left < right
        }.compactMap { index in
            guard let page = document.page(at: index),
                  let key = key(for: page, index: index, normalizedSize: plan.normalizedSize) else { return nil }
            return JotPageInkKey(drawing: key, appearance: plan.appearance)
        }
        renders.evict { !pages.contains($0.key) }
    }

    private func startWorker(didRender: @escaping @MainActor (JotPageInkKey) -> Void) {
        guard worker == nil else { return }
        let generation = self.generation
        worker = Task(priority: .utility) { @MainActor [weak self] in
            // Use the public PencilKit renderer on the main actor, one bounded
            // raster at a time. Leave time for scroll and pen events in between.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(12))
                guard !Task.isCancelled, let self, self.generation == generation else { return }
                guard self.renderNext(didRender: didRender) else {
                    self.worker = nil
                    return
                }
            }
        }
    }

    private enum WorkResult { case completed, unavailable, budgetExceeded }

    private func renderNext(didRender: (JotPageInkKey) -> Void) -> Bool {
        let eligible = pages.filter {
            $0.drawing.revision == state.pageRevisions[$0.drawing.index, default: 0]
        }
        // Fill visible fallbacks first, then visible tiles, then the surrounding
        // base pages before spending time enhancing adjacent pages.
        let visiblePages = eligible.filter { visible.contains($0.drawing.index) }
        let nearby = eligible.filter { !visible.contains($0.drawing.index) }
        for (keys, tiled) in [(visiblePages, false), (visiblePages, true), (nearby, false), (nearby, true)] {
            for key in keys {
                let result = tiled ? renderTile(for: key) : renderBase(for: key)
                switch result {
                case .completed:
                    didRender(key)
                    return true
                case .budgetExceeded:
                    // A full tile budget must not prevent the remaining base pages.
                    if !tiled { return false }
                case .unavailable:
                    continue
                }
            }
        }
        return false
    }

    private func renderBase(for key: JotPageInkKey) -> WorkResult {
        guard renders.entry(for: key) == nil else { return .unavailable }
        let drawing = drawing(for: key.drawing)
        let ink = drawing.bounds
        guard !drawing.strokes.isEmpty, Self.isFinite(ink),
              Self.isFinite(ink.intersection(key.drawing.bounds)) else {
            renders.insert(.init(key: key, tile: nil, bitmap: nil))
            return .completed
        }
        // Budget for the dense case across the entire radius, not just the
        // first few pages. Sparse pages can use the full 1536px page scale.
        let page = key.drawing.bounds
        let clipped = ink.insetBy(dx: -3, dy: -3).intersection(page)
        let areaScale = sqrt(460_000 / clipped.width / clipped.height)
        // Round out to a pixel grid so every decoded pixel has an exact
        // mapping back to drawing coordinates, with room for edge rounding.
        let scale = min(1534 / max(page.width, page.height), areaScale)
        guard scale.isFinite, scale > 0 else { return .unavailable }
        let result = renderBase(drawing, key: key, clipped: clipped, scale: scale)
        guard case .budgetExceeded = result else { return result }
        return renderBase(drawing, key: key, clipped: clipped, scale: scale / 2)
    }

    private func renderBase(_ drawing: PKDrawing, key: JotPageInkKey, clipped: CGRect, scale: CGFloat) -> WorkResult {
        let pixels = clipped.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let rect = CGRect(
            x: pixels.minX / scale, y: pixels.minY / scale,
            width: pixels.width / scale, height: pixels.height / scale
        )
        return render(drawing, key: key, tile: nil, rect: rect, scale: scale)
    }

    private func renderTile(for key: JotPageInkKey) -> WorkResult {
        guard let target = tileTargets[key.drawing.index],
              let base = renders.entry(for: key)?.bitmap else { return .unavailable }
        let area = target.rect.intersection(base.rect)
        let scale = target.scale
        guard Self.isFinite(area), scale.isFinite, scale > 0,
              scale > CGFloat(base.image.width) / base.rect.width * 1.1 else { return .unavailable }
        let side = Self.tilePixels / scale
        let firstColumn = floor(area.minX / side)
        let firstRow = floor(area.minY / side)
        let columns = firstColumn...max(firstColumn, ceil(area.maxX / side) - 1)
        let rows = firstRow...max(firstRow, ceil(area.maxY / side) - 1)
        guard columns.lowerBound >= 0, rows.lowerBound >= 0,
              columns.upperBound < 1_000_000, rows.upperBound < 1_000_000,
              columns.upperBound - columns.lowerBound < 20,
              rows.upperBound - rows.lowerBound < 20 else { return .unavailable }
        for row in Int(rows.lowerBound)...Int(rows.upperBound) {
            for column in Int(columns.lowerBound)...Int(columns.upperBound) {
                let rect = CGRect(x: CGFloat(column) * side, y: CGFloat(row) * side, width: side, height: side)
                let tile = JotPageInkTile(rect: rect, scale: scale)
                guard renders.entry(for: key, tile: tile) == nil else { continue }
                let overlap = 2 / scale
                return render(
                    drawing(for: key.drawing), key: key, tile: tile,
                    rect: rect.insetBy(dx: -overlap, dy: -overlap), scale: scale
                )
            }
        }
        renders.evict { entry in
            entry.key == key && entry.tile.map { $0.scale != scale } == true
        }
        return .unavailable
    }

    private func render(
        _ drawing: PKDrawing, key: JotPageInkKey, tile: JotPageInkTile?, rect: CGRect, scale: CGFloat
    ) -> WorkResult {
        guard Self.isFinite(rect), scale.isFinite, scale > 0 else { return .unavailable }
        let width = ceil(rect.width * scale)
        let height = ceil(rect.height * scale)
        guard width > 0, width <= 1536, height > 0, height <= 1536 else { return .unavailable }
        // Conservative aligned RGBA row size, with headroom for the renderer,
        // transient decode and simultaneous old/new presentation backing.
        let rowBytes = (Int(width) * 8 + 255) & ~255
        let reserved = rowBytes * Int(height) * 3
        // Map to metadata before eviction so the candidate list itself never
        // keeps the images we are trying to free alive.
        let candidates = renders.entries.filter { entry in
            guard let oldTile = entry.tile else { return false }
            let target = tileTargets[entry.key.drawing.index]
            return target?.scale != oldTile.scale || target?.rect.intersects(oldTile.rect) != true
        }.sorted { lhs, rhs in
            let leftVisible = visible.contains(lhs.key.drawing.index)
            let rightVisible = visible.contains(rhs.key.drawing.index)
            if leftVisible != rightVisible { return !leftVisible }
            return abs(lhs.key.drawing.index - (lastPage ?? 0)) > abs(rhs.key.drawing.index - (lastPage ?? 0))
        }.map { JotPageInkRenderCache.Entry(key: $0.key, tile: $0.tile, bitmap: nil) }
        guard renders.makeRoom(for: reserved, evicting: candidates) else { return .budgetExceeded }
        let started = ProcessInfo.processInfo.systemUptime
        let interval = EditorInkPerformance.begin("Page Ink Raster")
        defer { interval.end() }
        var metadata = details(key)
        metadata["renderScale"] = scale
        metadata["pixelSize"] = [width, height]
        if let tile { metadata["tileRect"] = NSCoder.string(for: tile.rect) }
        jotInkDiagnostic("ink.prefetch.requested", metadata)
        let image = autoreleasepool {
            var image: CGImage?
            UITraitCollection(userInterfaceStyle: key.appearance).performAsCurrent {
                image = drawing.image(from: rect, scale: scale).cgImage
            }
            return image
        }
        guard let image, image.height <= Int(height) + 1, image.width <= Int(width) + 1,
              image.bytesPerRow <= rowBytes, image.height > 0, image.width > 0 else { return .unavailable }
        renders.insert(.init(key: key, tile: tile, bitmap: JotPageInkBitmap(image: image, rect: rect)))
        metadata["renderDuration"] = ProcessInfo.processInfo.systemUptime - started
        jotInkDiagnostic("ink.prefetch.completed", metadata)
        return .completed
    }

    private static func isFinite(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isEmpty && [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite)
    }

    private func details(_ key: JotPageInkKey) -> [String: Any] {
        ["generation": key.drawing.generation, "pageIndex": key.drawing.index, "drawingRevision": key.drawing.revision]
    }
}

@MainActor
func jotInkDiagnostic(_ event: String, _ details: @autoclosure () -> [String: Any]) {
#if DEBUG
    JottreDiagnostics.shared.record(event, details: details())
#endif
}
