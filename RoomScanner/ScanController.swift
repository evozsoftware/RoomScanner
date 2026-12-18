import ARKit
import AVFoundation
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

/// What the scan still lacks, shown on the status card while scanning.
enum CoverageHint: Equatable {
    case tiltUp
    case tiltDown
    case lookUpMore

    var text: String {
        switch self {
        case .tiltUp: return "Tilt the phone up: the tops of the walls and the ceiling aren't captured yet."
        case .tiltDown: return "Tilt the phone down: the floor isn't captured yet."
        case .lookUpMore:
            return "Look up more often: few photos show the tops of the walls, the corners and the ceiling."
        }
    }

    var systemImage: String {
        switch self {
        case .tiltUp, .lookUpMore: return "arrow.up.circle"
        case .tiltDown: return "arrow.down.circle"
        }
    }
}

/// Owns the AR session for the scan screen, tracks the live mesh anchors, picks camera keyframes
/// (12 MP stills or video frames) and records the depth-frame stream into the scan's capture folder.
@MainActor
final class ScanController: NSObject, ObservableObject, ARSessionDelegate {
    @Published private(set) var phase: ScanPhase = .ready
    @Published private(set) var trackingMessage = "Ready"
    @Published private(set) var chunkCount = 0
    @Published private(set) var triangleCount = 0
    @Published private(set) var keyframeCount = 0
    /// Photos taken in this scan; above `keyframeCount` once the cap is reached and new photos replace
    /// the most overlapping ones.
    @Published private(set) var photosTaken = 0
    @Published private(set) var depthFrameCount = 0
    /// What the photos are, for the status card ("12 MP", "video frames").
    @Published private(set) var photoSource = ""
    @Published private(set) var errorMessage: String?
    /// Shown in the processing overlay while Finish runs.
    @Published private(set) var processingMessage = "Building mesh…"
    @Published private(set) var processingFraction: Double?
    /// Set when the ceiling or the floor is still missing after a while of scanning.
    @Published private(set) var coverageHint: CoverageHint?

    @Published var showWireframe = true {
        didSet { applyViewOptions() }
    }

    @Published var occlusionEnabled = true {
        didSet { applyViewOptions() }
    }

    /// Live mesh chunks, keyed by anchor id.
    private(set) var meshAnchors: [UUID: ARMeshAnchor] = [:]

    /// Writes keyframes (photo + depth) for coloring and texturing the mesh at Finish.
    let recorder = KeyframeRecorder()
    /// Writes the depth-frame stream for the high-detail mesh and frame alignment.
    let depthRecorder = DepthFrameRecorder()
    /// The raw capture of the current scan (in tmp until it is saved with the scan).
    private(set) var capture = CaptureFolder.makeTemporary()

    private weak var arView: ARView?
    private var statsDirty = false
    private var statsTimer: Timer?
    private var lastKeyframe: CameraPose?
    private var previousFrame: CameraPose?
    private var lastDepthFrame: CameraPose?

    /// 12 MP stills for keyframes: from the setting, switched off after repeated failures.
    private var useHighRes = false
    private var highResInFlight = false
    private var highResFailures = 0
    private var lockWhiteBalance = false
    /// Gains locked at Start, restored on Resume so the whole scan has one color balance.
    private var whiteBalanceGains: AVCaptureDevice.WhiteBalanceGains?
    /// Bumped for every new capture, so a late 12 MP result of an old scan is dropped.
    private var captureGeneration = 0

    // Coverage hint.
    /// Seconds of scanning with normal tracking.
    private var scanTime: TimeInterval = 0
    /// Steepest the camera has looked up and down so far (sine of the angle to the horizon).
    private var highestLook: Float = -1
    private var lowestLook: Float = 1
    /// Seconds of scanning spent looking up by more than `upLook`.
    private var lookUpTime: TimeInterval = 0
    /// Ceiling and floor faces in ARKit's mesh; nil until counted, or when the mesh has no surface types.
    private var ceilingFaces: Int?
    private var floorFaces = 0
    /// The hint waits this long after Start, so it doesn't nag before the user got going.
    static let coverageHintDelay: TimeInterval = 15
    /// Fewer faces than this (about half a square meter) count as not captured.
    static let minCoverageFaces = 150
    /// Having looked up or down this steeply (sine of 45°) ends the hint even when ARKit found no ceiling
    /// or floor there, e.g. a ceiling out of the LiDAR's reach.
    static let steepLook: Float = 0.7
    /// Looking up by more than this (sine of 20°) counts as looking at the tops of the walls.
    static let upLook: Float = 0.34
    /// Less than this share of the scanning time spent looking up brings up "look up more often"; it
    /// goes away again at `lookUpEnough`.
    static let lookUpShare: Double = 0.08
    static let lookUpEnough: Double = 0.12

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

