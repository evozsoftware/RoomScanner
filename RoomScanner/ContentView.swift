import SwiftUI

struct ContentView: View {
    var body: some View {
        if ScanController.isLiDARSupported {
            ScanView()
        } else {
            LiDARRequiredView()
        }
    }
}

// MARK: - Capture mode

/// What the Start button captures.
enum CaptureMode: String, CaseIterable, Identifiable {
    /// LiDAR mesh with photo colors and texture.
    case mesh
    /// Apple RoomPlan: walls, doors, windows and furniture with their sizes.
    case floorPlan
    /// Apple Object Capture: a photogrammetry model of one object.
    case object

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mesh: return "3D scan"
        case .floorPlan: return "Floor plan"
        case .object: return "Object"
        }
    }

    var explanation: String {
        switch self {
        case .mesh:
            return "Builds a 3D mesh of everything the LiDAR sensor sees and textures it with photos taken "
                + "while you scan. Use it for a realistic model to view, measure, or export."
        case .floorPlan:
            return "Uses Apple RoomPlan to find walls, doors, windows, and furniture. You get a clean floor plan "
                + "with wall lengths and sizes, plus a simple 3D model of the room."
        case .object:
            return "Uses Apple Object Capture for one object (a shoe, a chair, a statue): you circle it while photos "
                + "are taken, then the iPhone builds a detailed, textured USDZ model."
        }
    }

    var steps: [String] {
        switch self {
        case .mesh:
            return [
                "Stand in the room and tap Start. Nothing is recorded before that.",
                "Walk slowly along the walls in one pass. Point the phone at walls, floor, ceiling, and furniture "
                    + "from 0.5–3 m away, and tilt it up to reach the tops of the walls.",
                "The colored overlay shows what is captured. Fill the gaps without sweeping over finished areas "
                    + "again, then tap Finish.",
            ]
        case .floorPlan:
            return [
                "Stand near a corner of the room and tap Start.",
                "Walk around and pan slowly across every wall, door, and window. RoomPlan covers each wall it "
                    + "finds with white lines and a white see-through layer; that is normal.",
                "Tap Done when the small model at the bottom shows every wall, wait for the 3D room, then open "
                    + "the floor plan.",
            ]
        case .object:
            return [
                "Put the object on a plain surface with room to walk around it, in even light.",
                "Tap Start, aim at the object, tap Detect object, and fit the box around it.",
                "Circle it slowly two or three times at different heights; then the model is built (a few minutes).",
            ]
        }
    }

    var startTitle: String {
        switch self {
        case .mesh: return "Start 3D scan"
        case .floorPlan: return "Start floor plan"
        case .object: return "Start object scan"
        }
    }
}

// MARK: - Scan screen

struct ScanView: View {
    @StateObject private var scanner = ScanController()
    @EnvironmentObject private var store: ScanStore
    @State private var result: CapturedMesh?
    @State private var isProcessing = false
    @State private var showLibrary = false
    @State private var showHelp = false
    @State private var showFloorPlan = false
    @State private var showObjectCapture = false
    @State private var showSettings = false
    @State private var confirmStartOver = false
    @AppStorage("captureMode") private var captureMode: CaptureMode = .mesh

    var body: some View {
        ZStack {
            ARViewContainer(controller: scanner)
                .ignoresSafeArea()
                .fullScreenCover(isPresented: $showFloorPlan, onDismiss: { scanner.unsuspend() }) {
                    FloorPlanFlowView()
                }
                .background {
                    Color.clear
                        .fullScreenCover(isPresented: $showObjectCapture, onDismiss: { scanner.unsuspend() }) {
                            ObjectCaptureFlowView()
                        }
                }

            VStack {
                topBar
                Spacer()
                if scanner.phase == .ready {
                    readyCard
                } else {
                    controlBar
                }
            }
            .padding()

            if isProcessing {
                processingOverlay
            }
        }
        .fullScreenCover(item: $result) { mesh in
            ResultView(
                mesh: mesh,
                capture: scanner.capture,
                mode: .afterScan(
                    onContinue: {
                        result = nil
                        scanner.resume()
                    },
                    onNewScan: {
                        result = nil
                        scanner.reset()
                    }
                )
            )
            .environmentObject(store)
        }
        .sheet(isPresented: $showLibrary) {
            LibraryView()
                .environmentObject(store)
        }
    }

    // MARK: Top

