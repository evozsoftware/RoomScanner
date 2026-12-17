import SwiftUI

/// "How it works": scanning tips and what every mode, toggle, and export format does.
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("3D scan") {
                    HelpRow("record.circle", "Start",
                            "Nothing is recorded until you tap Start. Before that the camera only shows a preview.")
                    HelpRow("figure.walk", "Move slowly",
                            "Walk along the walls and sweep the phone over walls, floor, ceiling, and furniture from "
                            + "0.5–3 m away. Fast moves blur the photos and leave holes in the mesh.")
                    HelpRow("square.grid.3x3", "Overlay",
                            "Shows the live mesh on top of the camera so you can see what is already captured. "
                            + "Its colors are the surface types ARKit recognizes.")
                    HelpRow("cube.transparent", "Occlusion",
                            "Hides the overlay behind real objects, which makes gaps easier to judge.")
                    HelpRow("camera", "Photos",
                            "While you scan, the app keeps up to about 300 sharp photos automatically. "
                            + "They color and texture the model at Finish.")
                    HelpRow("pause.fill", "Pause, Start over, Finish",
                            "Pause keeps everything captured so far. Start over deletes it. Finish builds the model; "
                            + "from the result you can continue scanning to fill holes.")
                }

                Section("Viewing the result") {
                    HelpRow("photo", "Texture",
                            "The sharpest look: every surface shows the best photo of it. Exports as a textured GLB, "
                            + "an OBJ + JPG zip, or USDZ.")
                    HelpRow("paintpalette", "Photo",
                            "One color per vertex, blended from the photos. Softer, but works in every format.")
                    HelpRow("square.stack.3d.up", "Surfaces",
                            "Colors by what ARKit recognized: wall, floor, ceiling, table, seat, window, door.")
                    HelpRow("circle.lefthalf.filled", "Plain",
                            "Uniform gray, best for judging the shape.")
                    HelpRow("eye.slash", "Hide ceiling",
                            "Removes the ceiling so you can look into the room from above.")
                    HelpRow("ruler", "Measure",
                            "Turn it on and tap two points on the model. You get the distance plus its horizontal "
                            + "and height parts. Accuracy is about 1–2 cm, like the LiDAR mesh.")
                    HelpRow("slider.horizontal.3", "Export detail",
                            "Fewer triangles make smaller files that open faster on a PC. Colors, texture, and edges "
                            + "are kept; flat areas lose the most triangles.")
                }

                Section("Export formats") {
                    HelpRow("shippingbox", "GLB",
                            "Best all-round file: texture or colors inside one file. Opens in Windows 3D Viewer, "
                            + "Blender (File › Import › glTF), and web viewers.")
                    HelpRow("doc.zipper", "OBJ",
                            "Classic format for Blender, MeshLab, CloudCompare. In Texture mode you get a zip with "
                            + "the .obj, .mtl, and .jpg; unzip it and keep the three files together.")
                    HelpRow("arkit", "USDZ",
                            "Apple's format: opens in Quick Look on iPhone, iPad, and Mac, also in AR.")
                    HelpRow("circle.grid.3x3", "PLY",
                            "Points with colors for MeshLab and CloudCompare.")
                    HelpRow("folder", "Where files go",
                            "Files › On My iPhone › Room Scanner › Scans, and the Library screen. "
                            + "Use Share to send them to your PC.")
                }

                Section("Floor plan (RoomPlan)") {
                    HelpRow("square.split.bottomrightquarter", "What you get",
                            "Apple RoomPlan detects walls, doors, windows, and furniture. The app draws a floor plan "
                            + "with wall lengths and lists all sizes and the floor area.")
                    HelpRow("square.and.arrow.up", "Exports",
                            "A simple 3D model (USDZ), the floor plan as an image (PNG), and all measurements as "
                            + "data (JSON).")
                }

                Section("Library") {
                    HelpRow("books.vertical", "Saved scans",
                            "Save a result to reopen it later with its colors and texture, rename, or delete it. "
                            + "The library also lists exported files.")
                }
            }
            .navigationTitle("How it works")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct HelpRow: View {
    let systemImage: String
    let title: String
    let text: String

    init(_ systemImage: String, _ title: String, _ text: String) {
        self.systemImage = systemImage
        self.title = title
        self.text = text
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}
