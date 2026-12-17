import ARKit
import Foundation

/// The Finish pipeline, run off the main thread: merge the mesh anchors, color the mesh from the
/// keyframe photos, then build the photo texture atlas.
enum ScanProcessor {
    /// Progress for the processing overlay: a message and, when known, a fraction 0...1.
    typealias Report = @Sendable (_ message: String, _ fraction: Double?) -> Void

    static func process(anchors: [ARMeshAnchor], keyframes: [Keyframe], report: @escaping Report) -> CapturedMesh {
        var mesh = CapturedMesh.build(from: anchors)
        guard !mesh.isEmpty, !keyframes.isEmpty else { return mesh }

        report("Loading photos…", nil)
        guard let views = KeyframeSet(keyframes: keyframes) else { return mesh }

        report("Coloring from photos… 0%", 0)
        let photo = PhotoColorizer.colorize(mesh, views: views) { fraction in
            report("Coloring from photos… \(Int(fraction * 100))%", fraction)
        }
        mesh.photoColors = photo?.colors

        report("Building texture… 0%", 0)
        mesh.textured = TextureAtlasBuilder.build(mesh, views: views, vertexColors: photo?.colors,
                                                  gains: photo?.gains ?? []) { fraction in
            report("Building texture… \(Int(fraction * 100))%", fraction)
        }
        return mesh
    }
}
