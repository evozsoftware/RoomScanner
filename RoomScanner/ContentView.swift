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

// MARK: - Scan screen

struct ScanView: View {
    @StateObject private var scanner = ScanController()
    @EnvironmentObject private var store: ScanStore
    @State private var result: CapturedMesh?
    @State private var isProcessing = false
    @State private var showLibrary = false

    var body: some View {
        ZStack {
            ARViewContainer(controller: scanner)
                .ignoresSafeArea()

            VStack {
                topBar
                Spacer()
                bottomBar
            }
            .padding()

            if isProcessing {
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
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
        .fullScreenCover(item: $result) { mesh in
            ResultView(
                mesh: mesh,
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

    private var topBar: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(scanner.trackingMessage)
                    .font(.subheadline.weight(.semibold))
                Text("\(scanner.chunkCount) chunks · \(scanner.triangleCount.formatted()) triangles")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text("\(scanner.keyframeCount) photos for color")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if let error = scanner.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))

            Spacer()

            VStack(spacing: 8) {
                toggleButton(
                    systemImage: "books.vertical",
                    isOn: true,
                    label: "Library"
                ) { showLibrary = true }
                toggleButton(
                    systemImage: "square.grid.3x3",
                    isOn: scanner.showWireframe,
                    label: "Mesh"
                ) { scanner.showWireframe.toggle() }
                toggleButton(
                    systemImage: "cube.transparent",
                    isOn: scanner.occlusionEnabled,
                    label: "Occlusion"
                ) { scanner.occlusionEnabled.toggle() }
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                if scanner.isPaused { scanner.resume() } else { scanner.pause() }
            } label: {
                Label(scanner.isPaused ? "Resume" : "Pause",
                      systemImage: scanner.isPaused ? "play.fill" : "pause.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button(role: .destructive) {
                scanner.reset()
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button {
                finish()
            } label: {
                Label("Finish", systemImage: "checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isProcessing)
        }
        .controlSize(.large)
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func toggleButton(systemImage: String, isOn: Bool, label: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.title3)
                Text(label)
                    .font(.caption2)
            }
            .frame(width: 64, height: 52)
            .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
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
