import SwiftUI

struct ResultView: View {
    enum Mode {
        /// Shown right after a scan: can continue scanning, start over, or save to the library.
        case afterScan(onContinue: () -> Void, onNewScan: () -> Void)
        /// Opened from the library (already saved).
        case library(title: String, onClose: () -> Void)
    }

    let mesh: CapturedMesh
    /// The raw capture behind the mesh (photos, depth frames, ARKit mesh), when it is available.
    let capture: CaptureFolder?
    let mode: Mode

    @EnvironmentObject private var store: ScanStore
    @State private var options: MeshPreviewOptions
    @StateObject private var exporter = ExportModel()
    @State private var showSaveAlert = false
    @State private var saveName = ""
    @State private var savedName: String?
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var isMeasuring = false
    @State private var measurement = ScanMeasurement()
    @State private var showExport = false
    @State private var showHelp = false

    init(mesh: CapturedMesh, capture: CaptureFolder? = nil, mode: Mode) {
        self.mesh = mesh
        self.capture = capture
        self.mode = mode
        _options = State(initialValue: MeshPreviewOptions(colorMode: mesh.defaultColorMode))
    }

    /// Adds tapped points to the measurement while the measuring tool is on.
    private var tapHandler: ((SIMD3<Float>) -> Void)? {
        guard isMeasuring else { return nil }
        return { point in measurement.add(point) }
    }

    private var title: String {
        switch mode {
        case .afterScan: return "Scan Result"
        case .library(let title, _): return title
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    MeshPreview(mesh: mesh, options: options, measurement: measurement, onTap: tapHandler)
                    if mesh.isEmpty {
                        Text("No mesh captured yet.\nContinue scanning and move around the room.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                .alert("Export note",
                       isPresented: Binding(get: { exporter.notice != nil },
                                            set: { if !$0 { exporter.notice = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(exporter.notice ?? "")
                }
                panel
            }
            .sheet(isPresented: $showHelp) {
                HelpView()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    switch mode {
                    case .afterScan:
                        Button {
                            saveName = ScanStore.defaultName()
                            showSaveAlert = true
                        } label: {
                            Label(savedName == nil ? "Save" : "Saved", systemImage: savedName == nil ? "tray.and.arrow.down" : "checkmark")
                        }
                        .disabled(mesh.isEmpty || isSaving || savedName != nil)
                    case .library(_, let onClose):
                        Button("Close", action: onClose)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showHelp = true
                    } label: {
                        Label("Help", systemImage: "questionmark.circle")
                    }
                    Button {
                        showExport = true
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
        .sheet(isPresented: $showExport) {
            ExportSheet(mesh: mesh, colorMode: options.colorMode) { format, detail in
                exporter.export(mesh, format: format, colorMode: options.colorMode, detail: detail)
            }
        }
        .alert("Save to library", isPresented: $showSaveAlert) {
            TextField("Name", text: $saveName)
            Button("Save") { save() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        let name = saveName
        let keptCapture = ScanSettings.keepRawCapture ? capture : nil
        Task {
            do {
                let scan = try await store.save(mesh, name: name, capture: keptCapture)
                savedName = scan.name
            } catch {
                saveError = error.localizedDescription
            }
            isSaving = false
        }
    }

    // MARK: - Bottom panel

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            stats
                .alert("Save failed",
                       isPresented: Binding(get: { saveError != nil },
                                            set: { if !$0 { saveError = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(saveError ?? "")
                }

            if let savedName {
                Label("Saved to library as “\(savedName)”", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            Picker("Colors", selection: $options.colorMode) {
                ForEach(mesh.availableColorModes) { colorMode in
                    Text(colorMode.title).tag(colorMode)
                }
            }
            .pickerStyle(.segmented)

            Text(options.colorMode.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Toggle("Hide ceiling", isOn: $options.hideCeiling)
                Toggle("Wireframe", isOn: $options.wireframe)
                Toggle(isOn: $isMeasuring) {
                    Label("Measure", systemImage: "ruler")
                }
                .disabled(mesh.isEmpty)
            }
            .toggleStyle(.button)
            .font(.subheadline)
            .onChange(of: isMeasuring) { _, isOn in
                if !isOn { measurement.clear() }
            }

            if isMeasuring {
                MeasurementBar(measurement: measurement) {
                    measurement.clear()
                }
            }

            if options.colorMode == .surface {
                legend
            }

            if let url = exporter.lastExport {
                HStack {
                    Image(systemName: url.pathExtension.lowercased() == "zip" ? "doc.zipper" : "doc")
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

            if case .afterScan(let onContinue, let onNewScan) = mode {
                HStack(spacing: 12) {
                    Button(action: onContinue) {
                        Label("Continue", systemImage: "camera.viewfinder")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button(role: .destructive, action: onNewScan) {
                        Label("New scan", systemImage: "plus")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)

                Text("Continue goes back to scanning and adds to this scan. New scan discards it unless you saved it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.bar)
    }

    private var stats: some View {
        let s = mesh.size
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(mesh.vertexCount.formatted()) vertices · \(mesh.triangleCount.formatted()) triangles")
            Text(String(format: "W %.2f m × D %.2f m × H %.2f m", s.x, s.z, s.y))
            if let textured = mesh.textured {
                let bytes = ByteCountFormatter.string(fromByteCount: Int64(textured.atlasJPEG.count), countStyle: .file)
                Text("Texture \(textured.atlasWidth) × \(textured.atlasHeight) px · \(bytes)")
            }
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
