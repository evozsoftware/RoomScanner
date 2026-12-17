import SwiftUI

/// Settings for 3D scans (gear button on the scan screen). Every control has a caption under it.
struct ScanSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ScanSettings.highResPhotosKey) private var highResPhotos = true
    @AppStorage(ScanSettings.lockWhiteBalanceKey) private var lockWhiteBalance = true
    @AppStorage(ScanSettings.meshDetailKey) private var meshDetail: MeshDetail = .high
    @AppStorage(ScanSettings.alignFramesKey) private var alignFrames = true
    @AppStorage(ScanSettings.keepRawCaptureKey) private var keepRawCapture = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("12 MP photos", isOn: $highResPhotos)
                        caption("Takes full-resolution 12 MP stills for the texture instead of 2 MP video frames. "
                                + "Sharper, mostly in small rooms and up close, but uses more storage. "
                                + "If the camera stutters, turn it off; the app also falls back to video frames by itself.")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Lock white balance", isOn: $lockWhiteBalance)
                        caption("Fixes the color balance when you tap Start, so all photos match and the texture "
                                + "has fewer color steps. Start in typical light for the room.")
                    }
                } header: {
                    Text("While scanning")
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Mesh detail")
                        Picker("Mesh detail", selection: $meshDetail) {
                            ForEach(MeshDetail.allCases) { detail in
                                Text(detail.title).tag(detail)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        caption(meshDetail.explanation)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Align photos and depth", isOn: $alignFrames)
                        caption("Snaps every photo and depth frame onto the mesh before texturing, which fixes "
                                + "small shifts from tracking drift: straighter texture edges and fewer double walls.")
                    }
                } header: {
                    Text("Processing at Finish")
                } footer: {
                    Text("Saved scans with their raw capture can be processed again later with other settings "
                         + "(Reprocess on the result screen).")
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Keep raw capture when saving", isOn: $keepRawCapture)
                        caption("Saves the photos, depth frames, and ARKit mesh with the scan so you can Reprocess "
                                + "it later. Typically 100–400 MB per scan; you can delete it in the Library.")
                    }
                } header: {
                    Text("Library")
                }
            }
            .navigationTitle("Scan settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
