import ARKit
import Foundation

/// The Finish pipeline, run off the main thread: merge the mesh anchors, keep ARKit's mesh with the raw
/// capture, then color and texture the mesh from the keyframe photos.
enum ScanProcessor {
    /// Progress for the processing overlay: a message and, when known, a fraction 0...1.
    typealias Report = @Sendable (_ message: String, _ fraction: Double?) -> Void

    /// Finish: builds ARKit's mesh from the anchors, stores it and the keyframe list in the capture
    /// folder (so the scan can be reprocessed), then processes.
    static func process(anchors: [ARMeshAnchor], keyframes: [Keyframe], capture: CaptureFolder,
                        options: ProcessingOptions, report: @escaping Report) -> CapturedMesh {
        let scaffold = CapturedMesh.build(from: anchors)
        guard !scaffold.isEmpty else { return scaffold }
        try? capture.writeScaffold(scaffold)
        try? capture.writeManifest(keyframes: keyframes)
        return run(scaffold: scaffold, keyframes: keyframes, capture: capture, options: options, report: report)
    }

    private static func run(scaffold: CapturedMesh, keyframes: [Keyframe], capture: CaptureFolder,
                            options: ProcessingOptions, report: @escaping Report) -> CapturedMesh {
        var mesh = scaffold
        guard !keyframes.isEmpty else { return mesh }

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
