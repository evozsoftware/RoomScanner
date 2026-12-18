import SwiftUI

/// Export options with explanations: which file format (and what it is for) and how much detail.
struct ExportSheet: View {
    let mesh: CapturedMesh
    let colorMode: MeshColorMode
    let onExport: (ExportFormat, ExportDetail) -> Void
    /// Makes a debug package instead (nil hides the option).
    var onDebugPackage: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @AppStorage("exportFormat") private var format: ExportFormat = .glb
    @AppStorage("exportDetail") private var detail: ExportDetail = .full

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(ExportFormat.available) { item in
                        formatRow(item)
                    }
                } header: {
                    Text("Format")
                } footer: {
                    Text("Colors: \(colorMode.title). The file uses the colors shown in the viewer (change them there) "
                         + "and always includes the ceiling.")
                }

                Section {
                    Picker("Detail", selection: $detail) {
                        ForEach(ExportDetail.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(detailSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("Detail")
                } footer: {
                    Text("Fewer triangles make smaller files that open faster on a PC. Corners, colors, and the "
                         + "texture are kept; flat areas lose the most triangles.")
                }

                Section {
                    Label("Saved to Files › On My iPhone › Room Scanner › Scans and listed in the Library. "
                          + "Use Share after the export to send it to your PC.", systemImage: "folder")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let onDebugPackage {
                    Section {
                        Button {
                            onDebugPackage()
                            dismiss()
                        } label: {
                            Label("Make debug package", systemImage: "ladybug")
                        }
                    } header: {
                        Text("Troubleshooting")
                    } footer: {
                        Text("One zip for checking a scan on a PC: the model, ARKit's mesh, small copies of the "
                             + "photos, depth maps, camera positions, and how the model was processed (about "
                             + "50–150 MB). It shows your room, so only share it with people you trust. A scan "
                             + "made by an older version gets the full details after Reprocess.")
                    }
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export") {
                        onExport(selectedFormat, detail)
                        dismiss()
                    }
                }
            }
        }
    }

    private func formatRow(_ item: ExportFormat) -> some View {
        Button {
            format = item
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title(for: colorMode))
                        .foregroundStyle(.primary)
                    Text(item.purpose(for: colorMode))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(item == selectedFormat ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
    }

    /// The stored choice, or GLB when this device cannot write it.
    private var selectedFormat: ExportFormat {
        ExportFormat.available.contains(format) ? format : .glb
    }

    private var detailSummary: String {
        let usesTexture = colorMode == .texture && mesh.textured != nil && selectedFormat != .ply
        let total = usesTexture ? (mesh.textured?.triangleCount ?? mesh.triangleCount) : mesh.triangleCount
        let kept = Int((Double(total) * Double(detail.ratio)).rounded())
        if detail == .full {
            return "\(detail.explanation) \(total.formatted()) triangles."
        }
        return "\(detail.explanation) About \(kept.formatted()) of \(total.formatted()) triangles."
    }
}