    private var topBar: some View {
        HStack(alignment: .top) {
            if scanner.phase != .ready {
                statusCard
            }
            Spacer()
            VStack(spacing: 8) {
                if scanner.phase == .ready {
                    iconButton("books.vertical", label: "Library", isOn: true) { showLibrary = true }
                    iconButton("gearshape", label: "Settings", isOn: true) { showSettings = true }
                } else {
                    iconButton("square.grid.3x3", label: "Overlay", isOn: scanner.showWireframe) {
                        scanner.showWireframe.toggle()
                    }
                    iconButton("cube.transparent", label: "Occlusion", isOn: scanner.occlusionEnabled) {
                        scanner.occlusionEnabled.toggle()
                    }
                }
                iconButton("questionmark.circle", label: "Help", isOn: true) { showHelp = true }
            }
        }
        .sheet(isPresented: $showHelp) {
            HelpView()
        }
        .sheet(isPresented: $showSettings) {
            ScanSettingsView()
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(scanner.trackingMessage)
                .font(.subheadline.weight(.semibold))
            Label("\(scanner.triangleCount.formatted()) triangles", systemImage: "cube")
            Label(photoLine, systemImage: "camera")
            Label("\(scanner.depthFrameCount) depth frames", systemImage: "square.3.layers.3d.down.right")
            if let hint = scanner.coverageHint {
                Label(hint.text, systemImage: hint.systemImage)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 230, alignment: .leading)
            }
            if let error = scanner.errorMessage {
                Text(error)
                    .foregroundStyle(.red)
            }
        }
        .font(.caption)
        .monospacedDigit()
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Bottom

    private var readyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Mode", selection: $captureMode) {
                ForEach(CaptureMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(captureMode.explanation)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(captureMode.steps.enumerated()), id: \.offset) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(item.offset + 1).")
                            .font(.footnote.bold())
                            .monospacedDigit()
                        Text(item.element)
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if captureMode == .floorPlan && !FloorPlanCapture.isSupported {
                Text("RoomPlan is not available on this device.")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if captureMode == .object && !ObjectCaptureModel.isSupported {
                Text("Object Capture is not available on this device.")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            Button(action: start) {
                Label(captureMode.startTitle, systemImage: "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!isModeSupported)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var controlBar: some View {
        HStack(spacing: 10) {
            barButton(scanner.phase == .paused ? "Resume" : "Pause",
                      systemImage: scanner.phase == .paused ? "play.fill" : "pause.fill") {
                if scanner.phase == .paused { scanner.resume() } else { scanner.pause() }
            }
            .buttonStyle(.bordered)

            barButton("Start over", systemImage: "arrow.counterclockwise", role: .destructive) {
                confirmStartOver = true
            }
            .buttonStyle(.bordered)

            barButton("Finish", systemImage: "checkmark") {
                finish()
            }
            .buttonStyle(.borderedProminent)
            .disabled(isProcessing)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .confirmationDialog("Discard this scan?", isPresented: $confirmStartOver, titleVisibility: .visible) {
            Button("Discard and start over", role: .destructive) { scanner.reset() }
            Button("Keep scanning", role: .cancel) {}
        } message: {
            Text("The mesh and photos captured so far will be deleted.")
        }
    }

    private var processingOverlay: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 12) {
                if let fraction = scanner.processingFraction {
                    ProgressView(value: fraction)
                        .frame(width: 220)
                } else {
                    ProgressView()
                        .controlSize(.large)
                }
                Text(scanner.processingMessage)
                    .font(.headline)
                    .monospacedDigit()
                Text("Aligning the photos, building the mesh, then texturing it. High and Fine mesh detail "
                     + "take longer.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 240)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    // MARK: Helpers

    private func iconButton(_ systemImage: String, label: String, isOn: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.title3)
                Text(label)
                    .font(.caption2)
            }
            .frame(width: 68, height: 52)
            .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityLabel(label)
    }

    private func barButton(_ title: String, systemImage: String, role: ButtonRole? = nil,
                           action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    /// "200 photos (12 MP), best of 336" once the cap is reached: new photos still come in and replace
    /// the ones that overlap most.
    private var photoLine: String {
        let kept = scanner.keyframeCount
        let taken = scanner.photosTaken
        if taken > kept {
            return "\(kept) photos (\(scanner.photoSource)), best of \(taken)"
        }
        return "\(kept) photos (\(scanner.photoSource))"
    }

    private var isModeSupported: Bool {
        switch captureMode {
        case .mesh: return true
        case .floorPlan: return FloorPlanCapture.isSupported
        case .object: return ObjectCaptureModel.isSupported
        }
    }

    private func start() {
        switch captureMode {
        case .mesh:
            scanner.start()
        case .floorPlan:
            scanner.suspend()
            showFloorPlan = true
        case .object:
            scanner.suspend()
            showObjectCapture = true
        }
    }

    private func finish() {
        guard !isProcessing else { return }
        isProcessing = true
        Task {
            let mesh = await scanner.finish()
            isProcessing = false
            result = mesh
        }
    }
}

// MARK: - No LiDAR

struct LiDARRequiredView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "sensor.tag.radiowaves.forward")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text("LiDAR required")
                .font(.title2.bold())
            Text("Room Scanner needs an iPhone or iPad with a LiDAR sensor (Pro models) to build a 3D mesh of your room.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(32)
    }
}
