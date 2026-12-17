import ARKit
import Combine
import RealityKit
import SwiftUI

/// Where the scan screen is: nothing is captured until the user taps Start.
enum ScanPhase: Equatable {
    /// Camera preview with tracking only: no mesh, no photos.
    case ready
    /// Building the mesh and taking photos.
    case scanning
    /// Session paused; the capture so far is kept.
    case paused
}

/// Owns the AR session for the scan screen, tracks the live mesh anchors and picks camera
/// keyframes for photo coloring.
@MainActor
final class ScanController: NSObject, ObservableObject, ARSessionDelegate {
    @Published private(set) var phase: ScanPhase = .ready
    @Published private(set) var trackingMessage = "Ready"
    @Published private(set) var chunkCount = 0
    @Published private(set) var triangleCount = 0
    @Published private(set) var keyframeCount = 0
    @Published private(set) var errorMessage: String?
    /// Shown in the processing overlay while Finish runs.
    @Published private(set) var processingMessage = "Building mesh…"
    @Published private(set) var processingFraction: Double?

    @Published var showWireframe = true {
        didSet { applyViewOptions() }
    }

    @Published var occlusionEnabled = true {
        didSet { applyViewOptions() }
    }

    /// Live mesh chunks, keyed by anchor id.
    private(set) var meshAnchors: [UUID: ARMeshAnchor] = [:]

    /// Writes keyframes (photo + depth) for coloring the mesh at Finish.
    let recorder = KeyframeRecorder()

    private weak var arView: ARView?
    private var statsDirty = false
    private var statsTimer: Timer?
    private var lastKeyframe: CameraPose?
    private var previousFrame: CameraPose?

    private struct CameraPose {
        let time: TimeInterval
        let transform: simd_float4x4

        var position: SIMD3<Float> {
            SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
        }

        var forward: SIMD3<Float> {
            -SIMD3<Float>(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
        }
    }

    nonisolated static var isLiDARSupported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    override init() {
        super.init()
    }

    // MARK: - Lifecycle

    /// Shows the camera preview (no capture) until `start()`.
    func attach(_ view: ARView) {
        arView = view
        view.session.delegate = self
        applyViewOptions()
        startStatsTimer()
        runPreview(options: [.resetTracking, .removeExistingAnchors])
    }

    /// Starts capturing: mesh reconstruction and keyframe photos, from an empty scan.
    func start() {
        guard phase == .ready else { return }
        clearCapture()
        runScanning(options: [.removeExistingAnchors, .resetSceneReconstruction])
    }

    func pause() {
        guard let arView, phase == .scanning else { return }
        arView.session.pause()
        phase = .paused
        trackingMessage = "Paused"
    }

    func resume() {
        guard phase == .paused else { return }
        runScanning(options: [])
    }

    /// Discards the capture and goes back to the ready state (camera preview, waiting for Start).
    func reset() {
        clearCapture()
        runPreview(options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
    }

    /// Stops the camera, e.g. while another AR experience (RoomPlan) uses it.
    func suspend() {
        guard let arView else { return }
        if phase == .scanning {
            phase = .paused
            trackingMessage = "Paused"
        }
        arView.session.pause()
    }

    /// Restarts the camera after `suspend()`: the preview when ready, otherwise stays paused.
    func unsuspend() {
        guard phase == .ready else { return }
        runPreview(options: [])
    }

    private func clearCapture() {
        meshAnchors.removeAll()
        recorder.reset()
        lastKeyframe = nil
        previousFrame = nil
        keyframeCount = 0
        statsDirty = true
        refreshStats()
    }

    /// Pauses the session, then merges the mesh anchors and colors them from the keyframes off the
    /// main thread. Progress goes to `processingMessage` / `processingFraction`.
    func finish() async -> CapturedMesh {
        pause()
        processingMessage = "Building mesh…"
        processingFraction = nil
        let anchors = Array(meshAnchors.values)
        let keyframes = await recorder.keyframes()
        let report: ScanProcessor.Report = { [weak self] message, fraction in
            Task { @MainActor in
                self?.processingMessage = message
                self?.processingFraction = fraction
            }
        }
        return await Task.detached(priority: .userInitiated) {
            ScanProcessor.process(anchors: anchors, keyframes: keyframes, report: report)
        }.value
    }

    // MARK: - Session

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        config.environmentTexturing = .none
        return config
    }

    /// Tracking only, for the camera preview before Start.
    private func makePreviewConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.environmentTexturing = .none
        return config
    }

    private func runPreview(options: ARSession.RunOptions) {
        guard let arView else { return }
        arView.session.run(makePreviewConfiguration(), options: options)
        phase = .ready
        errorMessage = nil
        trackingMessage = "Ready"
    }

    private func runScanning(options: ARSession.RunOptions) {
        guard let arView else { return }
        arView.session.run(makeConfiguration(), options: options)
        phase = .scanning
        errorMessage = nil
        trackingMessage = "Initializing — move the phone slowly"
    }

    private func applyViewOptions() {
        guard let arView else { return }
        if showWireframe {
            arView.debugOptions.insert(.showSceneUnderstanding)
        } else {
            arView.debugOptions.remove(.showSceneUnderstanding)
        }
        if occlusionEnabled {
            arView.environment.sceneUnderstanding.options.insert(.occlusion)
        } else {
            arView.environment.sceneUnderstanding.options.remove(.occlusion)
        }
    }

