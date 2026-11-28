import GafferKit
import SwiftUI

/// Top-down lighting plot from `placements[].map`: subject at the centre, camera at the bottom,
/// each light as a lamp with its beam drawn in the colour it will emit.
struct FloorSketch: View {
    struct Fixture: Identifiable {
        var id: String
        var label: String
        var role: PlacementRole
        var map: MapPoint
        var setting: LightSetting?
    }

    var fixtures: [Fixture]

    var body: some View {
        Canvas { ctx, size in
            let side = min(size.width, size.height)
            let pad: CGFloat = 34
            let scale = (side - 2 * pad) / 2
            let origin = CGPoint(x: size.width / 2, y: size.height / 2)
            func pt(_ x: Double, _ y: Double) -> CGPoint {
                CGPoint(x: origin.x + CGFloat(x) * scale, y: origin.y - CGFloat(y) * scale)
            }

            // Graph paper: a line every 0.25 (roughly a foot or two on a small set).
            var grid = Path()
            for i in -4...4 {
                let v = Double(i) / 4
                grid.move(to: pt(v, -1.1)); grid.addLine(to: pt(v, 1.1))
                grid.move(to: pt(-1.1, v)); grid.addLine(to: pt(1.1, v))
            }
            ctx.stroke(grid, with: .color(Theme.plotLine), lineWidth: 0.5)

            // Camera at (0,-1), looking toward the subject; frame lines.
            let cam = pt(0, -1)
            var frustum = Path()
            frustum.move(to: cam); frustum.addLine(to: pt(-0.45, 0.35))
            frustum.move(to: cam); frustum.addLine(to: pt(0.45, 0.35))
            ctx.stroke(frustum, with: .color(Theme.dimChalk.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            let body = CGRect(x: cam.x - 13, y: cam.y - 8, width: 26, height: 18)
            ctx.fill(Path(roundedRect: body, cornerRadius: 3), with: .color(Theme.chalk))
            var lens = Path()
            lens.addRect(CGRect(x: cam.x - 6, y: cam.y - 14, width: 12, height: 7))
            ctx.fill(lens, with: .color(Theme.chalk))
            ctx.draw(Text("Camera").font(.caption2.weight(.semibold)).foregroundStyle(Theme.dimChalk),
                     at: CGPoint(x: cam.x, y: cam.y + 20))

            // Beams first, so lamps and labels sit on top.
            for f in fixtures {
                let p = pt(f.map.x, f.map.y)
                let color = Color.emitted(by: f.setting)
                let a = f.map.aimDeg * .pi / 180
                let length = scale * 0.9
                let spread = 22 * Double.pi / 180
                func dir(_ ang: Double) -> CGPoint { CGPoint(x: p.x + CGFloat(sin(ang)) * length, y: p.y - CGFloat(cos(ang)) * length) }
                var beam = Path()
                beam.move(to: p)
                beam.addLine(to: dir(a - spread))
                beam.addLine(to: dir(a + spread))
                beam.closeSubpath()
                let on = f.setting?.power ?? false
                let strength = on ? 0.15 + 0.4 * Double(f.setting?.brightness ?? 50) / 100 : 0.05
                ctx.fill(beam, with: .linearGradient(Gradient(colors: [color.opacity(strength), color.opacity(0)]),
                                                     startPoint: p, endPoint: dir(a)))
            }

            // Subject: head + shoulders seen from above, nose toward camera.
            let s = pt(0, 0)
            ctx.fill(Path(ellipseIn: CGRect(x: s.x - 18, y: s.y - 9, width: 36, height: 18)), with: .color(Theme.dimChalk.opacity(0.6)))
            ctx.fill(Path(ellipseIn: CGRect(x: s.x - 9, y: s.y - 9, width: 18, height: 18)), with: .color(Theme.chalk))
            var nose = Path()
            nose.move(to: CGPoint(x: s.x - 3, y: s.y + 8)); nose.addLine(to: CGPoint(x: s.x, y: s.y + 13)); nose.addLine(to: CGPoint(x: s.x + 3, y: s.y + 8))
            ctx.fill(nose, with: .color(Theme.chalk))

            // Lamps: a head facing the aim direction, coloured by what it emits.
            for f in fixtures {
                let p = pt(f.map.x, f.map.y)
                let color = Color.emitted(by: f.setting)
                var lamp = ctx
                lamp.translateBy(x: p.x, y: p.y)
                lamp.rotate(by: .degrees(f.map.aimDeg))
                lamp.fill(Path(roundedRect: CGRect(x: -11, y: -7, width: 22, height: 14), cornerRadius: 2), with: .color(Theme.chalk))
                lamp.fill(Path(CGRect(x: -9, y: -10, width: 18, height: 4)), with: .color(color))
                let labelPoint = CGPoint(x: p.x, y: p.y + (f.map.y > 0.75 ? -24 : 22))
                ctx.draw(Text(f.label).font(Theme.tape(.caption)).foregroundStyle(Theme.chalk), at: labelPoint)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.plot))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        "Floor sketch. " + fixtures.map { f in
            let side = f.map.x < -0.15 ? "camera-left" : f.map.x > 0.15 ? "camera-right" : "centre"
            let depth = f.map.y < -0.15 ? "in front of the subject" : f.map.y > 0.15 ? "behind the subject" : "level with the subject"
            return "\(f.label), \(f.role.label), \(side), \(depth)."
        }.joined(separator: " ")
    }
}
