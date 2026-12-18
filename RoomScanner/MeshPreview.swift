import ImageIO
import SceneKit
import SwiftUI
import UIKit

struct MeshPreviewOptions: Equatable {
    var colorMode: MeshColorMode = .surface
    var hideCeiling = false
    var wireframe = false
}

/// Where the preview camera is: circling the model, or standing in the room.
enum MeshViewpoint: String, CaseIterable, Identifiable {
    case outside
    case inside

    var id: String { rawValue }

    var title: String {
        switch self {
        case .outside: return "Outside"
        case .inside: return "Inside"
        }
    }

    /// The gestures of this view, shown over the preview.
    var gestures: String {
        switch self {
        case .outside:
            return "Drag to turn · pinch to come closer and go in · two fingers to slide. "
                + "Walls between you and the room are see-through."
        case .inside:
            return "Drag to look around · pinch to walk · two fingers to step sideways or up and down."
        }
    }
}

/// SceneKit preview of a CapturedMesh. Outside: the camera circles the model, pinching moves it closer
/// and on into the room. Inside: the camera stands in the room at eye height. Faces are drawn from their
/// front only (the side the scanner saw), so walls seen from behind don't block the view into the room.
/// With `onTap` set, a tap on the mesh reports the world-space point (measuring tool); `measurement` is
/// drawn on top of the mesh.
struct MeshPreview: UIViewRepresentable {
    let mesh: CapturedMesh
    let options: MeshPreviewOptions
    var viewpoint: MeshViewpoint = .outside
    var measurement = ScanMeasurement()
    var onTap: ((SIMD3<Float>) -> Void)? = nil

    /// Largest texture side used for the preview (the atlas itself may be 8192²).
    static let maxPreviewTextureSize = 4096

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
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

        // Camera: the node, the model it was set up for, and the state of both viewpoints.
        var cameraNode: SCNNode?
        var cameraMeshID: UUID?
        var viewpoint: MeshViewpoint = .outside
        /// Outside: the point looked at, the turn around the vertical, the height angle, the distance.
        var target = SIMD3<Float>(repeating: 0)
        var yaw: Float = 0
        var pitch: Float = 0
        var distance: Float = 3
        var maxDistance: Float = 30
        /// Inside: where the eye is and where it looks (turn and up/down angle).
        var eye = SIMD3<Float>(repeating: 0)
        var lookYaw: Float = 0
        var lookPitch: Float = 0

        static let worldUp = SIMD3<Float>(0, 1, 0)
        static let localFront = SIMD3<Float>(0, 0, -1)
        /// Outside, the camera keeps at least this far from the point it looks at; pinching further
        /// moves both forward.
        static let minDistance: Float = 0.3

        /// Puts the camera where the current viewpoint and its state say.
        func updateCamera() {
            guard let node = cameraNode else { return }
            switch viewpoint {
            case .outside:
                let flat = cos(pitch)
                let direction = SIMD3<Float>(flat * sin(yaw), sin(pitch), flat * cos(yaw))
                let position: SIMD3<Float> = target + direction * distance
                node.simdPosition = position
                node.simdLook(at: target, up: Self.worldUp, localFront: Self.localFront)
            case .inside:
                let flat = cos(lookPitch)
                let direction = SIMD3<Float>(-sin(lookYaw) * flat, sin(lookPitch), -cos(lookYaw) * flat)
                node.simdPosition = eye
                node.simdLook(at: eye + direction, up: Self.worldUp, localFront: Self.localFront)
            }
        }

        /// The camera's view direction flattened to the floor (walking direction).
        private func flatDirection(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let flat = SIMD3<Float>(v.x, 0, v.z)
            let length = simd_length(flat)
            return length > 1e-4 ? flat / length : SIMD3<Float>(0, 0, -1)
        }

