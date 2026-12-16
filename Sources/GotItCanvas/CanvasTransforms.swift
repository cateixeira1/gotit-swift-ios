import Foundation
import GotItDomain

public enum CanvasTransforms {
    /// Resizes a node and its nested contents as one undoable batch.
    public static func resize(_ id: UUID, width: Double, height: Double, in document: CanvasDocument) throws -> [DocumentCommand] {
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              var root = document.blocks.first(where: { $0.id == id }),
              root.layout.frame.width > 0, root.layout.frame.height > 0 else { throw DocumentError.invalid("Invalid resize") }
        let sx = width / root.layout.frame.width, sy = height / root.layout.frame.height
        if case .table(let table) = root.content {
            // Grid sizes have minimums, so the frame follows the scaled grid exactly.
            let scaled = table.scaled(toWidth: width, height: height)
            root.content = .table(scaled)
            root.layout.frame.width = scaled.width; root.layout.frame.height = scaled.height
            return [.replaceBlock(root)]
        }
        root.layout.frame.width = width; root.layout.frame.height = height
        var commands: [DocumentCommand] = [.replaceBlock(root)]
        let children = Dictionary(grouping: document.blocks, by: \.parentID)
        var pending = [id]
        var visited: Set<UUID> = [id]
        while let parent = pending.popLast() {
            for var child in children[parent, default: []] where visited.insert(child.id).inserted {
                child.layout.frame.x *= sx; child.layout.frame.y *= sy
                child.layout.frame.width *= sx; child.layout.frame.height *= sy
                commands.append(.replaceBlock(child)); pending.append(child.id)
            }
        }
        return commands
    }
}

public extension CanvasTransforms {
    /// Crops an image by dragging one corner, as in Keynote/Word: the edges under that corner
    /// move by (dx, dy) in the object's own axes, the frame shrinks or grows with them, and the
    /// pixels that stay visible do not move or rescale. Dragging outward reveals previously
    /// cropped content, never beyond the original image. A crop that ends up covering the whole
    /// image is stored as `nil`.
    static func cropByDraggingCorner(_ block: CanvasBlock, left: Bool, top: Bool, dx: Double, dy: Double,
                                     minimumSize: Double = 24) throws -> CanvasBlock {
        switch block.content { case .image, .sticker: break; default: throw DocumentError.invalid("Only images can be cropped") }
        guard dx.isFinite, dy.isFinite, minimumSize > 0 else { throw DocumentError.invalid("Invalid crop drag") }
        let frame = block.layout.frame
        let crop = block.effectivePresentation.imageCrop ?? LogicalRect(x: 0, y: 0, width: 1, height: 1)
        guard frame.width > 0, frame.height > 0, crop.width > 0, crop.height > 0 else { throw DocumentError.invalid("Invalid crop state") }

        // One axis: the visible window [start, end] over an image of `full` points.
        func axis(origin: Double, size: Double, cropStart: Double, cropSize: Double, moveStart: Bool, delta: Double)
            -> (origin: Double, size: Double, cropStart: Double, cropSize: Double) {
            let full = size / cropSize
            let imageOrigin = origin - cropStart * full
            var start = cropStart * full, end = (cropStart + cropSize) * full
            let minimum = min(minimumSize, full)
            if moveStart { start = min(max(0, start + delta), end - minimum) }
            else { end = max(min(full, end + delta), start + minimum) }
            return (imageOrigin + start, end - start, start / full, (end - start) / full)
        }
        let h = axis(origin: frame.x, size: frame.width, cropStart: crop.x, cropSize: crop.width, moveStart: left, delta: dx)
        let v = axis(origin: frame.y, size: frame.height, cropStart: crop.y, cropSize: crop.height, moveStart: top, delta: dy)

        var result = block
        result.layout.frame = LogicalRect(x: h.origin, y: v.origin, width: h.size, height: v.size)
        var presentation = block.effectivePresentation
        let epsilon = 1e-9
        let next = LogicalRect(x: max(0, h.cropStart), y: max(0, v.cropStart),
                               width: min(1 - max(0, h.cropStart), h.cropSize), height: min(1 - max(0, v.cropStart), v.cropSize))
        presentation.imageCrop = next.x < epsilon && next.y < epsilon && next.width > 1 - epsilon && next.height > 1 - epsilon ? nil : next
        result.presentation = presentation
        return result
    }
}

public extension CanvasTransforms {
    /// Corner-drag size for content that must not distort (photos, stickers, PDFs): the axis the
    /// finger moved more, relative to the current size, sets one uniform scale.
    static func proportionalSize(from frame: LogicalRect, proposedWidth: Double, proposedHeight: Double,
                                 minimum: Double = 24) -> (width: Double, height: Double) {
        guard frame.width > 0, frame.height > 0, proposedWidth.isFinite, proposedHeight.isFinite else { return (frame.width, frame.height) }
        let sx = proposedWidth / frame.width, sy = proposedHeight / frame.height
        var scale = abs(sx - 1) >= abs(sy - 1) ? sx : sy
        scale = max(scale, minimum / min(frame.width, frame.height))
        return (frame.width * scale, frame.height * scale)
    }

