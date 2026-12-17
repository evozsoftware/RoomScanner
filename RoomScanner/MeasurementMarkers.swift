import SceneKit
import simd
import UIKit

/// SceneKit nodes that show a ScanMeasurement: a dot per point and a bar between two points.
/// They are drawn on top of the mesh so they stay visible when a wall is in front of them.
enum MeasurementMarkers {
    /// `size` is the dot radius in meters.
    static func makeNode(for measurement: ScanMeasurement, size: Float) -> SCNNode {
        let root = SCNNode()
        root.name = "measurement"
        let points = measurement.points

        for point in points {
            let sphere = SCNSphere(radius: CGFloat(size))
            sphere.segmentCount = 16
            sphere.materials = [overlayMaterial()]
            let node = SCNNode(geometry: sphere)
            node.simdPosition = point
            node.renderingOrder = 1001
            root.addChildNode(node)
        }

        if points.count == 2 {
            let a = points[0]
            let b = points[1]
            let length = simd_distance(a, b)
            if length > 1e-4 {
                let cylinder = SCNCylinder(radius: CGFloat(size * 0.35), height: CGFloat(length))
                cylinder.radialSegmentCount = 12
                cylinder.materials = [overlayMaterial()]
                let node = SCNNode(geometry: cylinder)
                node.simdPosition = (a + b) * 0.5
                // SCNCylinder runs along +Y.
                node.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 1, 0), to: (b - a) / length)
                node.renderingOrder = 1000
                root.addChildNode(node)
            }
        }
        return root
    }

    private static func overlayMaterial() -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor.systemYellow
        material.readsFromDepthBuffer = false
        material.writesToDepthBuffer = false
        return material
    }
}
