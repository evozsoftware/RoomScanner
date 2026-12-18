import SwiftUI

struct ResultView: View {
    enum Mode {
        /// Shown right after a scan: can continue scanning, start over, or save to the library.
        case afterScan(onContinue: () -> Void, onNewScan: () -> Void)
        /// Opened from the library (already saved).
        case library(scan: SavedScan, onClose: () -> Void)
    }

    @State private var mesh: CapturedMesh
    /// The raw capture behind the mesh (photos, depth frames, ARKit mesh), when it is available.
    let capture: CaptureFolder?
    let mode: Mode
    /// The library entry of this model: the opened scan, or the one saved from here.
    @State private var savedScan: SavedScan?
    private let canReprocess: Bool
    @StateObject private var reprocessor = ReprocessModel()
    @State private var showReprocess = false

    @EnvironmentObject private var store: ScanStore
    @State private var options: MeshPreviewOptions
    @State private var viewpoint: MeshViewpoint = .outside
    @StateObject private var exporter = ExportModel()
    @State private var showSaveAlert = false
    @State private var saveName = ""
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var isMeasuring = false
    @State private var measurement = ScanMeasurement()
    @State private var showExport = false
    @State private var showHelp = false

    init(mesh: CapturedMesh, capture: CaptureFolder? = nil, mode: Mode) {
        _mesh = State(initialValue: mesh)
        self.capture = capture
        self.mode = mode
        canReprocess = capture?.isComplete ?? false
        if case .library(let scan, _) = mode {
            _savedScan = State(initialValue: scan)
        }
        _options = State(initialValue: MeshPreviewOptions(colorMode: mesh.defaultColorMode))
    }

    private var savedName: String? {
        if case .afterScan = mode { return savedScan?.name }
        return nil
    }

    /// Adds tapped points to the measurement while the measuring tool is on.
    private var tapHandler: ((SIMD3<Float>) -> Void)? {
        guard isMeasuring else { return nil }
        return { point in measurement.add(point) }
    }

    private var title: String {
        switch mode {
        case .afterScan: return "Scan Result"
        case .library(let scan, _): return savedScan?.name ?? scan.name
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    MeshPreview(mesh: mesh, options: options, viewpoint: viewpoint, measurement: measurement,
                                onTap: tapHandler)
                    if mesh.isEmpty {
                        Text("No mesh captured yet.\nContinue scanning and move around the room.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.8))
                    } else {
                        viewControls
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
                    case .afterScan(_, let onNewScan):
                        if savedName == nil {
                            Button {
                                saveName = ScanStore.defaultName()
                                showSaveAlert = true
                            } label: {
                                Label("Save", systemImage: "tray.and.arrow.down")
                            }
                            .disabled(mesh.isEmpty || isSaving || reprocessor.isRunning)
                        } else {
                            // Saved: the scan is in the library, so Done closes the result and gets the camera
                            // ready for the next scan (as New scan does).
                            Button(action: onNewScan) {
                                Label("Done", systemImage: "checkmark")
                            }
                            .disabled(reprocessor.isRunning || exporter.isExporting)
                        }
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
                    .disabled(mesh.isEmpty || exporter.isExporting || reprocessor.isRunning)
                }
            }
            .overlay {
                if reprocessor.isRunning {
                    VStack(spacing: 12) {
                        Text("Reprocessing…").font(.headline)
                        Text(reprocessor.message)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                        if let fraction = reprocessor.fraction {
                            ProgressView(value: fraction)
                                .frame(width: 220)
                        } else {
                            ProgressView()
                        }
                        Text("Keep the app open until it's done.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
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
            .alert("Reprocessing failed",
                   isPresented: Binding(get: { reprocessor.errorMessage != nil },
                                        set: { if !$0 { reprocessor.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(reprocessor.errorMessage ?? "")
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
            ExportSheet(mesh: mesh, colorMode: options.colorMode,
                        onExport: { format, detail in
                            exporter.export(mesh, format: format, colorMode: options.colorMode, detail: detail)
                        },
                        onDebugPackage: {
                            exporter.exportDebugPackage(mesh, capture: capture, name: savedScan?.name)
                        })
        }
        .sheet(isPresented: $showReprocess) {
            ReprocessSheet { processingOptions in
                reprocess(with: processingOptions)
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
                savedScan = scan
            } catch {
                saveError = error.localizedDescription
            }
            isSaving = false
        }
    }

    /// Builds the model again from the raw capture; a saved scan is updated in the library.
    private func reprocess(with processingOptions: ProcessingOptions) {
        guard let capture, !reprocessor.isRunning else { return }
        Task {
            guard let newMesh = await reprocessor.run(capture, options: processingOptions) else { return }
            isMeasuring = false
            measurement.clear()
            mesh = newMesh
            options.colorMode = newMesh.defaultColorMode
            if let scan = savedScan {
                do {
                    savedScan = try await store.replaceMesh(of: scan, with: newMesh)
                } catch {
                    saveError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - View controls

    /// Outside / Inside over the 3D view, with the gestures of the current one.
    private var viewControls: some View {
        VStack(spacing: 6) {
            Picker("View", selection: $viewpoint) {
                ForEach(MeshViewpoint.allCases) { point in
                    Text(point.title).tag(point)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 240)
            Text(viewpoint.gestures)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                .allowsHitTesting(false)
            Spacer()
        }
        .padding(8)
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

            if !mesh.processingNotes.isEmpty || canReprocess {
                HStack(alignment: .top) {
                    if !mesh.processingNotes.isEmpty {
                        ProcessingNotesView(notes: mesh.processingNotes)
                    } else {
                        Text("Saved with its raw capture: it can be built again with other settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if canReprocess {
                        Button {
                            showReprocess = true
                        } label: {
                            Label("Reprocess", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(reprocessor.isRunning || exporter.isExporting)
                    }
                }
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

                    Button(role: newScanRole, action: onNewScan) {
                        Label("New scan", systemImage: "plus")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)

                Text(leaveHint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.bar)
    }

    /// New scan throws an unsaved scan away (red); once it is saved, it just starts the next one.
    private var newScanRole: ButtonRole? {
        savedName == nil ? ButtonRole.destructive : nil
    }

    /// The caption under Continue and New scan: how to leave this screen.
    private var leaveHint: String {
        if savedName == nil {
            return "Save (top left) keeps this scan in the Library. Continue goes back to scanning and adds to "
                + "this scan. New scan discards it unless you saved it."
        }
        return "Done (✓, top left) closes this result; the scan stays in the Library. Continue goes back to "
            + "scanning and adds to it; New scan starts an empty one."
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
