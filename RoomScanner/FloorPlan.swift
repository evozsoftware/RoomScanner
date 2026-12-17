import Foundation
import RoomPlan
import simd

/// Top view (x, z in meters) and measurements derived from a RoomPlan CapturedRoom.
struct FloorPlan {
    /// A wall, door, window, or opening seen from above: a line along the surface.
    struct Segment: Identifiable {
        let id: Int
        let start: SIMD2<Float>
        let end: SIMD2<Float>
        /// Length along the surface.
        let width: Float
        let height: Float

        var midpoint: SIMD2<Float> { (start + end) * 0.5 }
    }

    /// A piece of furniture: its footprint corners and size (width, height, depth).
    struct Item: Identifiable {
        let id: Int
        let name: String
        let corners: [SIMD2<Float>]
        let size: SIMD3<Float>
    }

    let walls: [Segment]
    let doors: [Segment]
    let windows: [Segment]
    let openings: [Segment]
    let items: [Item]
    /// Sum of the floor polygons' areas, nil when RoomPlan found no floor outline.
    let floorArea: Float?
    let boundsMin: SIMD2<Float>
    let boundsMax: SIMD2<Float>

    var totalWallLength: Float { walls.reduce(0) { $0 + $1.width } }
    var ceilingHeight: Float? { walls.map(\.height).max() }

    init(room: CapturedRoom) {
        walls = room.walls.enumerated().map { FloorPlan.segment($0.element, id: $0.offset) }
        doors = room.doors.enumerated().map { FloorPlan.segment($0.element, id: $0.offset) }
        windows = room.windows.enumerated().map { FloorPlan.segment($0.element, id: $0.offset) }
        openings = room.openings.enumerated().map { FloorPlan.segment($0.element, id: $0.offset) }
        items = room.objects.enumerated().map { FloorPlan.item($0.element, id: $0.offset) }

        var area: Float = 0
        var hasFloor = false
        for floor in room.floors {
            let corners = floor.polygonCorners
            guard corners.count >= 3 else { continue }
            // Vector area: valid for a planar polygon in any orientation and coordinate frame.
            var cross = SIMD3<Float>(repeating: 0)
            for i in 0..<corners.count {
                cross += simd_cross(corners[i], corners[(i + 1) % corners.count])
            }
            area += simd_length(cross) * 0.5
            hasFloor = true
        }
        floorArea = hasFloor ? area : nil

        var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
        var points: [SIMD2<Float>] = []
        for segment in walls + doors + windows + openings {
            points.append(segment.start)
            points.append(segment.end)
        }
        for item in items {
            points.append(contentsOf: item.corners)
        }
        for p in points {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        if points.isEmpty {
            lo = .zero
            hi = SIMD2<Float>(1, 1)
        }
        boundsMin = lo
        boundsMax = hi
    }

    var isEmpty: Bool { walls.isEmpty && items.isEmpty }

    // MARK: - Geometry

    private static func segment(_ surface: CapturedRoom.Surface, id: Int) -> Segment {
        let t = surface.transform
        let center = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let axis = horizontal(SIMD3<Float>(t.columns.0.x, t.columns.0.y, t.columns.0.z),
                              fallback: SIMD3<Float>(1, 0, 0))
        let half = surface.dimensions.x * 0.5
        let a = center - axis * half
        let b = center + axis * half
        return Segment(id: id, start: SIMD2<Float>(a.x, a.z), end: SIMD2<Float>(b.x, b.z),
                       width: surface.dimensions.x, height: surface.dimensions.y)
    }

    private static func item(_ object: CapturedRoom.Object, id: Int) -> Item {
        let t = object.transform
        let c = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let ax = horizontal(SIMD3<Float>(t.columns.0.x, t.columns.0.y, t.columns.0.z), fallback: SIMD3<Float>(1, 0, 0))
        let az = horizontal(SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z), fallback: SIMD3<Float>(0, 0, 1))
        let hx = ax * (object.dimensions.x * 0.5)
        let hz = az * (object.dimensions.z * 0.5)
        let corners3 = [c - hx - hz, c + hx - hz, c + hx + hz, c - hx + hz]
        return Item(id: id, name: displayName(String(describing: object.category)),
                    corners: corners3.map { SIMD2<Float>($0.x, $0.z) },
                    size: object.dimensions)
    }

    /// The vector flattened onto the floor and normalized.
    private static func horizontal(_ v: SIMD3<Float>, fallback: SIMD3<Float>) -> SIMD3<Float> {
        let flat = SIMD3<Float>(v.x, 0, v.z)
        let length = simd_length(flat)
        return length > 1e-5 ? flat / length : fallback
    }

    /// "washerDryer" → "Washer dryer"
    private static func displayName(_ raw: String) -> String {
        var name = ""
        for character in raw {
            if character.isUppercase, !name.isEmpty {
                name.append(" ")
                name.append(contentsOf: character.lowercased())
            } else {
                name.append(character)
            }
        }
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}
