import QuickLook
import RealityKit
import SwiftUI

/// Object mode: Apple's Object Capture. Photos are taken automatically while you circle an object, then
/// Apple's on-device photogrammetry builds a textured USDZ model (saved to Documents/Scans).
@MainActor
final class ObjectCaptureModel: ObservableObject {
    enum Phase: Equatable {
        case capturing
        case reconstructing(Double)
        case done(URL)
        case failed(String)
    }

    static var isSupported: Bool {
        ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported
    }

    @Published private(set) var phase: Phase = .capturing
    let session: ObjectCaptureSession
    private let workFolder: URL
    private var stateTask: Task<Void, Never>?
    private var photogrammetry: PhotogrammetrySession?
    private var started = false

    private var imagesFolder: URL { workFolder.appendingPathComponent("Images", isDirectory: true) }
    private var checkpointsFolder: URL { workFolder.appendingPathComponent("Checkpoints", isDirectory: true) }

    init() {
        session = ObjectCaptureSession()
        workFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObjectCapture", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func start() {
        guard !started else { return }
        started = true
        do {
            try FileManager.default.createDirectory(at: imagesFolder, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: checkpointsFolder, withIntermediateDirectories: true)
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }
        var configuration = ObjectCaptureSession.Configuration()
        configuration.checkpointDirectory = checkpointsFolder
        session.start(imagesDirectory: imagesFolder, configuration: configuration)
        let session = self.session
        stateTask = Task { [weak self] in
            for await state in session.stateUpdates {
                self?.handle(state)
            }
        }
    }

    /// Stops everything and deletes the photos (the finished model stays in Documents/Scans).
    func close() {
        stateTask?.cancel()
        stateTask = nil
        photogrammetry?.cancel()
        photogrammetry = nil
        if phase == .capturing {
            session.cancel()
        }
        removeWorkFolder()
    }

    private func handle(_ state: ObjectCaptureSession.CaptureState) {
        switch state {
        case .completed:
            guard phase == .capturing else { return }
            phase = .reconstructing(0)
            Task { await reconstruct() }
        case .failed(let error):
            if phase == .capturing {
                phase = .failed(error.localizedDescription)
            }
        default:
            break
        }
    }

    private func reconstruct() async {
        do {
            let output = try Self.outputURL()
            var configuration = PhotogrammetrySession.Configuration()
            configuration.checkpointDirectory = checkpointsFolder
            let photogrammetry = try PhotogrammetrySession(input: imagesFolder, configuration: configuration)
            self.photogrammetry = photogrammetry
            try photogrammetry.process(requests: [.modelFile(url: output, detail: .reduced)])
            for try await event in photogrammetry.outputs {
                switch event {
                case .requestProgress(_, let fraction):
                    if case .reconstructing = phase {
                        phase = .reconstructing(fraction)
                    }
                case .requestError(_, let error):
                    throw error
                case .processingCancelled:
                    if case .reconstructing = phase {
                        phase = .failed("Processing was cancelled.")
                    }
                default:
                    break
                }
            }
            if case .reconstructing = phase {
                phase = FileManager.default.fileExists(atPath: output.path)
                    ? .done(output)
                    : .failed("No model was produced. Try again with more photos from all sides.")
            }
        } catch {
            if case .reconstructing = phase {
                phase = .failed(error.localizedDescription)
            }
        }
        photogrammetry = nil
        removeWorkFolder()
    }

    private func removeWorkFolder() {
        let folder = workFolder
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Documents/Scans/Object-yyyyMMdd-HHmmss.usdz
    private static func outputURL() throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "Object-\(formatter.string(from: Date())).usdz"
        return try MeshExporter.scansDirectory().appendingPathComponent(name)
    }
}

