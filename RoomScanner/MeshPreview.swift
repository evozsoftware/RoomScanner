import ImageIO
import SceneKit
import SwiftUI
import UIKit

struct MeshPreviewOptions: Equatable {
    var colorMode: MeshColorMode = .surface
    var hideCeiling = false
    var wireframe = false
}

/// SceneKit preview of a CapturedMesh with an orbit camera. With `onTap` set, a tap on the mesh
/// reports the world-space point (measuring tool); `measurement` is drawn on top of the mesh.
struct MeshPreview: UIViewRepresentable {
    let mesh: CapturedMesh
    let options: MeshPreviewOptions
    var measurement = ScanMeasurement()
    var onTap: ((SIMD3<Float>) -> Void)? = nil

    /// Largest texture side used for the preview (the atlas itself may be 8192²).
    static let maxPreviewTextureSize = 4096

    @MainActor
    final class Coordinator: NSObject {
        var meshNode: SCNNode?
        var lastOptions: MeshPreviewOptions?
        var meshID: UUID?
        /// Decoded atlas for `atlasMeshID`, kept so toggles don't decode it again.
        var atlasImage: CGImage?
        var atlasMeshID: UUID?
        var markerNode: SCNNode?
        var lastMeasurement: ScanMeasurement?
        var onTap: ((SIMD3<Float>) -> Void)?
        weak var tapRecognizer: UITapGestureRecognizer?

        /// Hit-tests the tap against the mesh (both faces, nearest hit) and reports the point.
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let onTap,
                  let view = recognizer.view as? SCNView, let meshNode
            else { return }
            let options: [SCNHitTestOption: Any] = [
                .rootNode: meshNode,
                .backFaceCulling: false,
                .searchMode: SCNHitTestSearchMode.closest.rawValue,
                .ignoreHiddenNodes: true,
            ]
            guard let hit = view.hitTest(recognizer.location(in: view), options: options).first else { return }
            let p = hit.worldCoordinates
            onTap(SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        let scene = SCNScene()
        view.scene = scene
        view.backgroundColor = UIColor(white: 0.12, alpha: 1)
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = true
        view.antialiasingMode = .multisampling4X

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 350
        scene.rootNode.addChildNode(ambient)

        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.tapRecognizer = tap

        configureCamera(in: view)
        rebuildIfNeeded(view: view, coordinator: context.coordinator)
        updateTapHandling(context.coordinator)
        updateMarkers(view: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        if context.coordinator.meshID != mesh.id {
            configureCamera(in: view)
        }
        rebuildIfNeeded(view: view, coordinator: context.coordinator)
        updateTapHandling(context.coordinator)
        updateMarkers(view: view, coordinator: context.coordinator)
    }

    // MARK: - Measuring

    private func updateTapHandling(_ coordinator: Coordinator) {
        coordinator.onTap = onTap
        coordinator.tapRecognizer?.isEnabled = onTap != nil
    }

    private func updateMarkers(view: SCNView, coordinator: Coordinator) {
        guard coordinator.lastMeasurement != measurement else { return }
        coordinator.lastMeasurement = measurement
        coordinator.markerNode?.removeFromParentNode()
        coordinator.markerNode = nil
        guard !measurement.isEmpty else { return }
        // Dots scale with the room so they stay visible from the orbit camera.
        let s = mesh.size
        let size = min(max(max(s.x, max(s.y, s.z)) * 0.006, 0.012), 0.04)
        let node = MeasurementMarkers.makeNode(for: measurement, size: size)
        view.scene?.rootNode.addChildNode(node)
        coordinator.markerNode = node
    }

    // MARK: - Camera

    private func configureCamera(in view: SCNView) {
        guard let scene = view.scene else { return }
        scene.rootNode.childNode(withName: "camera", recursively: false)?.removeFromParentNode()

        let c = mesh.center
        let s = mesh.size
        let radius = max(max(s.x, s.y), max(s.z, 0.5))

        let camera = SCNCamera()
        camera.fieldOfView = 60
        camera.zNear = 0.01
        camera.zFar = Double(radius) * 20

        let node = SCNNode()
        node.name = "camera"
        node.camera = camera
        node.position = SCNVector3(c.x + radius * 0.9, c.y + radius * 1.3, c.z + radius * 0.9)
        node.look(at: SCNVector3(c.x, c.y, c.z))
        scene.rootNode.addChildNode(node)

        view.pointOfView = node
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.target = SCNVector3(c.x, c.y, c.z)
        view.defaultCameraController.inertiaEnabled = true
    }

    // MARK: - Geometry

    private func rebuildIfNeeded(view: SCNView, coordinator: Coordinator) {
        guard coordinator.meshID != mesh.id || coordinator.lastOptions != options else { return }
        coordinator.meshNode?.removeFromParentNode()
        coordinator.meshNode = nil
        coordinator.meshID = mesh.id
        coordinator.lastOptions = options

        guard !mesh.isEmpty else { return }
        let geometry: SCNGeometry?
        if options.colorMode == .texture, let textured = mesh.textured {
            if coordinator.atlasMeshID != mesh.id {
                coordinator.atlasImage = Self.previewImage(textured.atlasJPEG)
                coordinator.atlasMeshID = mesh.id
            }
            geometry = Self.makeTexturedGeometry(textured, atlas: coordinator.atlasImage, options: options)
        } else {
            geometry = Self.makeGeometry(mesh: mesh, options: options)
        }
        guard let geometry else { return }
        let node = SCNNode(geometry: geometry)
        view.scene?.rootNode.addChildNode(node)
        coordinator.meshNode = node
    }

    static func makeGeometry(mesh: CapturedMesh, options: MeshPreviewOptions) -> SCNGeometry? {
        let excluded: Set<SurfaceType> = options.hideCeiling ? [.ceiling] : []
        let indices = mesh.indices(excluding: excluded)
        guard !indices.isEmpty else { return nil }

        let vertexData = mesh.vertices.withUnsafeBufferPointer { Data(buffer: $0) }
        let normalData = mesh.normals.withUnsafeBufferPointer { Data(buffer: $0) }
        // SceneKit treats vertex colors as linear, so sRGB photo colors are converted first.
        let colors = mesh.linearVertexColors(for: options.colorMode)
        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }

        let geometry = SCNGeometry(
            sources: [
                floatSource(vertexData, .vertex, count: mesh.vertexCount, components: 3),
                floatSource(normalData, .normal, count: mesh.vertexCount, components: 3),
                floatSource(colorData, .color, count: mesh.vertexCount, components: 3),
            ],
            elements: [triangles(indices)]
        )

        let material = SCNMaterial()
        // Photos already contain the room's lighting: show them unlit. Shade the flat palettes.
        material.lightingModel = options.colorMode.isPhotographic && mesh.hasPhotoColors ? .constant : .lambert
        material.isDoubleSided = true
        material.diffuse.contents = UIColor.white
        material.fillMode = options.wireframe ? .lines : .fill
        geometry.materials = [material]
        return geometry
    }

