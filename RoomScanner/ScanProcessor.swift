import ARKit
import Foundation
import simd

/// Turns a capture into the model, off the main thread:
/// 1. ARKit's mesh (the "scaffold") from the anchors, stored with the raw capture.
/// 2. Align: every photo and depth frame is matched to the scaffold (PoseRefiner).
/// 3. Mesh: the scaffold itself (Standard) or our own fusion of the depth frames (High, Fine).
/// 4. Photo alignment: the photos are lined up with each other on the mesh by what they show (PhotoAligner).
/// 5. Photo colors and the texture atlas from the aligned photos.
enum ScanProcessor {
    /// Progress for the processing overlay: a message and, when known, a fraction 0...1.
    typealias Report = @Sendable (_ message: String, _ fraction: Double?) -> Void

    enum ReprocessError: LocalizedError {
        case missingCapture

        var errorDescription: String? {
            "The raw capture of this scan is missing or incomplete, so it can't be processed again."
        }
    }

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

    /// Processes a stored capture again, e.g. with another mesh detail.
    static func reprocess(_ capture: CaptureFolder, options: ProcessingOptions,
                          report: @escaping Report) throws -> CapturedMesh {
        report("Loading capture…", nil)
        guard capture.isComplete else { throw ReprocessError.missingCapture }
        let scaffold = try capture.loadScaffold()
        guard !scaffold.isEmpty else { throw ReprocessError.missingCapture }
        let keyframes = (try? capture.loadKeyframes()) ?? []
        return run(scaffold: scaffold, keyframes: keyframes, capture: capture, options: options, report: report)
    }

    private static func run(scaffold: CapturedMesh, keyframes input: [Keyframe], capture: CaptureFolder,
                            options: ProcessingOptions, report: @escaping Report) -> CapturedMesh {
        let started = CFAbsoluteTimeGetCurrent()
        var keyframes = input
        var notes: [String] = []
        // For troubleshooting: what this run did, stored in the capture folder.
        var diagnostics = ProcessingReport(options: options)
        let depthFrames = capture.depthFrames()

        // Align photos and depth frames to ARKit's mesh.
        var depthCorrections: [simd_float4x4?]?
        if options.alignFrames, let target = PoseRefiner.Target(mesh: scaffold),
           !keyframes.isEmpty || depthFrames != nil {
            let stepStart = CFAbsoluteTimeGetCurrent()
            report("Aligning photos and depth… 0%", 0)
            let alignment = PoseRefiner.align(keyframes: keyframes, depthFrames: depthFrames, target: target) { f in
                report("Aligning photos and depth… \(Int(f * 100))%", f)
            }
            diagnostics.alignment = ProcessingReport.makeAlignment(alignment, before: keyframes,
                                                                   depthFrames: depthFrames)
            keyframes = alignment.keyframes
            depthCorrections = alignment.depthCorrections
            notes.append(alignmentNote(alignment, keyframes: input.count, depthFrames: depthFrames?.count ?? 0))
            if let tip = driftTip(alignment, keyframes: input) {
                notes.append(tip)
            }
            diagnostics.seconds["align"] = CFAbsoluteTimeGetCurrent() - stepStart
        }

        // The mesh: ARKit's, or fused from the depth frames.
        var mesh = scaffold
        var fusedMesh = false
        if options.meshDetail.voxelSize != nil {
            if let depthFrames, depthFrames.count >= 10 {
                let stepStart = CFAbsoluteTimeGetCurrent()
                report("Building detailed mesh… 0%", 0)
                let fused = FusedMeshBuilder.build(scaffold: scaffold, frames: depthFrames,
                                                   corrections: depthCorrections, detail: options.meshDetail) { f in
                    report("Building detailed mesh… \(Int(f * 100))%", f)
                }
                if let fused {
                    mesh = fused.mesh
                    fusedMesh = true
                    notes.append(fused.note)
                    diagnostics.fusion = fused.stats
                } else {
                    notes.append("The detailed mesh could not be built, so ARKit's mesh is used.")
                }
                diagnostics.seconds["mesh"] = CFAbsoluteTimeGetCurrent() - stepStart
            } else {
                notes.append("Too few depth frames for a detailed mesh, so ARKit's mesh is used.")
            }
        }
        if !fusedMesh {
            notes.append("ARKit's mesh: \(scaffold.triangleCount.formatted()) triangles.")
        }

        // Colors and texture from the photos.
        if keyframes.isEmpty {
            notes.append("No photos were captured, so the model has no colors.")
        } else {
            report("Loading photos…", nil)
            if var views = KeyframeSet(keyframes: keyframes) {
                if options.alignFrames {
                    let photoStart = CFAbsoluteTimeGetCurrent()
                    report("Lining up photos… 0%", 0)
                    let photos = views.count
                    if let aligned = PhotoAligner.align(mesh, views: views, progress: { f in
                        report("Lining up photos… \(Int(f * 100))%", f)
                    }) {
                        views = aligned.views
                        diagnostics.recordPhotoAlignment(aligned, raw: input)
                        notes.append(photoAlignmentNote(aligned, photos: photos))
                    }
                    diagnostics.seconds["photos"] = CFAbsoluteTimeGetCurrent() - photoStart
                }
                var stepStart = CFAbsoluteTimeGetCurrent()
                report("Coloring from photos… 0%", 0)
                let photo = PhotoColorizer.colorize(mesh, views: views) { fraction in
                    report("Coloring from photos… \(Int(fraction * 100))%", fraction)
                }
                mesh.photoColors = photo?.colors
                if let gains = photo?.gains {
                    diagnostics.gains = zip(views.keyframes, gains).map { keyframe, gain in
                        ProcessingReport.Gain(id: keyframe.id, rgb: [gain.x, gain.y, gain.z])
                    }
                }
                diagnostics.seconds["colors"] = CFAbsoluteTimeGetCurrent() - stepStart

                stepStart = CFAbsoluteTimeGetCurrent()
                report("Building texture… 0%", 0)
                mesh.textured = TextureAtlasBuilder.build(mesh, views: views, vertexColors: photo?.colors,
                                                          gains: photo?.gains ?? []) { fraction in
                    report("Building texture… \(Int(fraction * 100))%", fraction)
                }
                diagnostics.seconds["texture"] = CFAbsoluteTimeGetCurrent() - stepStart
                let source = photoDescription(keyframes)
                notes.append(mesh.hasTexture
                             ? "Texture from \(views.count) \(source)."
                             : "Colors from \(views.count) \(source); no texture could be built.")
                if let advice = lookUpAdvice(keyframes) {
                    notes.append(advice)
                }
            }
        }
        mesh.processingNotes = notes
        diagnostics.notes = notes
        diagnostics.seconds["total"] = CFAbsoluteTimeGetCurrent() - started
        try? capture.writeProcessingReport(diagnostics)
        return mesh
    }

