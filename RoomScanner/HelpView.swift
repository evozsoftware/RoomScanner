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
                    HelpRow("arrow.triangle.turn.up.right.circle", "One pass",
                            "Cover each area once and keep moving. Sweeping over finished areas again adds little "
                            + "and can leave double edges where tracking drifted.")
                    HelpRow("arrow.up.and.down.circle", "Coverage hint",
                            "After about 15 seconds the status card says when the ceiling or the floor is still "
                            + "missing, or when you rarely look up (\"Look up more often\"). Tilt the phone that way "
                            + "until the hint goes away: the tops of the walls and the upper corners are only "
                            + "captured when the phone points up at them, which matters in tall rooms.")
                    HelpRow("exclamationmark.triangle", "Hard to scan",
                            "LiDAR sees little of black, shiny, or see-through things (dark chairs, chrome legs, "
                            + "mirrors, glass, blinds against a bright window) and nothing thinner than about 2 cm. "
                            + "Scan them slowly from 0.5–1 m, or use Object mode for a single object such as a chair.")
                    HelpRow("camera", "Photos",
                            "While you scan, the app keeps the sharpest photos automatically: up to 200 12 MP stills "
                            + "or 300 video frames. They color and texture the model at Finish. At the limit the "
                            + "count stops but photos keep coming: each new one replaces the one that overlaps its "
                            + "neighbors most, and the status card says how many were taken (\"best of 336\").")
                    HelpRow("square.3.layers.3d.down.right", "Depth frames",
                            "Several times a second the app also saves the LiDAR depth image. High and Fine mesh "
                            + "detail are rebuilt from these, and photo alignment uses them.")
                    HelpRow("pause.fill", "Pause, Start over, Finish",
                            "Pause keeps everything captured so far. Start over deletes it. Finish builds the model; "
                            + "from the result you can continue scanning to fill holes.")
                }

                Section("Settings (gear button)") {
                    HelpRow("camera.aperture", "12 MP photos",
                            "Full-resolution stills instead of video frames for a sharper texture, mostly in small "
                            + "rooms and up close. In this mode the camera runs at 30 instead of 60 frames per "
                            + "second, so tracking drifts more (in a test, photos were about 5 cm off instead of 1 cm "
                            + "before alignment) and walls can double. For whole rooms, leave it off. If 12 MP fails "
                            + "on your phone, the scan switches to video frames by itself and the status card says so.")
                    HelpRow("circle.lefthalf.striped.horizontal", "Lock white balance",
                            "Keeps the color balance fixed from Start to Finish so the photos match each other.")
                    HelpRow("cube.transparent", "Mesh detail",
                            "Standard uses ARKit's smooth live mesh. High rebuilds the shape from the depth frames at "
                            + "2 cm, Fine at 1 cm (mostly from depth up to 1 m away; a large room is built at 2 cm). Where "
                            + "the depth frames saw too little (far ceilings, dark objects), ARKit's mesh fills in. Higher "
                            + "detail takes longer at Finish.")
                    HelpRow("scope", "Align photos and depth",
                            "Before texturing, every photo and depth frame is matched to the mesh to undo tracking "
                            + "drift: texture edges line up and walls don't double. Frames that drifted too far are "
                            + "matched again starting from their neighbors; the few that still don't fit are left out. "
                            + "Then the photos are lined up with each other by what they show (edges, patterns), so "
                            + "a door frame or a skirting board doesn't jump where the texture switches photos. Where "
                            + "shifting a photo isn't enough (a frame standing out of the wall, lens distortion), it "
                            + "is also bent slightly.")
                    HelpRow("archivebox", "Keep raw capture",
                            "Saves the photos and depth frames with the scan so it can be reprocessed later. "
                            + "Uses 100–600 MB per scan (megabytes; the Library shows the size).")
                }

                Section("Viewing the result") {
                    HelpRow("checkmark.circle", "Save and Done",
                            "After a scan, Save (top left) keeps it in the Library. The button then turns into Done "
                            + "(✓), which closes the result and gets the camera ready for the next scan. Continue "
                            + "goes back to scanning and adds to this scan; New scan starts an empty one and throws "
                            + "an unsaved scan away.")
                    HelpRow("photo", "Texture",
                            "The sharpest look: every surface shows the best photo of it. Photos that disagree with the "
                            + "others about a spot (something in front that LiDAR missed, a reflection) are skipped "
                            + "there, and seams between photos go where they match. Exports as a textured GLB, an "
                            + "OBJ + JPG zip, or USDZ.")
                    HelpRow("paintpalette", "Photo",
                            "One color per vertex, blended from the photos that agree. Softer, but works in every "
                            + "format.")
                    HelpRow("square.stack.3d.up", "Surfaces",
                            "Colors by what ARKit recognized: wall, floor, ceiling, table, seat, window, door.")
                    HelpRow("circle.lefthalf.filled", "Plain",
                            "Uniform gray, best for judging the shape.")
                    HelpRow("rotate.3d", "Outside and Inside",
                            "The switch at the top of the 3D view. Outside: drag to turn the model, pinch to come "
                            + "closer and on into the room, two fingers to slide it. Walls between you and the room "
                            + "are see-through, so you can look in from any side. Inside: you stand in the middle of "
                            + "the room at eye height; drag to look around, pinch to walk, two fingers to step "
                            + "sideways or up and down. Switching starts the view afresh.")
                    HelpRow("eye.slash", "Hide ceiling",
                            "Removes the ceiling from the 3D view (exports keep it), e.g. to look into the room "
                            + "from above without its edges in the way.")
                    HelpRow("ruler", "Measure",
                            "Turn it on and tap two points on the model. You get the distance plus its horizontal "
                            + "and height parts. Accuracy is about 1–2 cm, like the LiDAR mesh.")
                    HelpRow("slider.horizontal.3", "Export detail",
                            "Fewer triangles make smaller files that open faster on a PC. Colors, texture, and edges "
                            + "are kept; flat areas lose the most triangles.")
                    HelpRow("gearshape.2", "How this model was made",
                            "Lists what processing did: how far photos and depth were shifted to line up, which mesh "
                            + "was used, and how many photos made the texture. When tracking drifted a lot, it also "
                            + "says how many photos and depth frames could not be lined up and were left out.")
                    HelpRow("arrow.triangle.2.circlepath", "Reprocess",
                            "Builds the model again from the raw capture with other settings, e.g. High instead of "
                            + "Standard mesh detail. Nothing is scanned again. A saved scan is updated in place.")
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
                    HelpRow("ladybug", "Debug package",
                            "Export › Make debug package writes one zip for troubleshooting a scan on a PC: the "
                            + "model, ARKit's mesh, small copies of the photos, depth maps, camera positions, and "
                            + "how the model was processed. It shows your room, so only share it with people you "
                            + "trust. Copy it to the PC with Share (e.g. to a cloud drive) or over USB with "
                            + "iTunes / Apple Devices › Files › Room Scanner.")
                }

                Section("Floor plan (RoomPlan)") {
                    HelpRow("square.split.bottomrightquarter", "What you get",
                            "Apple RoomPlan detects walls, doors, windows, and furniture. The app draws a floor plan "
                            + "with wall lengths and lists all sizes and the floor area.")
                    HelpRow("figure.walk", "While scanning",
                            "RoomPlan outlines each wall, door, and window it finds with white lines and lays a white "
                            + "see-through layer over the walls, so the camera picture looks faded there; that is "
                            + "normal, not a frozen screen. The small model at the bottom is the room so far. Walk "
                            + "around until every wall is in it, tap Done, wait for the 3D room, then tap Floor plan.")
                    HelpRow("square.and.arrow.up", "Exports",
                            "A simple 3D model (USDZ), the floor plan as an image (PNG), and all measurements as "
                            + "data (JSON).")
                }

                Section("Object (Object Capture)") {
                    HelpRow("cube", "What you get",
                            "Apple's Object Capture photographs one object while you circle it and builds a detailed, "
                            + "textured USDZ model on the iPhone. Best for things from a mug to a chair.")
                    HelpRow("viewfinder", "Detect and capture",
                            "Aim at the object and tap Detect object, fit the box around it, then Start capture. "
                            + "Photos are taken automatically while you walk around.")
                    HelpRow("arrow.3.trianglepath", "Passes",
                            "After each circle choose Another pass (a different height), Flip (turn the object over "
                            + "to capture its bottom), or Finish. Three passes give the best result.")
                    HelpRow("arkit", "The model",
                            "Saved to Documents/Scans as USDZ. Tap it in the Library to view it in 3D or AR, or share "
                            + "it to your PC.")
                }

                Section("Library") {
                    HelpRow("books.vertical", "Saved scans",
                            "Save a result to reopen it later with its colors and texture, rename, or delete it. "
                            + "The library also lists exported files.")
                    HelpRow("archivebox", "Raw capture",
                            "Scans saved with their raw capture show its size. Press and hold a scan to delete the "
                            + "raw capture and free space; the scan itself stays.")
                }

                Section {
                    Text(DebugPackage.AppInfo.current().summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("About")
                } footer: {
                    Text("Tell this build number when you report a problem, so it's clear which version made the scan.")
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