    /// Starts capturing: mesh reconstruction, keyframe photos and depth frames, from an empty scan.
    func start() {
        guard phase == .ready else { return }
        useHighRes = ScanSettings.highResPhotos
        lockWhiteBalance = ScanSettings.lockWhiteBalance
        highResFailures = 0
        // 12 MP stills are bigger and sharper, so fewer of them are kept.
        clearCapture(maxKeyframes: useHighRes ? 200 : 300)
        photoSource = useHighRes ? "12 MP" : "video frames"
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
        clearCapture(maxKeyframes: 300)
        CameraLock.unlock()
        runPreview(options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
    }

    /// Stops the camera, e.g. while another capture (RoomPlan, Object Capture) uses it.
    func suspend() {
        guard let arView else { return }
        if phase == .scanning {
            phase = .paused
            trackingMessage = "Paused"
        }
        arView.session.pause()
        CameraLock.unlock()
    }

    /// Restarts the camera after `suspend()`: the preview when ready, otherwise stays paused.
    func unsuspend() {
        guard phase == .ready else { return }
        runPreview(options: [])
    }

    /// Starts a new, empty capture folder and deletes the previous one once its writes are done.
    private func clearCapture(maxKeyframes: Int) {
        meshAnchors.removeAll()
        let old = capture
        capture = CaptureFolder.makeTemporary()
        captureGeneration += 1
        highResInFlight = false
        whiteBalanceGains = nil
        recorder.reset(folder: capture.keyframesFolder, maxKeyframes: maxKeyframes)
        depthRecorder.reset(fileURL: capture.depthFramesURL)
        lastKeyframe = nil
        previousFrame = nil
        lastDepthFrame = nil
        keyframeCount = 0
        photosTaken = 0
        depthFrameCount = 0
        scanTime = 0
        highestLook = -1
        lowestLook = 1
        lookUpTime = 0
        ceilingFaces = nil
        floorFaces = 0
        coverageHint = nil
        statsDirty = true
        refreshStats()

        let recorder = self.recorder
        let depthRecorder = self.depthRecorder
        Task.detached(priority: .utility) {
            await recorder.drain()
            await depthRecorder.drain()
            try? FileManager.default.removeItem(at: old.url)
        }
    }

    /// Pauses the session, then builds the model off the main thread: ARKit's mesh (or the fused
    /// high-detail mesh), aligned photos, colors, and texture. Progress goes to `processingMessage` /
    /// `processingFraction`.
    func finish() async -> CapturedMesh {
        pause()
        processingMessage = "Building mesh…"
        processingFraction = nil
        // A 12 MP still may still be on its way (up to about 1.5 s).
        for _ in 0..<30 where highResInFlight {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let anchors = Array(meshAnchors.values)
        let keyframes = await recorder.keyframes()
        await depthRecorder.drain()
        let capture = self.capture
        let options = ScanSettings.processingOptions
        let report: ScanProcessor.Report = { [weak self] message, fraction in
            Task { @MainActor in
                self?.processingMessage = message
                self?.processingFraction = fraction
            }
        }
        return await Task.detached(priority: .userInitiated) {
            ScanProcessor.process(anchors: anchors, keyframes: keyframes, capture: capture,
                                  options: options, report: report)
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
        if useHighRes {
            Self.useHighResVideoFormat(config)
        }
        return config
    }

    /// Tracking only, for the camera preview before Start. With 12 MP photos on, it already runs the
    /// camera mode the scan uses, so Start doesn't have to switch modes.
    private func makePreviewConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.environmentTexturing = .none
        if ScanSettings.highResPhotos {
            Self.useHighResVideoFormat(config)
        }
        return config
    }

    /// `captureHighResolutionFrame` only delivers full 12 MP stills in the camera mode ARKit recommends
    /// for it; in the default mode the stills are binned to 2016×1512 (3 MP).
    private static func useHighResVideoFormat(_ config: ARWorldTrackingConfiguration) {
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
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
        if lockWhiteBalance {
            scheduleWhiteBalanceLock()
        }
    }

    /// Locks white balance shortly after the session (re)starts the camera: at the current automatic
    /// value on Start, at the same gains as before on Resume.
    private func scheduleWhiteBalanceLock() {
        let generation = captureGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.phase == .scanning, self.captureGeneration == generation else { return }
                if let gains = CameraLock.lockWhiteBalance(at: self.whiteBalanceGains) {
                    self.whiteBalanceGains = gains
                }
            }
        }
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
        let taken = recorder.writtenCount
        if taken != photosTaken { photosTaken = taken }
        let depthFrames = depthRecorder.count
        if depthFrames != depthFrameCount { depthFrameCount = depthFrames }
        if statsDirty {
            statsDirty = false
            chunkCount = meshAnchors.count
            triangleCount = meshAnchors.values.reduce(0) { $0 + $1.geometry.faces.count }
            if phase == .scanning && scanTime >= Self.coverageHintDelay {
                countCoverage()
            }
        }
        updateCoverageHint()
    }