    /// "photos (4032×3024, 12 MP)": the most common photo size, so a scan with smaller stills than
    /// expected is easy to spot.
    private static func photoDescription(_ keyframes: [Keyframe]) -> String {
        var counts: [Int: Int] = [:]
        for keyframe in keyframes {
            counts[keyframe.imageWidth * 100_000 + keyframe.imageHeight, default: 0] += 1
        }
        guard let common = counts.max(by: { $0.value < $1.value })?.key else { return "photos" }
        let width = common / 100_000
        let height = common % 100_000
        let megapixels = Int((Double(width * height) / 1_000_000).rounded())
        return "photos (\(width)×\(height), \(megapixels) MP)"
    }

    /// Advice when tracking drifted far. In 12 MP mode the camera runs at 30 instead of 60 frames per
    /// second, and tracking drifted about five times as much in a test.
    private static func driftTip(_ a: PoseRefiner.Alignment, keyframes: [Keyframe]) -> String? {
        guard a.medianShift > PoseRefiner.unreliableShift else { return nil }
        let stills = keyframes.filter { $0.imageWidth >= 3000 }.count
        if stills * 2 > keyframes.count {
            return "Tip: 12 MP photos run the camera at 30 instead of 60 frames per second, which makes tracking "
                + "drift more. For whole rooms, turn 12 MP photos off in Settings, move slowly, and keep edges or "
                + "furniture in view."
        }
        return "Tip: tracking drifts most on plain walls and in long scans. Move slowly, keep edges or furniture "
            + "in view, and cover the room in one steady pass."
    }

    /// A tip when few photos look up (by more than 20°): high walls, upper corners and the ceiling then
    /// end up missing or blurry.
    private static func lookUpAdvice(_ keyframes: [Keyframe]) -> String? {
        guard keyframes.count >= 20 else { return nil }
        // The camera looks down −Z, so its view direction's height is −(third column).y.
        let up = keyframes.filter { -$0.cameraTransform.columns.2.y > 0.34 }.count
        guard up * 10 < keyframes.count else { return nil }
        return "Only \(up) of \(keyframes.count) photos look up, so the tops of the walls, the upper corners and "
            + "the ceiling may be missing or blurry. Next time, point the phone up at them now and then."
    }

    private static func photoAlignmentNote(_ r: PhotoAligner.Result, photos: Int) -> String {
        guard r.moved > 0 else {
            return "Lining the photos up with each other: too little detail (edges, patterns) to move any of them."
        }
        let shift = Int((r.medianShift * 1000).rounded())
        let angle = String(format: "%.1f", r.medianAngle * 180 / .pi)
        let before = String(format: "%.1f", r.errorBefore)
        let after = String(format: "%.1f", r.errorAfter)
        var text = "Lined up \(r.moved) of \(photos) photos with each other by what they show (edges, patterns): "
            + "typical extra shift \(shift) mm and \(angle)°"
        if r.warped > 0 {
            text += ", and bent \(r.warped) of them slightly where edges still didn't meet"
        }
        text += ". Where there is detail they now differ by \(after) instead of \(before) gray levels (of 255)."
        if r.reverted > 0 {
            text += " \(r.reverted) kept their earlier pose (they would have moved too far or fit worse)."
        }
        return text
    }

    private static func alignmentNote(_ a: PoseRefiner.Alignment, keyframes: Int, depthFrames: Int) -> String {
        let shift = Int((a.medianShift * 1000).rounded())
        let before = String(format: "%.1f", a.errorBefore * 1000)
        let after = String(format: "%.1f", a.errorAfter * 1000)
        var text = "Aligned \(a.alignedKeyframes) of \(keyframes) photos"
        if depthFrames > 0 {
            text += " and \(a.alignedDepthFrames) of \(depthFrames) depth frames"
        }
        text += " to ARKit's mesh: typical shift \(shift) mm, mean distance \(before) → \(after) mm."
        if a.matchedFromNeighbors > 0 {
            text += " \(a.matchedFromNeighbors) of them had drifted too far to match on their own and were "
                + "matched from their neighbors' correction."
        }
        if a.medianShift > PoseRefiner.unreliableShift {
            text += " Tracking drifted a lot (a steady scan needs 10–25 mm)."
        }
        let droppedPhotos = a.droppedKeyframeIDs.count
        if droppedPhotos > 0 || a.droppedDepthFrames > 0 {
            text += " \(droppedPhotos) photos and \(a.droppedDepthFrames) depth frames could not be lined up and "
                + "were left out, so they don't double walls or smear the texture."
        }
        return text
    }
}
