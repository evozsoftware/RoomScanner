import SwiftUI
import simd

/// Draws a FloorPlan from above: walls with their lengths, doors, windows, openings, furniture
/// footprints, and a 1 m scale bar. Also used to render the PNG export.
struct FloorPlanCanvas: View {
    let plan: FloorPlan
    var ink: Color = .primary
    var labelSize: CGFloat = 11
    var lineScale: CGFloat = 1

    static let doorColor = Color.orange
    static let windowColor = Color.cyan
    static let itemColor = Color.gray

    var body: some View {
        Canvas { context, size in
            let map = PlanMapper(plan: plan, size: size, padding: max(24, labelSize * 2.5))

            for item in plan.items {
                var path = Path()
                path.addLines(item.corners.map { map.point($0) })
                path.closeSubpath()
                context.fill(path, with: .color(FloorPlanCanvas.itemColor.opacity(0.25)))
                context.stroke(path, with: .color(FloorPlanCanvas.itemColor), lineWidth: 1 * lineScale)
            }

            for wall in plan.walls {
                context.stroke(line(wall, map), with: .color(ink),
                               style: StrokeStyle(lineWidth: 5 * lineScale, lineCap: .round))
            }
            for opening in plan.openings {
                context.stroke(line(opening, map), with: .color(ink.opacity(0.35)),
                               style: StrokeStyle(lineWidth: 6 * lineScale, dash: [4 * lineScale, 3 * lineScale]))
            }
            for window in plan.windows {
                context.stroke(line(window, map), with: .color(FloorPlanCanvas.windowColor),
                               style: StrokeStyle(lineWidth: 7 * lineScale, lineCap: .butt))
            }
            for door in plan.doors {
                context.stroke(line(door, map), with: .color(FloorPlanCanvas.doorColor),
                               style: StrokeStyle(lineWidth: 7 * lineScale, lineCap: .butt))
            }

            for wall in plan.walls where wall.width >= 0.3 {
                let text = Text(ScanMeasurement.format(wall.width))
                    .font(.system(size: labelSize, weight: .semibold))
                    .foregroundStyle(ink)
                let resolved = context.resolve(text)
                let textSize = resolved.measure(in: CGSize(width: 400, height: 100))
                let center = map.point(wall.midpoint)
                let box = CGRect(x: center.x - textSize.width / 2 - 3, y: center.y - textSize.height / 2 - 1,
                                 width: textSize.width + 6, height: textSize.height + 2)
                context.fill(Path(roundedRect: box, cornerRadius: 3), with: .color(ink.opacity(0.12)))
                context.draw(resolved, at: center)
            }

            // 1 m scale bar, bottom left.
            let barStart = CGPoint(x: 12, y: size.height - 12)
            let barEnd = CGPoint(x: 12 + map.scale, y: size.height - 12)
            var bar = Path()
            bar.move(to: barStart)
            bar.addLine(to: barEnd)
            context.stroke(bar, with: .color(ink), lineWidth: 2 * lineScale)
            context.draw(Text("1 m").font(.system(size: labelSize)).foregroundStyle(ink),
                         at: CGPoint(x: barEnd.x + 6, y: barEnd.y), anchor: .leading)
        }
    }

    private func line(_ segment: FloorPlan.Segment, _ map: PlanMapper) -> Path {
        var path = Path()
        path.move(to: map.point(segment.start))
        path.addLine(to: map.point(segment.end))
        return path
    }
}

/// Maps plan meters (x right, z down) into a canvas, keeping the aspect ratio and centering.
struct PlanMapper {
    /// Points per meter.
    let scale: CGFloat
    private let origin: CGPoint
    private let minimum: SIMD2<Float>

    init(plan: FloorPlan, size: CGSize, padding: CGFloat) {
        let width = CGFloat(max(plan.boundsMax.x - plan.boundsMin.x, 0.5))
        let depth = CGFloat(max(plan.boundsMax.y - plan.boundsMin.y, 0.5))
        let s = max(min((size.width - 2 * padding) / width, (size.height - 2 * padding) / depth), 1)
        scale = s
        origin = CGPoint(x: (size.width - width * s) / 2, y: (size.height - depth * s) / 2)
        minimum = plan.boundsMin
    }

    func point(_ p: SIMD2<Float>) -> CGPoint {
        CGPoint(x: origin.x + CGFloat(p.x - minimum.x) * scale,
                y: origin.y + CGFloat(p.y - minimum.y) * scale)
    }
}