    // MARK: - Coverage hint

    /// Counts the ceiling and floor faces in ARKit's mesh (its surface types).
    private func countCoverage() {
        let ceilingValue = UInt8(SurfaceType.ceiling.rawValue)
        let floorValue = UInt8(SurfaceType.floor.rawValue)
        var ceiling = 0
        var floor = 0
        var classified = false
        for anchor in meshAnchors.values {
            guard let source = anchor.geometry.classification else { continue }
            classified = true
            let pointer = UnsafeRawPointer(source.buffer.contents())
            let offset = source.offset
            let stride = source.stride
            for f in 0..<source.count {
                let value = pointer.load(fromByteOffset: offset + stride * f, as: UInt8.self)
                if value == ceilingValue {
                    ceiling += 1
                } else if value == floorValue {
                    floor += 1
                }
            }
        }
        ceilingFaces = classified ? ceiling : nil
        floorFaces = floor
    }

    /// Ceiling first (the tops of the walls come with it), then floor, then too little time spent looking
    /// up (high walls and upper corners end up missing or blurry even when some ceiling was captured);
    /// nothing while paused, in the first seconds, or after the user has looked steeply that way.
    private func updateCoverageHint() {
        var hint: CoverageHint?
        if phase == .scanning, scanTime >= Self.coverageHintDelay {
            if let ceilingFaces, ceilingFaces < Self.minCoverageFaces, highestLook < Self.steepLook {
                hint = .tiltUp
            } else if ceilingFaces != nil, floorFaces < Self.minCoverageFaces, lowestLook > -Self.steepLook {
                hint = .tiltDown
            } else {
                let share = lookUpTime / max(scanTime, 1)
                let limit = coverageHint == .lookUpMore ? Self.lookUpEnough : Self.lookUpShare
                if share < limit {
                    hint = .lookUpMore
                }
            }
        }
        if hint != coverageHint {
            coverageHint = hint
        }
    }

    // MARK: - Keyframes and depth frames

    /// Called for every camera frame (60 Hz on the main queue), so it stays cheap: it copies the small
    /// depth maps and hands pixel buffers to the recorders only when a frame is due.
    private func handleFrame(_ frame: ARFrame) {
        let camera = frame.camera
        let pose = CameraPose(time: frame.timestamp, transform: camera.transform)
        let previous = previousFrame
        previousFrame = pose
        guard phase == .scanning, case .normal = camera.trackingState else { return }

        // For the coverage hint: scanning time and how steeply the phone has looked up and down.
        let look = pose.forward.y
        if let previous {
            let step = min(max(pose.time - previous.time, 0), 0.25)
            scanTime += step
            if look > Self.upLook {
                lookUpTime += step
            }
        }
        if look > highestLook { highestLook = look }
        if look < lowestLook { lowestLook = look }

        recordDepthFrameIfDue(frame, pose: pose)

        guard !highResInFlight, !recorder.isBusy,
              let blur = keyframeBlur(pose, previous: previous, camera: camera),
              let depth = Self.depthMap(of: frame)
        else { return }

        if useHighRes, let session = arView?.session {
            requestHighResKeyframe(session: session, pose: pose, depth: depth, blur: blur,
                                   exposure: camera.exposureDuration, fx: camera.intrinsics[0][0])
            return
        }
        let capture = KeyframeCapture(
            image: frame.capturedImage,
            cameraTransform: camera.transform,
            intrinsics: camera.intrinsics,
            imageWidth: Int(camera.imageResolution.width),
            imageHeight: Int(camera.imageResolution.height),
            timestamp: frame.timestamp,
            motionBlur: blur,
            depth: depth,
            isHighResolution: false
        )
        if recorder.submit(capture) {
            lastKeyframe = pose
        }
    }