/// Full-screen Object Capture: detect the object, circle it (up to three passes), then wait for the model.
struct ObjectCaptureFlowView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = ObjectCaptureModel()
    @State private var previewURL: URL?

    var body: some View {
        Group {
            switch model.phase {
            case .capturing:
                captureScreen
            case .reconstructing(let fraction):
                statusScreen {
                    ProgressView(value: fraction)
                        .frame(width: 240)
                    Text("Building the 3D model… \(Int(fraction * 100))%")
                        .font(.headline)
                        .monospacedDigit()
                    Text("Apple's photogrammetry runs on the iPhone and takes a few minutes. Keep the app open.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Cancel", role: .destructive) { close() }
                        .buttonStyle(.bordered)
                }
            case .done(let url):
                statusScreen {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.green)
                    Text("Model saved").font(.headline)
                    Text(url.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Find it in Library › Exported files and in the Files app (Room Scanner › Scans).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack {
                        Button {
                            previewURL = url
                        } label: {
                            Label("View", systemImage: "arkit")
                        }
                        .buttonStyle(.borderedProminent)
                        ShareLink(item: url) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                    }
                    Text("View opens the model in 3D and in AR (place it on a table to check its size).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Done") { close() }
                        .buttonStyle(.bordered)
                }
            case .failed(let message):
                statusScreen {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text("Object capture failed").font(.headline)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Close") { close() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .quickLookPreview($previewURL)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            model.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func close() {
        model.close()
        dismiss()
    }

    private func statusScreen<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 14) {
            content()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    // MARK: - Capture

    private var captureScreen: some View {
        ZStack {
            ObjectCaptureView(session: model.session)
                .ignoresSafeArea()

            VStack {
                HStack {
                    Button("Cancel") { close() }
                        .buttonStyle(.bordered)
                    Spacer()
                    if case .capturing = model.session.state {
                        Text("\(model.session.numberOfShotsTaken) photos")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule())
                    }
                }
                .padding()
                Spacer()
                controls
                    .padding()
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        let session = model.session
        switch session.state {
        case .initializing:
            card {
                ProgressView()
                Text("Starting the camera…").font(.footnote)
            }
        case .ready:
            card {
                Text("Put the object on a plain surface with space to walk around it. Aim at it, then tap "
                     + "Detect object.")
                    .font(.footnote)
                Button {
                    _ = session.startDetecting()
                } label: {
                    Label("Detect object", systemImage: "viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        case .detecting:
            card {
                Text("Drag the box edges so the box fits the object, then tap Start capture. Reset looks "
                     + "for the object again.")
                    .font(.footnote)
                HStack {
                    Button("Reset") { session.resetDetection() }
                        .buttonStyle(.bordered)
                    Button {
                        session.startCapturing()
                    } label: {
                        Label("Start capture", systemImage: "camera")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        case .capturing:
            if session.userCompletedScanPass {
                card {
                    Text("Pass complete").font(.headline)
                    Text("Another pass circles the object again at a different height (best: low, middle, high). "
                         + "Flip lets you turn the object over to capture its bottom. Finish builds the model "
                         + "from the photos so far.")
                        .font(.footnote)
                    HStack {
                        Button("Another pass") { session.beginNewScanPass() }
                            .buttonStyle(.bordered)
                        Button("Flip") { session.beginNewScanPassAfterFlip() }
                            .buttonStyle(.bordered)
                        Button("Finish") { session.finish() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else {
                card {
                    Text("Walk slowly around the object, keeping it in the frame. Photos are taken "
                         + "automatically; the ring fills as you go.")
                        .font(.footnote)
                    Button {
                        session.finish()
                    } label: {
                        Label("Finish now", systemImage: "checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(session.numberOfShotsTaken < 20)
                    Text("Finish now builds the model from the photos so far (at least 20).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        case .finishing:
            card {
                ProgressView()
                Text("Saving photos…").font(.footnote)
            }
        case .completed:
            card {
                ProgressView()
                Text("Starting the model build…").font(.footnote)
            }
        case .failed(let error):
            card {
                Text(error.localizedDescription)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        @unknown default:
            EmptyView()
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
