import SwiftUI

/// Runs ScanProcessor.reprocess off the main thread and publishes its progress for the result screen.
@MainActor
final class ReprocessModel: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var message = ""
    @Published private(set) var fraction: Double?
    @Published var errorMessage: String?

    /// The new model, or nil when processing failed (see `errorMessage`).
    func run(_ capture: CaptureFolder, options: ProcessingOptions) async -> CapturedMesh? {
        guard !isRunning else { return nil }
        isRunning = true
        message = "Starting…"
        fraction = nil
        defer { isRunning = false }
        let report: ScanProcessor.Report = { [weak self] message, fraction in
            Task { @MainActor in
                self?.message = message
                self?.fraction = fraction
            }
        }
        do {
            return try await Task.detached(priority: .userInitiated) {
                try ScanProcessor.reprocess(capture, options: options, report: report)
            }.value
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

/// Picks the processing options for running a scan's raw capture through the pipeline again.
struct ReprocessSheet: View {
    let onStart: (ProcessingOptions) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var meshDetail = ScanSettings.meshDetail
    @State private var alignFrames = ScanSettings.alignFrames

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Builds the model again from the photos and depth frames saved with this scan. "
                         + "Nothing is scanned again; the current model is replaced when it's done.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Picker("Mesh detail", selection: $meshDetail) {
                        ForEach(MeshDetail.allCases) { detail in
                            Text(detail.title).tag(detail)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(meshDetail.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Mesh detail")
                }

                Section {
                    Toggle("Align photos and depth", isOn: $alignFrames)
                    Text("Matches every photo and depth frame to ARKit's mesh first, then lines the photos up "
                         + "with each other by what they show (shifting and slightly bending them), so texture "
                         + "edges line up and walls don't double where tracking drifted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } footer: {
                    Text("High and Fine take longer: from under a minute for a small room to a few minutes "
                         + "for a large one. Keep the app open while it runs.")
                }
            }
            .navigationTitle("Reprocess")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        let options = ProcessingOptions(meshDetail: meshDetail, alignFrames: alignFrames)
                        dismiss()
                        onStart(options)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// What processing did, as a compact list for the result screen.
struct ProcessingNotesView: View {
    let notes: [String]

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(notes.enumerated()), id: \.offset) { item in
                    Label(item.element, systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        } label: {
            Label("How this model was made", systemImage: "gearshape.2")
                .font(.footnote)
        }
    }
}