    /// The textured mesh with the atlas as an unlit diffuse texture. The UVs (origin top-left, v down)
    /// are passed to SceneKit unchanged.
    static func makeTexturedGeometry(_ textured: TexturedMesh, atlas: CGImage?,
                                     options: MeshPreviewOptions) -> SCNGeometry? {
        let excluded: Set<SurfaceType> = options.hideCeiling ? [.ceiling] : []
        let indices = textured.indices(excluding: excluded)
        guard !indices.isEmpty else { return nil }

        let count = textured.vertexCount
        let positionData = textured.positions.withUnsafeBufferPointer { Data(buffer: $0) }
        let normalData = textured.normals.withUnsafeBufferPointer { Data(buffer: $0) }
        let uvData = textured.uvs.withUnsafeBufferPointer { Data(buffer: $0) }

        let geometry = SCNGeometry(
            sources: [
                floatSource(positionData, .vertex, count: count, components: 3),
                floatSource(normalData, .normal, count: count, components: 3),
                floatSource(uvData, .texcoord, count: count, components: 2),
            ],
            elements: [triangles(indices)]
        )

        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = true
        if let atlas {
            material.diffuse.contents = atlas
        } else {
            material.diffuse.contents = UIColor.gray
        }
        material.diffuse.minificationFilter = .linear
        material.diffuse.magnificationFilter = .linear
        material.diffuse.mipFilter = .linear
        material.diffuse.wrapS = .clamp
        material.diffuse.wrapT = .clamp
        material.fillMode = options.wireframe ? .lines : .fill
        geometry.materials = [material]
        return geometry
    }

    /// Float vector source; SIMD3<Float> and SIMD2<Float> arrays are passed with their padded stride.
    private static func floatSource(_ data: Data, _ semantic: SCNGeometrySource.Semantic,
                                    count: Int, components: Int) -> SCNGeometrySource {
        let stride = components == 2 ? MemoryLayout<SIMD2<Float>>.stride : MemoryLayout<SIMD3<Float>>.stride
        return SCNGeometrySource(
            data: data,
            semantic: semantic,
            vectorCount: count,
            usesFloatComponents: true,
            componentsPerVector: components,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: stride
        )
    }

    private static func triangles(_ indices: [UInt32]) -> SCNGeometryElement {
        let indexData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
        return SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )
    }

    /// Decodes the atlas JPEG, downsampled to at most `maxPreviewTextureSize` on a side.
    static func previewImage(_ jpeg: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPreviewTextureSize,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
