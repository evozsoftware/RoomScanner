import SceneKit
import SwiftUI
import UIKit

struct MeshPreviewOptions: Equatable {
    var colorMode: MeshColorMode = .surface
    var hideCeiling = false
    var wireframe = false
}

/// SceneKit preview of a CapturedMesh with an orbit camera.
struct MeshPreview: UIViewRepresentable {
    let mesh: CapturedMesh
    let options: MeshPreviewOptions

    final class Coordinator {
        var meshNode: SCNNode?
        var lastOptions: MeshPreviewOptions?
        var meshID: UUID?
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

        configureCamera(in: view)
        rebuildIfNeeded(view: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        if context.coordinator.meshID != mesh.id {
            configureCamera(in: view)
        }
        rebuildIfNeeded(view: view, coordinator: context.coordinator)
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

        guard !mesh.isEmpty, let geometry = Self.makeGeometry(mesh: mesh, options: options) else { return }
        let node = SCNNode(geometry: geometry)
        view.scene?.rootNode.addChildNode(node)
        coordinator.meshNode = node
    }

    static func makeGeometry(mesh: CapturedMesh, options: MeshPreviewOptions) -> SCNGeometry? {
        let excluded: Set<SurfaceType> = options.hideCeiling ? [.ceiling] : []
        let indices = mesh.indices(excluding: excluded)
        guard !indices.isEmpty else { return nil }

        let stride = MemoryLayout<SIMD3<Float>>.stride
        let vertexData = mesh.vertices.withUnsafeBufferPointer { Data(buffer: $0) }
        let normalData = mesh.normals.withUnsafeBufferPointer { Data(buffer: $0) }
        // SceneKit treats vertex colors as linear, so sRGB photo colors are converted first.
        let colors = mesh.linearVertexColors(for: options.colorMode)
        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }

        func source(_ data: Data, _ semantic: SCNGeometrySource.Semantic) -> SCNGeometrySource {
            SCNGeometrySource(
                data: data,
                semantic: semantic,
                vectorCount: mesh.vertexCount,
                usesFloatComponents: true,
                componentsPerVector: 3,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: stride
            )
        }

        let indexData = indices.withUnsafeBufferPointer { Data(buffer: $0) }
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: indices.count / 3,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(
            sources: [source(vertexData, .vertex), source(normalData, .normal), source(colorData, .color)],
            elements: [element]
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
}
