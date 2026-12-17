import Foundation

/// Runs exports off the main thread and publishes progress / results to the UI.
@MainActor
final class ExportModel: ObservableObject {
    @Published private(set) var isExporting = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var lastExport: URL?
    @Published var errorMessage: String?
    /// Set when an export finished but differs from what was asked for (e.g. USDZ without texture).
    @Published var notice: String?

    func export(_ mesh: CapturedMesh, format: ExportFormat, colorMode: MeshColorMode, detail: ExportDetail) {
        guard !isExporting else { return }
        isExporting = true
        progress = 0

        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { [weak self] in
                    try MeshExporter.export(mesh, format: format, colorMode: colorMode, detail: detail) { value in
                        Task { @MainActor in self?.progress = value }
                    }
                }.value
                lastExport = result.url
                notice = result.note
            } catch {
                errorMessage = error.localizedDescription
            }
            isExporting = false
        }
    }
}