    // MARK: - Stats (throttled to ~2 Hz)

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshStats()
            }
        }
    }

    private func refreshStats() {
        let photos = recorder.count
        if photos != keyframeCount { keyframeCount = photos }
        guard statsDirty else { return }
        statsDirty = false
        chunkCount = meshAnchors.count
        triangleCount = meshAnchors.values.reduce(0) { $0 + $1.geometry.faces.count }
    }

    // MARK: - Keyframes

    /// Called for every camera frame (60 Hz on the main queue), so it stays cheap: it only copies
    /// references to the frame's pixel buffers when a keyframe is due.
    private func handleFrame(_ frame: ARFrame) {
        let camera = frame.camera
        let pose = CameraPose(time: frame.timestamp, transform: camera.transform)
        let previous = previousFrame
        previousFrame = pose
        guard phase == .scanning, case .normal = camera.trackingState else { return }
        guard let blur = keyframeBlur(pose, previous: previous, camera: camera),
              !recorder.isBusy,
              let depth = frame.sceneDepth?.depthMap
        else { return }

        let capture = KeyframeCapture(
            image: frame.capturedImage,
            depth: depth,
            cameraTransform: camera.transform,
            intrinsics: camera.intrinsics,
            imageWidth: Int(camera.imageResolution.width),
            imageHeight: Int(camera.imageResolution.height),
            timestamp: frame.timestamp,
            motionBlur: blur
        )
        if recorder.submit(capture) {
            lastKeyframe = pose
        }
    }

    /// A keyframe is due at least 0.4 s and 15 cm or 12° after the last one (all three grow once there
    /// are more than 150, to stay near the cap) when the photo won't be strongly motion-blurred.
    /// Returns the estimated blur in pixels when it is due, nil otherwise.
    private func keyframeBlur(_ pose: CameraPose, previous: CameraPose?, camera: ARCamera) -> Float? {
        let scale = 1 + max(0, Float(recorder.count) - 150) / 150
        var waited = TimeInterval.infinity
        if let last = lastKeyframe {
            waited = pose.time - last.time
            guard waited >= 0.4 * Double(scale) else { return nil }
            let moved = simd_distance(pose.position, last.position)
            let turned = Self.angle(pose.forward, last.forward)
            guard moved >= 0.15 * scale || turned >= Self.radians(12) * scale else { return nil }
        }
        var blur: Float = 0
        if let previous, pose.time > previous.time {
            // Blur estimate in pixels: camera rotation plus translation (seen from ~2 m) during the exposure.
            let dt = Float(pose.time - previous.time)
            let angularSpeed = Self.angle(pose.forward, previous.forward) / dt
            let linearSpeed = simd_distance(pose.position, previous.position) / dt
            blur = (angularSpeed + linearSpeed / 2) * Float(camera.exposureDuration) * camera.intrinsics[0][0]
            let limit: Float = waited > 2 ? 24 : 8
            guard blur <= limit else { return nil }
        }
        return blur
    }

    private static func angle(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        atan2(simd_length(simd_cross(a, b)), simd_dot(a, b))
    }

    private static func radians(_ degrees: Float) -> Float {
        degrees * .pi / 180
    }

    // MARK: - Anchor bookkeeping

    private func handleAdded(_ anchors: [ARAnchor]) {
        guard phase != .ready else { return }
        for case let mesh as ARMeshAnchor in anchors {
            meshAnchors[mesh.identifier] = mesh
            statsDirty = true
        }
    }

    private func handleRemoved(_ anchors: [ARAnchor]) {
        for case let mesh as ARMeshAnchor in anchors {
            meshAnchors.removeValue(forKey: mesh.identifier)
            statsDirty = true
        }
    }

    private func handleTracking(_ state: ARCamera.TrackingState) {
        guard phase == .scanning else { return }
        trackingMessage = Self.message(for: state)
    }

    static func message(for state: ARCamera.TrackingState) -> String {
        switch state {
        case .notAvailable:
            return "Tracking unavailable"
        case .normal:
            return "Scanning — move slowly around the room"
        case .limited(let reason):
            switch reason {
            case .initializing:
                return "Initializing — move the phone slowly"
            case .excessiveMotion:
                return "Moving too fast — slow down"
            case .insufficientFeatures:
                return "Low detail — aim at textured surfaces or add light"
            case .relocalizing:
                return "Relocalizing…"
            @unknown default:
                return "Limited tracking"
            }
        }
    }

    // MARK: - ARSessionDelegate (callbacks arrive on the main queue)

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        MainActor.assumeIsolated { self.handleFrame(frame) }
    }

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        MainActor.assumeIsolated { self.handleAdded(anchors) }
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        MainActor.assumeIsolated { self.handleAdded(anchors) }
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        MainActor.assumeIsolated { self.handleRemoved(anchors) }
    }

    nonisolated func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let state = camera.trackingState
        MainActor.assumeIsolated { self.handleTracking(state) }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            self.errorMessage = message
            self.trackingMessage = "Session failed"
        }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        MainActor.assumeIsolated {
            if self.phase == .scanning { self.trackingMessage = "Interrupted" }
        }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        MainActor.assumeIsolated {
            if self.phase == .scanning { self.trackingMessage = "Resuming…" }
        }
    }
}