    /// Whether a block's content keeps its aspect ratio when resized with the handles.
    static func keepsAspectRatio(_ content: BlockContent) -> Bool {
        switch content {
        case .image, .sticker, .pdf, .video: true
        case .shape(let shape): shape.kind == .calendar
        default: false
        }
    }
}

public extension CanvasTransforms {
    // MARK: Angle ("Inclinação…", as in Got It! for Windows)

    /// A line's or arrow's two ends in page points, as drawn (its rotation included).
    static func lineEnds(of block: CanvasBlock) -> (CanvasPoint, CanvasPoint)? {
        guard case .shape(let shape) = block.content, shape.kind == .line || shape.kind == .arrow else { return nil }
        let f = block.layout.frame
        let points = shape.originalStroke?.points ?? []
        let first = points.first ?? CanvasPoint(x: 0, y: 0), last = points.last ?? CanvasPoint(x: f.width, y: f.height)
        let sx = f.width / max(1, points.map(\.x).max() ?? f.width), sy = f.height / max(1, points.map(\.y).max() ?? f.height)
        let r = block.effectivePresentation.rotationRadians
        let cx = f.x + f.width / 2, cy = f.y + f.height / 2
        func place(_ p: CanvasPoint) -> CanvasPoint {
            let x = f.x + p.x * sx - cx, y = f.y + p.y * sy - cy
            return CanvasPoint(x: cx + x * cos(r) - y * sin(r), y: cy + x * sin(r) + y * cos(r))
        }
        return (place(first), place(last))
    }

    /// Slope in degrees, 0..<180: 0° lying down, 90° standing, 45° rising to the right.
    public static func lineSlope(of block: CanvasBlock) -> Double? {
        guard let (a, b) = lineEnds(of: block) else { return nil }
        var degrees = atan2(-(b.y - a.y), b.x - a.x) * 180 / .pi
        degrees = degrees.truncatingRemainder(dividingBy: 180)
        if degrees < 0 { degrees += 180 }
        return degrees >= 179.95 ? 0 : degrees
    }

    /// A line or arrow drawn close to 0°, 45°, 90° or 135° lands exactly on it (as lines do on
    /// Windows); any other block, or a line further than `tolerance` degrees away, stays as it is.
    public static func snappingLine(_ block: CanvasBlock, tolerance: Double = 7) -> CanvasBlock {
        guard let slope = lineSlope(of: block) else { return block }
        let target = (slope / 45).rounded() * 45
        guard abs(slope - target) <= tolerance, abs(slope - target) > 0.001 else { return block }
        return settingAngle(of: block, degrees: target) ?? block
    }

    /// The block at an exact angle: objects turn around their middle (clockwise, without changing
    /// size); lines and arrows get that slope, keeping their middle, length and direction.
    public static func settingAngle(of block: CanvasBlock, degrees: Double) -> CanvasBlock? {
        guard degrees.isFinite else { return nil }
        var changed = block
        var p = block.effectivePresentation
        guard let (a, b) = lineEnds(of: block), case .shape(var shape) = block.content else {
            var d = degrees.truncatingRemainder(dividingBy: 360)
            if d < 0 { d += 360 }
            p.rotationRadians = d * .pi / 180
            changed.presentation = p
            return changed
        }
        var theta = degrees.truncatingRemainder(dividingBy: 180)
        if theta < 0 { theta += 180 }
        let length = max(1, hypot(b.x - a.x, b.y - a.y))
        var dx = cos(theta * .pi / 180), dy = -sin(theta * .pi / 180)
        if dx * (b.x - a.x) + dy * (b.y - a.y) < 0 { dx = -dx; dy = -dy }      // the arrow keeps pointing the same way
        let cx = (a.x + b.x) / 2, cy = (a.y + b.y) / 2
        let start = CanvasPoint(x: cx - dx * length / 2, y: cy - dy * length / 2), end = CanvasPoint(x: cx + dx * length / 2, y: cy + dy * length / 2)
        let minX = min(start.x, end.x), minY = min(start.y, end.y)
        changed.layout.frame = LogicalRect(x: minX, y: minY, width: max(1, abs(end.x - start.x)), height: max(1, abs(end.y - start.y)))
        var stroke = shape.originalStroke ?? InkStroke(points: [], color: shape.stroke, width: shape.lineWidth)
        stroke.points = [CanvasPoint(x: start.x - minX, y: start.y - minY), CanvasPoint(x: end.x - minX, y: end.y - minY)]
        shape.originalStroke = stroke
        changed.content = .shape(shape)
        p.rotationRadians = 0
        changed.presentation = p
        return changed
    }
}
