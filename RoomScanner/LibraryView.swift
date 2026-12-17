import QuickLook
import SwiftUI

/// Saved scans (open / rename / delete) and exported files (share / rename / delete).
struct LibraryView: View {
    @EnvironmentObject private var store: ScanStore
    @Environment(\.dismiss) private var dismiss

    @State private var openedMesh: CapturedMesh?
    @State private var openedScan: SavedScan?
    @State private var loadingID: UUID?
    @State private var renameTarget: RenameTarget?
    @State private var renameText = ""
    @State private var captureToDelete: SavedScan?
    @State private var previewURL: URL?

    enum RenameTarget: Identifiable {
        case scan(SavedScan)
        case file(ExportedFile)

        var id: String {
            switch self {
            case .scan(let scan): return "scan-\(scan.id.uuidString)"
            case .file(let file): return "file-\(file.url.path)"
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.scans.isEmpty {
                        Text("No saved scans. After a scan, tap Save on the result screen.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.scans) { scan in
                        Button {
                            open(scan)
                        } label: {
                            scanRow(scan)
                        }
                        .foregroundStyle(.primary)
                        .disabled(loadingID != nil)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { store.delete(scan) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button { beginRename(.scan(scan), current: scan.name) } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            .tint(.orange)
                        }
                        .contextMenu {
                            Button { beginRename(.scan(scan), current: scan.name) } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            if scan.captureBytes != nil {
                                Button(role: .destructive) { captureToDelete = scan } label: {
                                    Label("Delete raw capture", systemImage: "archivebox")
                                }
                            }
                            Button(role: .destructive) { store.delete(scan) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("Saved scans")
                } footer: {
                    Text("Tap a scan to open it with its colors and texture, measure, or export again. "
                         + "Swipe left or press and hold to rename or delete. Scans with a raw capture can be "
                         + "reprocessed with other settings; press and hold to delete the raw capture and free space.")
                }

                Section {
                    if store.exports.isEmpty {
                        Text("No exported files yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.exports) { file in
                        fileRow(file)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if file.url.pathExtension.lowercased() == "usdz" {
                                    previewURL = file.url
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { store.delete(file) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    beginRename(.file(file), current: file.url.deletingPathExtension().lastPathComponent)
                                } label: {
                                    Label("Rename", systemImage: "pencil")
                                }
                                .tint(.orange)
                            }
                    }
                } header: {
                    Text("Exported files")
                } footer: {
                    Text("Tap the share icon to send a file, e.g. to your PC. Tap a USDZ file to view it in 3D "
                         + "or AR. Swipe left to rename or delete. "
                         + "Also visible in Files › On My iPhone › Room Scanner › Scans.")
                }
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { store.refresh() }
            .quickLookPreview($previewURL)
            .refreshable { store.refresh() }
            .alert("Rename",
                   isPresented: Binding(get: { renameTarget != nil },
                                        set: { if !$0 { renameTarget = nil } })) {
                TextField("Name", text: $renameText)
                Button("Save") { commitRename() }
                Button("Cancel", role: .cancel) { renameTarget = nil }
            }
            .fullScreenCover(item: $openedMesh) { mesh in
                if let scan = openedScan {
                    ResultView(mesh: mesh, capture: ScanStore.captureFolder(for: scan.id),
                               mode: .library(scan: scan, onClose: { openedMesh = nil }))
                        .environmentObject(store)
                }
            }
        }
        .confirmationDialog("Delete the raw capture?",
                            isPresented: Binding(get: { captureToDelete != nil },
                                                 set: { if !$0 { captureToDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete raw capture", role: .destructive) {
                if let scan = captureToDelete { store.deleteCapture(of: scan) }
                captureToDelete = nil
            }
            Button("Cancel", role: .cancel) { captureToDelete = nil }
        } message: {
            Text("The scan stays in the library, but it can no longer be reprocessed. This can't be undone.")
        }
        .alert("Library error",
               isPresented: Binding(get: { store.errorMessage != nil },
                                    set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    // MARK: - Rows

    private func scanRow(_ scan: SavedScan) -> some View {
        HStack {
            Image(systemName: "cube")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(scan.name).font(.body.weight(.medium))
                Text(scan.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(scan.triangleCount.formatted()) triangles · \(scan.sizeDescription)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if let bytes = scan.captureBytes {
                    Label("Raw capture · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))",
                          systemImage: "archivebox")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if loadingID == scan.id {
                ProgressView()
            } else {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func fileRow(_ file: ExportedFile) -> some View {
        HStack {
            Image(systemName: file.isDirectory ? "folder" : (file.url.pathExtension.lowercased() == "zip" ? "doc.zipper" : "doc"))
                .foregroundStyle(.secondary)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(ByteCountFormatter.string(fromByteCount: file.byteCount, countStyle: .file)) · \(file.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ShareLink(item: file.url) {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: - Actions

    private func open(_ scan: SavedScan) {
        guard loadingID == nil else { return }
        loadingID = scan.id
        Task {
            do {
                let mesh = try await store.loadMesh(for: scan)
                openedScan = scan
                openedMesh = mesh
            } catch {
                store.errorMessage = error.localizedDescription
            }
            loadingID = nil
        }
    }

    private func beginRename(_ target: RenameTarget, current: String) {
        renameText = current
        renameTarget = target
    }

    private func commitRename() {
        guard let target = renameTarget else { return }
        switch target {
        case .scan(let scan): store.rename(scan, to: renameText)
        case .file(let file): store.rename(file, to: renameText)
        }
        renameTarget = nil
    }
}
