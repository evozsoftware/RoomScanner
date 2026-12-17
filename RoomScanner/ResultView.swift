import SwiftUI

struct ResultView: View {
    let mesh: CapturedMesh
    let onContinue: () -> Void
    let onNewScan: () -> Void

    @State private var options = MeshPreviewOptions()
    @StateObject private var exporter = ExportModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    MeshPreview(mesh: mesh, options: options)
                    if mesh.isEmpty {
                        Text("No mesh captured yet.\nContinue scanning and move around the room.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                panel
            }
            .navigationTitle("Scan Result")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ForEach(ExportFormat.available) { format in
                            Button(format.title) { exporter.export(mesh, format: format) }
                        }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.down")
                    }
                    .disabled(mesh.isEmpty || exporter.isExporting)
                }
            }
            .overlay {
                if exporter.isExporting {
                    VStack(spacing: 12) {
                        Text("Exporting…").font(.headline)
                        ProgressView(value: exporter.progress)
                            .frame(width: 200)
                        Text("\(Int(exporter.progress * 100))%")
                            .font(.caption)
                            .monospacedDigit()
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert("Export failed",
                   isPresented: Binding(get: { exporter.errorMessage != nil },
                                        set: { if !$0 { exporter.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(exporter.errorMessage ?? "")
            }
        }
    }

    // MARK: - Bottom panel

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            stats

            HStack {
                Toggle("Colors", isOn: $options.colorBySurface)
                Toggle("Hide ceiling", isOn: $options.hideCeiling)
                Toggle("Wireframe", isOn: $options.wireframe)
            }
            .toggleStyle(.button)
            .font(.subheadline)

            if options.colorBySurface {
                legend
            }

            if let url = exporter.lastExport {
                HStack {
                    Image(systemName: "doc")
                    Text(url.lastPathComponent)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }

            HStack(spacing: 12) {
                Button(action: onContinue) {
                    Label("Continue scanning", systemImage: "camera.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive, action: onNewScan) {
                    Label("New scan", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .padding()
        .background(.bar)
    }

    private var stats: some View {
        let s = mesh.size
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(mesh.vertexCount.formatted()) vertices · \(mesh.triangleCount.formatted()) triangles")
            Text(String(format: "W %.2f m × D %.2f m × H %.2f m", s.x, s.z, s.y))
        }
        .font(.footnote)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private var legend: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4), spacing: 6) {
            ForEach(SurfaceType.allCases) { type in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(red: Double(type.color.x), green: Double(type.color.y), blue: Double(type.color.z)))
                        .frame(width: 12, height: 12)
                    Text(type.name)
                        .font(.caption2)
                }
            }
        }
    }
}