    /// The frame's LiDAR depth and confidence, copied, with the frame's camera.
    private static func depthMap(of frame: ARFrame) -> DepthMap? {
        guard let sceneDepth = frame.sceneDepth else { return nil }
        let camera = frame.camera
        return DepthMap.capture(depth: sceneDepth.depthMap, confidence: sceneDepth.confidenceMap,
                                transform: camera.transform, intrinsics: camera.intrinsics,
                                imageWidth: Int(camera.imageResolution.width),
                                imageHeight: Int(camera.imageResolution.height),
                                timestamp: frame.timestamp)
    }

    /// Asks ARKit for a 12 MP still. The depth map comes from the video frame that triggered it (with
    /// that frame's pose). After three failures in a row the scan falls back to video frames.
    private func requestHighResKeyframe(session: ARSession, pose: CameraPose, depth: DepthMap, blur: Float,
                                        exposure: TimeInterval, fx: Float) {
        highResInFlight = true
        let previousKeyframe = lastKeyframe
        lastKeyframe = pose
        let generation = captureGeneration
        session.captureHighResolutionFrame { [weak self] frame, _ in
            let controller = self
            // Copy what the keyframe needs right here; the ARFrame itself is not kept.
            let capture: KeyframeCapture? = frame.map { (frame: ARFrame) -> KeyframeCapture in
                let camera = frame.camera
                let exposureScale = Float(camera.exposureDuration / max(exposure, 0.0001))
                let resolutionScale = camera.intrinsics[0][0] / max(fx, 1)
                return KeyframeCapture(
                    image: frame.capturedImage,
                    cameraTransform: camera.transform,
                    intrinsics: camera.intrinsics,
                    imageWidth: Int(camera.imageResolution.width),
                    imageHeight: Int(camera.imageResolution.height),
                    timestamp: frame.timestamp,
                    motionBlur: blur * exposureScale * resolutionScale,
                    depth: depth,
                    isHighResolution: true
                )
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    controller?.finishHighResKeyframe(capture, generation: generation, previous: previousKeyframe)
                }
            }
        }
    }

    private func finishHighResKeyframe(_ capture: KeyframeCapture?, generation: Int, previous: CameraPose?) {
        guard generation == captureGeneration else { return }
        highResInFlight = false
        guard let capture else {
            highResFailures += 1
            lastKeyframe = previous
            if highResFailures >= 3 {
                useHighRes = false
                photoSource = "video frames (12 MP failed)"
            }
            return
        }
        highResFailures = 0
        let source = capture.imageWidth >= 3000
            ? "12 MP"
            : "\(capture.imageWidth)×\(capture.imageHeight) stills (no 12 MP on this phone)"
        if source != photoSource {
            photoSource = source
        }
        if !recorder.submit(capture) {
            lastKeyframe = previous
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

    /// Depth frames: every 0.2 s while the phone moves at least 2 cm or turns 2°, spaced out as the
    /// stream grows so a long scan stays within the recorder's cap.
    private func recordDepthFrameIfDue(_ frame: ARFrame, pose: CameraPose) {
        let interval = 0.2 * (1 + Double(depthRecorder.count) / 600)
        if let last = lastDepthFrame {
            guard pose.time - last.time >= interval else { return }
            let moved = simd_distance(pose.position, last.position)
            let turned = Self.angle(pose.forward, last.forward)
            guard moved >= 0.02 || turned >= Self.radians(2) else { return }
        }
        guard !depthRecorder.isBusy, let map = Self.depthMap(of: frame) else { return }
        if depthRecorder.submit(map) {
            lastDepthFrame = pose
        }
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
