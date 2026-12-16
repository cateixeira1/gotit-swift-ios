import Foundation
import Testing
import GotItDomain
@testable import GotItCanvas

/// "Inclinação…": exact degrees for objects and slopes for lines, as Got It! for Windows does.
@Suite("Angle") struct AngleTests {
    func line(_ kind: ShapeKind = .arrow, from a: CanvasPoint, to b: CanvasPoint) -> CanvasBlock {
        let minX = min(a.x, b.x), minY = min(a.y, b.y)
        let frame = LogicalRect(x: minX, y: minY, width: max(1, abs(b.x - a.x)), height: max(1, abs(b.y - a.y)))
        let stroke = InkStroke(points: [CanvasPoint(x: a.x - minX, y: a.y - minY), CanvasPoint(x: b.x - minX, y: b.y - minY)])
        return CanvasBlock(layout: .init(mode: .absolute, frame: frame), content: .shape(Shape(kind: kind, originalStroke: stroke)))
    }

    @Test func objectsTurnToTheExactAngle() throws {
        let box = CanvasBlock(layout: .init(mode: .absolute, frame: .init(x: 10, y: 10, width: 100, height: 50)), content: .shape(Shape(kind: .rectangle)))
        let turned = try #require(CanvasTransforms.settingAngle(of: box, degrees: 30))
        #expect(abs(turned.effectivePresentation.rotationRadians - .pi / 6) < 1e-9)
        #expect(turned.layout.frame == box.layout.frame)
        let back = try #require(CanvasTransforms.settingAngle(of: box, degrees: -90))
        #expect(abs(back.effectivePresentation.rotationRadians - 3 * .pi / 2) < 1e-9)
        #expect(CanvasTransforms.lineSlope(of: box) == nil)
    }

    @Test func linesTakeTheSlopeKeepingMiddleLengthAndDirection() throws {
        let flat = line(from: CanvasPoint(x: 100, y: 200), to: CanvasPoint(x: 200, y: 200))
        #expect(abs((CanvasTransforms.lineSlope(of: flat) ?? -1) - 0) < 1e-6)
        let up = try #require(CanvasTransforms.settingAngle(of: flat, degrees: 90))
        #expect(abs((CanvasTransforms.lineSlope(of: up) ?? -1) - 90) < 1e-6)
        let (a, b) = try #require(CanvasTransforms.lineEnds(of: up))
        #expect(abs(a.x - 150) < 1e-6 && abs(b.x - 150) < 1e-6)
        #expect(abs(abs(b.y - a.y) - 100) < 1e-6)
        let diagonal = try #require(CanvasTransforms.settingAngle(of: flat, degrees: 45))
        #expect(abs((CanvasTransforms.lineSlope(of: diagonal) ?? -1) - 45) < 1e-6)
        let (c, d) = try #require(CanvasTransforms.lineEnds(of: diagonal))
        #expect(d.x > c.x && d.y < c.y)                     // rising to the right, the arrow still points right
        #expect(abs((c.x + d.x) / 2 - 150) < 1e-6 && abs((c.y + d.y) / 2 - 200) < 1e-6)
        // A line turned with "Girar 90°" reports the slope it shows.
        var rotated = flat
        rotated.presentation = ObjectPresentation(rotationRadians: .pi / 2)
        #expect(abs((CanvasTransforms.lineSlope(of: rotated) ?? -1) - 90) < 1e-6)
    }

    @Test func handDrawnLinesSnapToRightAnglesAndDiagonals() throws {
        let almostFlat = line(.line, from: CanvasPoint(x: 0, y: 105), to: CanvasPoint(x: 200, y: 100))   // ~1.4°
        #expect(abs((CanvasTransforms.lineSlope(of: CanvasTransforms.snappingLine(almostFlat)) ?? -1)) < 1e-6)
        let almostDiagonal = line(.line, from: CanvasPoint(x: 0, y: 200), to: CanvasPoint(x: 200, y: 10)) // ~43.5°
        #expect(abs((CanvasTransforms.lineSlope(of: CanvasTransforms.snappingLine(almostDiagonal)) ?? -1) - 45) < 1e-6)
        let free = line(.line, from: CanvasPoint(x: 0, y: 100), to: CanvasPoint(x: 200, y: 30))          // ~19°
        #expect(CanvasTransforms.snappingLine(free) == free)
        // Drawn by hand with the pen: the recognized line lands on 90°.
        let doc = CanvasDocument(title: "t")
        let stroke = (0...20).map { CanvasPoint(x: 100 + Double($0) * 0.4, y: Double($0) * 10) }
        let recognized = RecognizedShape(kind: .line, frame: .init(x: 100, y: 0, width: 8, height: 200), originalPoints: stroke)
        let commands = try #require(try DiagramCommands.insert(recognized, in: doc))
        guard case .insertBlock(let block) = commands.first else { Issue.record("no block"); return }
        #expect(abs((CanvasTransforms.lineSlope(of: block) ?? -1) - 90) < 1e-6)
    }
}
