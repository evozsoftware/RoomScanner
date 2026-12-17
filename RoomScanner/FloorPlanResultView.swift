import RoomPlan
import SwiftUI

/// The floor plan of a RoomPlan capture: drawing, summary, every measured size, and export
/// (USDZ model, PNG plan, JSON data) to Documents/Scans.
struct FloorPlanResultView: View {
    let room: CapturedRoom
    let onDone: () -> Void
    private let plan: FloorPlan

    @State private var exported: [URL] = []
    @State private var isExporting = false
    @State private var errorMessage: String?

    init(room: CapturedRoom, onDone: @escaping () -> Void) {
        self.room = room
        self.onDone = onDone
        self.plan = FloorPlan(room: room)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    FloorPlanCanvas(plan: plan)
                        .frame(height: 330)
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                } footer: {
                    Text("Top view. Black: walls with their length, orange: doors, blue: windows, gray: furniture.")
                }

                Section("Summary") {
                    LabeledContent("Floor area", value: plan.floorArea.map { String(format: "%.1f m²", Double($0)) } ?? "–")
                    LabeledContent("Walls", value: "\(plan.walls.count), \(ScanMeasurement.format(plan.totalWallLength)) in total")
                    LabeledContent("Ceiling height", value: plan.ceilingHeight.map { ScanMeasurement.format($0) } ?? "–")
                    LabeledContent("Doors · windows · openings",
                                   value: "\(plan.doors.count) · \(plan.windows.count) · \(plan.openings.count)")
                }

                sizeSection("Walls", plan.walls, prefix: "Wall")
                sizeSection("Doors", plan.doors, prefix: "Door")
                sizeSection("Windows", plan.windows, prefix: "Window")
                sizeSection("Openings", plan.openings, prefix: "Opening")

                if !plan.items.isEmpty {
                    Section {
                        ForEach(plan.items) { item in
                            LabeledContent(item.name, value: "\(Self.format(item.size.x)) × \(Self.format(item.size.z)) × \(Self.format(item.size.y))")
                        }
                    } header: {
                        Text("Furniture")
                    } footer: {
                        Text("Width × depth × height.")
                    }
                }

                Section {
                    Button {
                        export()
                    } label: {
                        Label("Export plan, 3D model, and data", systemImage: "square.and.arrow.down")
                    }
                    .disabled(isExporting)

                    ForEach(exported, id: \.self) { url in
                        ShareLink(item: url) {
                            Label(url.lastPathComponent, systemImage: "square.and.arrow.up")
                        }
                    }
                } header: {
                    Text("Export")
                } footer: {
                    Text("Saved to Files › On My iPhone › Room Scanner › Scans: USDZ (3D model for Quick Look and AR), "
                         + "PNG (this floor plan), and JSON (all RoomPlan data).")
                }
            }
            .navigationTitle("Floor plan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
            .alert("Export failed",
                   isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    @ViewBuilder
    private func sizeSection(_ title: String, _ segments: [FloorPlan.Segment], prefix: String) -> some View {
        if !segments.isEmpty {
            Section {
                ForEach(segments) { segment in
                    LabeledContent("\(prefix) \(segment.id + 1)",
                                   value: "\(Self.format(segment.width)) × \(Self.format(segment.height))")
                }
            } header: {
                Text(title)
            } footer: {
                Text("Width × height.")
            }
        }
    }

    private static func format(_ meters: Float) -> String {
        String(format: "%.2f m", Double(meters))
    }

    // MARK: - Export

    private func export() {
        isExporting = true
        defer { isExporting = false }
        do {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let base = "FloorPlan-\(formatter.string(from: Date()))"
            let folder = try MeshExporter.scansDirectory()

            let usdz = folder.appendingPathComponent(base + ".usdz")
            try room.export(to: usdz, exportOptions: .parametric)

            let png = folder.appendingPathComponent(base + ".png")
            try renderPNG().write(to: png, options: .atomic)

            let json = folder.appendingPathComponent(base + ".json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(room).write(to: json, options: .atomic)

            exported = [usdz, png, json]
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func renderPNG() throws -> Data {
        let content = FloorPlanCanvas(plan: plan, ink: .black, labelSize: 30, lineScale: 2.5)
            .frame(width: 1600, height: 1600)
            .background(Color.white)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        guard let data = renderer.uiImage?.pngData() else { throw FloorPlanExportError.renderFailed }
        return data
    }
}

enum FloorPlanExportError: LocalizedError {
    case renderFailed

    var errorDescription: String? {
        "Could not draw the floor plan image."
    }
}