        /// One finger: turn around the model (outside) or look around (inside).
        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let delta = recognizer.translation(in: view)
            recognizer.setTranslation(.zero, in: view)
            let dx = Float(delta.x)
            let dy = Float(delta.y)
            switch viewpoint {
            case .outside:
                yaw -= dx * 0.008
                pitch = min(max(pitch + dy * 0.008, -1.2), 1.45)
            case .inside:
                lookYaw += dx * 0.005
                lookPitch = min(max(lookPitch + dy * 0.005, -1.4), 1.4)
            }
            updateCamera()
        }

        /// Two fingers: slide the model (outside) or step sideways and up/down (inside).
        @objc func handleTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view, let node = cameraNode else { return }
            let delta = recognizer.translation(in: view)
            recognizer.setTranslation(.zero, in: view)
            let dx = Float(delta.x)
            let dy = Float(delta.y)
            switch viewpoint {
            case .outside:
                let k = distance * 0.0015
                let sideways: SIMD3<Float> = node.simdWorldRight * (-dx * k)
                let upwards: SIMD3<Float> = node.simdWorldUp * (dy * k)
                target += sideways + upwards
            case .inside:
                let right = flatDirection(node.simdWorldRight)
                let sideways: SIMD3<Float> = right * (-dx * 0.004)
                let upwards: SIMD3<Float> = Self.worldUp * (dy * 0.004)
                eye += sideways + upwards
            }
            updateCamera()
        }

        /// Pinch: come closer, then on into the room (outside), or walk forward and back (inside).
        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            guard let node = cameraNode else { return }
            let scale = Float(recognizer.scale)
            recognizer.scale = 1
            guard scale > 0.01 else { return }
            switch viewpoint {
            case .outside:
                let wanted = distance / scale
                if wanted < Self.minDistance {
                    // Closer than the minimum: carry the looked-at point forward, so the camera flies in.
                    let forward = node.simdWorldFront
                    target += forward * (max(distance, Self.minDistance) - wanted)
                    distance = Self.minDistance
                } else {
                    distance = min(wanted, maxDistance)
                }
            case .inside:
                let forward = flatDirection(node.simdWorldFront)
                eye += forward * ((scale - 1) * 3)
            }
            updateCamera()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Pinch and two-finger slide together; the one-finger turn stays on its own.
            let pair = [gestureRecognizer, otherGestureRecognizer]
            return pair.contains { $0 is UIPinchGestureRecognizer }
                && pair.contains { ($0 as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2 }
        }

        /// Hit-tests the tap against the mesh (front faces, nearest hit) and reports the point.
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let onTap,
                  let view = recognizer.view as? SCNView, let meshNode
            else { return }
            let options: [SCNHitTestOption: Any] = [
                .rootNode: meshNode,
                // Faces seen from behind are not drawn, so taps go through them like the eye does.
                .backFaceCulling: true,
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
        view.allowsCameraControl = false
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

        let coordinator = context.coordinator
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        let twoFingers = UIPanGestureRecognizer(target: coordinator,
                                                action: #selector(Coordinator.handleTwoFingerPan(_:)))
        twoFingers.minimumNumberOfTouches = 2
        twoFingers.maximumNumberOfTouches = 2
        twoFingers.delegate = coordinator
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = coordinator
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(twoFingers)
        view.addGestureRecognizer(pinch)

        coordinator.viewpoint = viewpoint
        configureCamera(in: view, coordinator: coordinator)
        rebuildIfNeeded(view: view, coordinator: context.coordinator)
        updateTapHandling(context.coordinator)
        updateMarkers(view: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.cameraMeshID != mesh.id || coordinator.viewpoint != viewpoint {
            coordinator.viewpoint = viewpoint
            configureCamera(in: view, coordinator: coordinator)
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

    /// Starts the current viewpoint afresh for this model: outside, looking down at it from a corner;
    /// inside, at eye height in the middle of the room.
    private func configureCamera(in view: SCNView, coordinator: Coordinator) {
        guard let scene = view.scene else { return }
        let c = mesh.center
        let s = mesh.size
        let radius = max(max(s.x, s.y), max(s.z, 0.5))

        let node: SCNNode
        if let existing = coordinator.cameraNode {
            node = existing
        } else {
            node = SCNNode()
            node.name = "camera"
            node.camera = SCNCamera()
            scene.rootNode.addChildNode(node)
            coordinator.cameraNode = node
        }
        node.camera?.zNear = 0.01
        node.camera?.zFar = Double(max(radius * 20, 10))
        node.camera?.fieldOfView = coordinator.viewpoint == .inside ? 75 : 60
        coordinator.cameraMeshID = mesh.id
        coordinator.maxDistance = radius * 6

        switch coordinator.viewpoint {
        case .outside:
            coordinator.target = c
            coordinator.yaw = .pi / 4
            coordinator.pitch = 0.8
            coordinator.distance = radius * 1.8
        case .inside:
            let floorY = c.y - s.y / 2
            let ceilingY = c.y + s.y / 2
            let height = s.y > 0.8 ? min(floorY + 1.5, ceilingY - 0.25) : c.y
            coordinator.eye = SIMD3<Float>(c.x, height, c.z)
            coordinator.lookYaw = 0
            coordinator.lookPitch = -0.1
        }
        coordinator.updateCamera()
        view.pointOfView = node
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

        let oriented = orientedByNormals(indices, positions: mesh.vertices, normals: mesh.normals)
        let geometry = SCNGeometry(
            sources: [
                floatSource(vertexData, .vertex, count: mesh.vertexCount, components: 3),
                floatSource(normalData, .normal, count: mesh.vertexCount, components: 3),
                floatSource(colorData, .color, count: mesh.vertexCount, components: 3),
            ],
            elements: [triangles(oriented)]
        )

        let material = SCNMaterial()
        // Photos already contain the room's lighting: show them unlit. Shade the flat palettes.
        material.lightingModel = options.colorMode.isPhotographic && mesh.hasPhotoColors ? .constant : .lambert
        // Front faces only (see-through from behind); the wireframe shows every edge.
        material.isDoubleSided = options.wireframe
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

        let oriented = orientedByNormals(indices, positions: textured.positions, normals: textured.normals)
        let geometry = SCNGeometry(
            sources: [
                floatSource(positionData, .vertex, count: count, components: 3),
                floatSource(normalData, .normal, count: count, components: 3),
                floatSource(uvData, .texcoord, count: count, components: 2),
            ],
            elements: [triangles(oriented)]
        )

        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = options.wireframe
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

    /// The triangles turned so their front is the side their vertex normals point to: the open side the
    /// scanner saw them from. Meshing leaves a few faces wound the other way, which would show as holes
    /// once back faces are hidden.
    static func orientedByNormals(_ indices: [UInt32], positions: [SIMD3<Float>],
                                  normals: [SIMD3<Float>]) -> [UInt32] {
        guard normals.count == positions.count else { return indices }
        var result = indices
        let count = positions.count
        var f = 0
        while f + 2 < result.count {
            let a = Int(result[f])
            let b = Int(result[f + 1])
            let c = Int(result[f + 2])
            if a < count, b < count, c < count {
                let origin = positions[a]
                let cross = simd_cross(positions[b] - origin, positions[c] - origin)
                let normal: SIMD3<Float> = normals[a] + normals[b] + normals[c]
                if simd_dot(cross, normal) < 0 {
                    result.swapAt(f + 1, f + 2)
                }
            }
            f += 3
        }
        return result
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
