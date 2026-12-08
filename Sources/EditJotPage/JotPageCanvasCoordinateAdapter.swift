@preconcurrency import PencilKit
import CoreGraphics
import UIKit

struct JotStrokeCoordinateTransformSample {
    let inputPointCount: Int
    let outputPointCount: Int
    let interpolated: Bool
    let pageScaleX: CGFloat
    let pageScaleY: CGFloat
    let storedScale: CGFloat
}

enum JotPageCanvasCoordinateAdapter {

    static func localDrawing(
        from drawing: PKDrawing,
        pageIndices: [Int],
        pageIndex: Int,
        overlaySize: CGSize,
        normalizedPageSize: CGSize,
        pageSpacing: CGFloat
    ) -> PKDrawing {
        let strokes = drawing.strokes.enumerated().compactMap { index, stroke in
            let owner = pageIndices.indices.contains(index) ? pageIndices[index] : 0
            return owner == pageIndex ? stroke : nil
        }
        return localDrawing(
            pageStrokes: strokes, pageIndex: pageIndex, overlaySize: overlaySize,
            normalizedPageSize: normalizedPageSize, pageSpacing: pageSpacing
        )
    }

    static func localDrawing(
        pageStrokes: [PKStroke],
        pageIndex: Int,
        overlaySize: CGSize,
        normalizedPageSize: CGSize,
        pageSpacing: CGFloat
    ) -> PKDrawing {
        guard overlaySize.width > 0, overlaySize.height > 0,
              normalizedPageSize.width > 0, normalizedPageSize.height > 0 else { return PKDrawing() }
        let sx = overlaySize.width / normalizedPageSize.width
        let sy = overlaySize.height / normalizedPageSize.height
        let pageStride = normalizedPageSize.height + pageSpacing
        let top = CGFloat(pageIndex) * pageStride
        let transform = CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: -top * sy)
        return PKDrawing(strokes: pageStrokes.map { mappedStroke($0, using: transform) })
    }

    struct DocumentConversion {
        fileprivate let localStrokes: [PKStroke]
        fileprivate let convertedStrokes: [PKStroke]
        fileprivate let transform: CGAffineTransform
    }

    static func documentConversion(
        from drawing: PKDrawing,
        pageIndex: Int,
        overlaySize: CGSize,
        normalizedPageSize: CGSize,
        pageSpacing: CGFloat,
        previous: DocumentConversion?,
        onStrokeMapped: ((JotStrokeCoordinateTransformSample) -> Void)? = nil
    ) -> (drawing: PKDrawing, conversion: DocumentConversion?) {
        guard let transform = documentTransform(
            pageIndex: pageIndex, overlaySize: overlaySize,
            normalizedPageSize: normalizedPageSize, pageSpacing: pageSpacing
        ) else { return (PKDrawing(), nil) }
        let strokes = drawing.strokes
        let reusable = previous.flatMap { $0.transform == transform ? $0 : nil }
        let mapped = strokes.enumerated().map { index, stroke in
            if let reusable, reusable.localStrokes.indices.contains(index),
               JotEditorDrawingState.strokeMatches(reusable.localStrokes[index], stroke) {
                return reusable.convertedStrokes[index]
            }
            return mappedStroke(stroke, using: transform, onMapped: onStrokeMapped)
        }
        return (PKDrawing(strokes: mapped), DocumentConversion(
            localStrokes: strokes, convertedStrokes: mapped, transform: transform
        ))
    }

    static func documentDrawing(
        from localDrawing: PKDrawing,
        pageIndex: Int,
        overlaySize: CGSize,
        normalizedPageSize: CGSize,
        pageSpacing: CGFloat,
        onStrokeMapped: ((JotStrokeCoordinateTransformSample) -> Void)? = nil
    ) -> PKDrawing {
        documentConversion(
            from: localDrawing, pageIndex: pageIndex, overlaySize: overlaySize,
            normalizedPageSize: normalizedPageSize, pageSpacing: pageSpacing, previous: nil,
            onStrokeMapped: onStrokeMapped
        ).drawing
    }

    private static func documentTransform(
        pageIndex: Int, overlaySize: CGSize, normalizedPageSize: CGSize, pageSpacing: CGFloat
    ) -> CGAffineTransform? {
        guard [overlaySize.width, overlaySize.height, normalizedPageSize.width, normalizedPageSize.height]
            .allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let sx = normalizedPageSize.width / overlaySize.width
        let sy = normalizedPageSize.height / overlaySize.height
        let top = CGFloat(pageIndex) * (normalizedPageSize.height + pageSpacing)
        return CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: top)
    }

    private static func mappedStroke(
        _ stroke: PKStroke,
        using pageTransform: CGAffineTransform,
        onMapped: ((JotStrokeCoordinateTransformSample) -> Void)? = nil
    ) -> PKStroke {
        let transform = stroke.transform.concatenating(pageTransform)
        let sx = hypot(transform.a, transform.b)
        let sy = hypot(transform.c, transform.d)
        let storedScale = max(hypot(stroke.transform.a, stroke.transform.b),
                              hypot(stroke.transform.c, stroke.transform.d))
        var result = stroke
        // Translation/rotation do not magnify PencilKit's rendered texture.
        // Preserve the path and brush state on this usual save/load path.
        if abs(sx - 1) < 0.00001, abs(sy - 1) < 0.00001,
           abs(transform.a * transform.c + transform.b * transform.d) < 0.00001 {
            result.transform = transform
            onMapped?(JotStrokeCoordinateTransformSample(
                inputPointCount: stroke.path.count,
                outputPointCount: stroke.path.count,
                interpolated: false,
                pageScaleX: sx,
                pageScaleY: sy,
                storedScale: storedScale
            ))
            return result
        }
        // PKStroke.transform acts AFTER stroke rendering. Move scaling into
        // its vector control points instead, including point widths and masks.
        // This also restores drawings saved from old small-page canvases.
        // Preserve the interpolated curve when restoring a sparse path from
        // small PDF coordinates. Scaling only its original control points can
        // change PencilKit's smoothing at the larger coordinate density.
        let shouldInterpolate = max(sx, sy) > 1.00001
            && storedScale > 1.00001
            && stroke.path.count > 1
        let mapPoint: (PKStrokePoint) -> PKStrokePoint = { point in
            let location = point.location.applying(transform)
            let size = CGSize(width: point.size.width * sx, height: point.size.height * sy)
            let direction = atan2(
                sin(point.azimuth) * transform.d + cos(point.azimuth) * transform.b,
                cos(point.azimuth) * transform.a + sin(point.azimuth) * transform.c
            )
            let azimuth = (direction + 2 * .pi).truncatingRemainder(dividingBy: 2 * .pi)
            if #available(iOS 27.0, *) {
                return PKStrokePoint(location: location, timeOffset: point.timeOffset, size: size,
                                     opacity: point.opacity, force: point.force, azimuth: azimuth,
                                     altitude: point.altitude, secondaryScale: point.secondaryScale,
                                     threshold: point.threshold, lateralJitter: point.lateralJitter)
            } else if #available(iOS 26.0, *) {
                return PKStrokePoint(location: location, timeOffset: point.timeOffset, size: size,
                                     opacity: point.opacity, force: point.force, azimuth: azimuth,
                                     altitude: point.altitude, secondaryScale: point.secondaryScale,
                                     threshold: point.threshold)
            }
            return PKStrokePoint(location: location, timeOffset: point.timeOffset, size: size,
                                 opacity: point.opacity, force: point.force, azimuth: azimuth,
                                 altitude: point.altitude, secondaryScale: point.secondaryScale)
        }
        // Map the interpolation sequence directly into the final control-point
        // array. Avoid holding a second full array of interpolated source points
        // alongside the transformed points during every drawing callback.
        let points = shouldInterpolate
            ? stroke.path.interpolatedPoints(by: .distance(0.5)).map(mapPoint)
            : stroke.path.map(mapPoint)
        onMapped?(JotStrokeCoordinateTransformSample(
            inputPointCount: stroke.path.count,
            outputPointCount: points.count,
            interpolated: shouldInterpolate,
            pageScaleX: sx,
            pageScaleY: sy,
            storedScale: storedScale
        ))
        result.path = PKStrokePath(controlPoints: points, creationDate: stroke.path.creationDate)
        result.transform = .identity
        if let mask = stroke.mask?.copy() as? UIBezierPath {
            mask.apply(transform)
            result.mask = mask
        }
        return result
    }
}
