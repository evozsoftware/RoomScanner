# Room Scanner

A personal iOS app for LiDAR 3D room scanning (iPhone Pro, iOS 17+). The app is built on GitHub Actions as an **unsigned .ipa** and installed from Windows with **Sideloadly**.

## Features

- The app opens in a **Ready** state (camera preview only, nothing recorded). Pick **3D scan**, **Floor plan**, or **Object**, read the short steps, and tap **Start**. While scanning: live mesh overlay, occlusion, coaching, tracking hints, triangle, photo and depth-frame counts, a **coverage hint** (after 15 s, when ARKit's mesh still has no ceiling or no floor: tilt up / tilt down), Pause / Start over (with confirmation) / Finish. A **Help** button explains every mode, toggle, and export format; the **gear** button opens the scan settings.
- **Capture:** keyframes are **12 MP stills** (`captureHighResolutionFrame`, HEIC) with the LiDAR depth of the video frame that triggered them; after three failures in a row the scan falls back to video frames. **White balance is locked** from Start to Finish (the same gains again after Pause). Several times a second the app also records a **depth frame** (LiDAR depth + confidence + pose, LZFSE-compressed) for alignment and the detailed mesh. Everything goes into a per-scan **capture folder**, which can be kept with a saved scan (**Keep raw capture**).
- **Alignment (our own engine):** at Finish every photo and depth frame is matched to ARKit's mesh with point-to-plane ICP (robust weights, damped Gauss-Newton, size limits, and an inlier check); the corrections are smoothed over time. Texture edges line up better and walls don't double where tracking drifted.
- **Photo alignment:** depth matching still leaves a photo a centimeter or two (or a fraction of a degree) off, enough for a door frame, a cable channel or a skirting board to jump where the texture switches photos. So after the mesh is built, the photos are lined up with each other by what they show (photometric alignment after Zhou & Koltun 2014): points on the surface where the photo shows detail (edges, patterns), seen by at least three photos; every photo turns and shifts (6 degrees of freedom, coarse to fine on a 640/320/160 px gray pyramid) to agree with the other photos' mean there, with an exposure gain per photo, robust weights, and a pull toward its depth-matched pose. A photo that would move more than 10 cm / 2.5° or fits worse afterwards keeps its depth-matched pose. Then every photo is also **bent** slightly: a grid of 20 × 16 offsets over the photo, interpolated bilinearly, fitted the same way with the poses fixed (pulled toward no offset and toward smooth changes), which takes up what a pose can't: a door frame or cable channel standing out of the model's flat wall (each photo sees it from another side) and lens distortion toward the corners. The texture and colors sample every photo through its grid (`KeyframeSet.project`). On the test scan the poses brought a door edge seen by 17 photos from 38 mm to 10 mm spread, and bending to within 1–2 mm for all but two grazing views.
- **Mesh detail:** **Standard** uses ARKit's live mesh. **High** (2 cm) and **Fine** (1 cm) fuse the depth frames into a TSDF volume (sparse 8³ blocks, allocated only around ARKit's mesh, depth up to 5 m with less weight far away). The volume is first seeded with ARKit's mesh as one weak observation, so surfaces the depth frames barely saw (far walls and ceilings, dark or shiny things) keep ARKit's shape instead of becoming holes, while one close depth frame already outweighs it. Then the app extracts the surface with Surface Nets, removes inside-out faces (no camera was ever in front of them: sheets a few cm behind the walls where drifted frames saw a wall farther back, which looked like ghost walls from outside), removes floating noise, simplifies flat areas, and copies ARKit's surface types onto it. If the room is too large for Fine, it is built at 2 cm.
- **Reprocess:** a scan with its raw capture can be built again with other settings (mesh detail, alignment) from the result screen, also for saved scans (updated in place). The result screen shows **How this model was made** (alignment shift, mesh source, number of photos).
- The merged world-space mesh is classified by surface type (wall, floor, ceiling, table, seat, window, door)
- **Photo colors:** while you scan, the app keeps up to ~300 camera keyframes (full-resolution photo + LiDAR depth, taken when the phone has moved ~15 cm or turned ~12° and isn't moving fast enough to blur). At Finish it colors every vertex from the best four photos that see it (in view, facing the camera, not hidden behind something according to the depth map); a photo whose color disagrees with the others there is left out (photo consistency, below). Vertices no photo saw take the color of their neighbors, or gray.
- **Photo texture:** at Finish the app also builds a texture from the same photos. Every triangle takes a photo that sees it well (all corners in view and not hidden, facing the camera, sharp, close enough; extra resolution beyond about 1.3 mm per pixel doesn't count; a photo from 3 m away counts half as much as one from right in front, since any pose error left moves a far surface more; less when a corner lies next to an object's outline in that photo's depth map). **Photo consistency:** the triangle's color is measured in every candidate photo, and photos far from the consensus (their medoid) are dropped: they show something in front of the surface that LiDAR missed, such as a black chair, a reflection, or misalignment. Neighboring triangles strongly prefer the same photo, also across the mesh's ARKit chunks, and a seam costs more where the two photos disagree about the color, so seams land where they don't show. Tiny patches, and thin strips one or two triangles wide along an edge, are merged into their surroundings, so a wall comes from a few large photo patches. Brightness and white balance are evened out per photo, then along every seam: each patch gets a smooth color correction so both sides of a seam match (seam leveling). The patches are packed into one atlas image (JPEG, up to 8192 × 8192). Triangles no photo saw get their vertex color.
- 3D preview with an orbit camera, a color picker (**Texture** / **Photo** / **Surfaces** / **Plain**, with a one-line explanation of each), hide-ceiling and wireframe toggles, a **Measure** tool, and a Help button. Texture and photo colors are shown unlit, because the photos already contain the room's lighting.
- Export to OBJ, binary PLY, GLB (glTF 2.0), or USDZ (with the photo texture in Texture mode, see below), saved to `Documents/Scans` (visible in the Files app under *On My iPhone › Room Scanner*) and shareable. Exports use the color mode selected in the preview. The **Export** sheet explains what each format is for and has a **Detail** choice (Full / 50% / 25% / 10% of the triangles).
- **Mesh simplification (Detail):** below Full, the mesh is simplified before writing the file with quadric-error edge collapses. Each removed vertex merges into a neighbor that stays in place, so colors, normals, and texture coordinates stay exact. Hole edges, anchor borders, and texture seams never move, and collapses that would fold a triangle (in 3D or in the texture) are skipped. Flat walls and floors lose the most triangles; corners and furniture keep theirs.
- **Measure:** in the result view (also for saved scans) turn on **Measure** and tap two points on the scan. It shows the straight-line distance plus the horizontal distance and the height difference. A third tap starts a new measurement. The points sit on the LiDAR mesh, so expect about 1–2 cm of error.
- **Floor plan (Apple RoomPlan):** a second capture mode. RoomPlan finds walls, doors, windows, and furniture; the app draws a top-view floor plan with wall lengths and lists the floor area, ceiling height, and every size (walls, doors, windows, furniture). Export the 3D model (USDZ), the plan as an image (PNG), and all data (JSON).
- **Object (Apple Object Capture):** a third capture mode for one object: detect it, fit the box, circle it (up to three passes, or flip it), then Apple's on-device photogrammetry builds a textured USDZ in `Documents/Scans`. It opens in Quick Look (3D and AR).
- **Debug package:** Export › **Make debug package** writes `RoomScan-<date>-debug.zip` for troubleshooting a scan on a PC (see [Debugging a scan](#debugging-a-scan)). Every processing run also records what it did (`processing.json` in the raw capture: timings, per-photo alignment, fusion numbers, exposure gains), and **Help › About** shows the build (git commit) of the app.
- Library (books icon on the scan screen): save scans (photo colors and texture included, optionally the raw capture) to reopen later, rename or delete them, delete a raw capture to free space, view USDZ files in Quick Look, and share, rename or delete exported files

## Installing on your iPhone from Windows

### 1. Get the .ipa from GitHub Actions
1. Open the repo on GitHub, then the **Actions** tab.
2. Click the latest green **Build unsigned IPA** run.
3. Under **Artifacts**, download **RoomScanner-ipa**. You get a `.zip`.
4. Unzip it. Inside is `RoomScanner.ipa`.

To build without pushing a change, open **Actions › Build unsigned IPA › Run workflow**.

### 2. Install with Sideloadly
1. Install **iTunes** (the version from apple.com, not the Microsoft Store one, if Sideloadly asks) and **Sideloadly** from sideloadly.io.
2. Connect the iPhone with a USB cable, unlock it, and tap **Trust** on the phone if it asks.
3. Open Sideloadly. Drag `RoomScanner.ipa` into the window.
4. Select your iPhone and enter your **Apple ID** email. Sideloadly signs the app with a free 7-day certificate.
5. Click **Start** and enter your Apple ID password (and the 2FA code) when Sideloadly asks for them.

### 3. Enable Developer Mode (first time only)
On the iPhone: **Settings › Privacy & Security › Developer Mode** → turn it on → restart → confirm **Turn On** after the reboot.
(The option only appears after a sideloaded app has been installed once.)

### 4. Trust the developer profile (first time and after each re-install with a new certificate)
**Settings › General › VPN & Device Management** → tap your Apple ID under *Developer App* → **Trust**.

Now open **Room Scanner** and allow camera access.

## The 7-day routine

Apps signed with a free Apple ID expire after **7 days**. When it stops launching:
1. Plug in the iPhone, open Sideloadly, drag in the same (or a newer) `.ipa`, and click **Start**. Your scans in Documents are kept when you re-install over the existing app with the same bundle id.
2. Free Apple IDs can have at most 3 sideloaded apps active at a time.

**Automatic refresh:** AltStore (with AltServer running on your Windows PC, same Wi-Fi) can re-sign the app automatically in the background before it expires. Install AltServer from altstore.io, install AltStore on the phone through it, then open the `.ipa` with AltStore (*My Apps › +*).

## Exported files

All exports use the color mode selected in the preview (Texture, Photo, Surfaces, or Plain) and the Detail chosen in the Export sheet.

In **Texture** mode:
- `.glb`: positions, normals, UVs, and the atlas JPEG embedded in the file (unlit material, `KHR_materials_unlit`). The best format for the textured scan: opens in Blender, Windows 3D Viewer, three.js and online glTF viewers.
- OBJ: a folder `RoomScan-<date>/` with `.obj` + `.mtl` + `.jpg`, plus `RoomScan-<date>-obj.zip` of that folder for sharing. Import the `.obj` in Blender with the three files side by side.
- `.usdz`: textured through ModelIO. If iOS doesn't embed the texture image, the app exports photo vertex colors instead and says so.
- `.ply`: photo vertex colors (PLY has no texture support in most viewers).

In the other modes:
- `.obj`: text, `v x y z r g b` vertex colors (sRGB) + `vn` normals, meters, Y-up. Opens in Blender, MeshLab, CloudCompare.
- `.ply`: binary little-endian, positions + normals + RGB (sRGB). Best for MeshLab and CloudCompare.
- `.glb`: glTF 2.0 binary with positions, normals, and vertex colors (COLOR_0, linear as glTF requires). Opens in Blender, three.js, and online glTF viewers.
- `.usdz`: opens in Quick Look on iOS/macOS. Only offered when the device supports it.

Find them in **Files › On My iPhone › Room Scanner › Scans**, or use the Share button after export. The Library lists exported files, OBJ folders and zips.

## Debugging a scan

When a scan looks wrong, the debug package lets the problem be looked at on a PC instead of guessed from screenshots.

1. In the app open the scan (right after scanning, or from the Library). If it was made by an older version, tap **Reprocess** first, so the package gets the alignment and texture details.
2. **Export › Make debug package.** It contains the model (`mesh.bin` + `atlas.jpg`), ARKit's mesh, small copies of all photos, their depth maps, every camera position, and the processing report: usually 50–150 MB. It shows your room, so only share it with people you trust.
3. Copy the zip to the PC into `E:\IOS\debug\` (the folder is git-ignored, so it never ends up in the public repo):
   - over USB: **iTunes** › the phone icon › **File Sharing** › **Room Scanner** › `Scans` folder › **Save** (or the **Apple Devices** app › **Files**), or
   - from the phone: **Files › On My iPhone › Room Scanner › Scans**, press and hold the zip › **Share**, e.g. to OneDrive or Google Drive, then download it on the PC.
4. Look into it with `tools/scandebug.py` (Python 3 + Pillow, no other packages):

```
python tools/scandebug.py info   debug/RoomScan-<date>-debug.zip            # numbers, timings, warnings
python tools/scandebug.py render debug/RoomScan-<date>-debug.zip            # dollhouse, plan, walls: texture + geometry
python tools/scandebug.py render debug/... --mode patches,arkit --views iso  # which photo textured what; ARKit's own mesh
python tools/scandebug.py photo  debug/RoomScan-<date>-debug.zip 12 40      # one photo against the model seen from its camera
python tools/scandebug.py path   debug/RoomScan-<date>-debug.zip            # where you walked and where every photo was taken
python tools/scandebug.py missing debug/RoomScan-<date>-debug.zip           # what ARKit or the depth saw but the model lacks; holes
python tools/scandebug.py poses  debug/RoomScan-<date>-debug.zip            # tracking: how far photos were off before / after alignment
```

Images go to `debug/out/<package>/`. Render modes: `texture`, `plain` (shaded geometry, shows holes and steps without the photo's help), `photo` (vertex colors), `surface` (ARKit's surface types), `patches` (one color per photo), `arkit` (ARKit's mesh before our processing), `back` (inside-out faces in red: no camera was in front of them; `info` gives their area). Magenta means nothing there. `python tools/scandebug.py selftest` checks the tool on a synthetic room.

## Development

There's no Mac, so builds only run in CI:
- `project.yml` → XcodeGen generates `RoomScanner.xcodeproj` in CI. Don't commit the `.xcodeproj`.
- `.github/workflows/build.yml` builds with code signing disabled and packages `Payload/RoomScanner.app` into `RoomScanner.ipa`.
- After pushing, check the build with `gh run watch` and `gh run view --log-failed`.

Source layout (`RoomScanner/`):

| File | Purpose |
|---|---|
| `RoomScannerApp.swift` | App entry |
| `ContentView.swift` | Scan screen: ready card (mode, steps, Start), status, controls; LiDAR-required screen |
| `HelpView.swift` | "How it works" sheet |
| `ARViewContainer.swift` | RealityKit ARView + coaching overlay |
| `ScanController.swift` | AR session phases (ready / scanning / paused), mesh anchor tracking, stats, keyframe and depth-frame selection, 12 MP requests |
| `ScanSettings.swift` | Scan settings (UserDefaults), mesh detail levels, processing options |
| `ScanSettingsView.swift` | Settings sheet (gear button) |
| `CameraLock.swift` | White balance lock on ARKit's capture device |
| `DepthMap.swift` | LiDAR depth + confidence + camera, binary record format (LZFSE), binary helpers |
| `KeyframeRecorder.swift` | Writes keyframes (HEIC/JPEG + depth record) into the capture folder on a background queue |
| `DepthFrameRecorder.swift` | Appends depth frames to the capture's `depth.bin` on a background queue |
| `CaptureFolder.swift` | A scan's raw capture: manifest, ARKit mesh, keyframes, depth frames |
| `ScanProcessor.swift` | Finish and reprocess pipeline: align, mesh (ARKit or fused), photo alignment, colors, texture, summary |
| `PoseRefiner.swift` | Point-to-plane ICP of photos and depth frames against ARKit's mesh, retry from neighbors' correction, time smoothing, leaves out frames it can't place |
| `PhotoAligner.swift` | Lines the photos up with each other by what they show (photometric alignment: surface points on detail, coarse-to-fine Gauss-Newton per photo, gains, pull toward the depth-matched pose), then bends each photo with a warp grid |
| `GrayPyramid.swift` | A photo as small gray images (640, 320, 160 px) with bilinear sampling and gradients, for photo alignment |
| `PhotoWarp.swift` | A photo's warp grid from photo alignment (offsets over the photo, bilinear) |
| `BandedSystem.swift` | Banded Cholesky solver for the warp grids' equations |
| `PointGrid.swift` | Uniform grid for nearest-point queries |
| `TSDFVolume.swift` | Sparse-block TSDF volume (blocks around ARKit's mesh and what depth frames saw), depth integration |
| `SurfaceNets.swift` | Surface extraction from the TSDF (Surface Nets) |
| `FusedMeshBuilder.swift` | High/Fine mesh: depth support, fusion, cleanup, hole filling, winding, simplification, surface types |
| `HoleFiller.swift` | Closes holes in the fused surface (open-edge loops, min-weight triangulation; flat ones up to 4 m around) |
| `MeshChunker.swift` | Splits a mesh into spatial chunks for the photo pipeline |
| `ReprocessView.swift` | Reprocess sheet and model, processing summary view |
| `ObjectCaptureFlowView.swift` | Object mode: Object Capture session, on-device photogrammetry, result |
| `KeyframeSet.swift` | Keyframe cameras, frustum culling, projection (through each photo's warp grid) and depth (occlusion) tests; the same depth maps at moved poses |
| `PhotoColorizer.swift` | Per-vertex photo colors from the best keyframes, exposure gains |
| `ExposureGains.swift` | Solves per-photo RGB gains that even out exposure and white balance |
| `PhotoConsistency.swift` | Finds photos whose color of a spot disagrees with the others (medoid + spread cutoff, edge tolerance) |
| `TextureAtlasBuilder.swift` | Texture pipeline: charts, atlas packing, pixel copy, output mesh |
| `TextureViewSelection.swift` | Per-triangle photo choice: scoring (nearer photos preferred), neighbor smoothing, merging tiny and thin patches |
| `SeamLeveler.swift` | Evens out color steps along texture seams (patch offsets + smooth per-vertex corrections) |
| `VertexWelder.swift` | Finds vertices at the same position (joins ARKit chunks for neighbor lookups) |
| `TexturedMesh.swift` | Textured mesh model (UVs + atlas JPEG) |
| `RGBAImage.swift` | Decodes keyframe photos into RGBA buffers, bilinear sampling |
| `ProgressCounter.swift` | Thread-safe progress for parallel work |
| `CapturedMesh.swift` | Merged mesh model + extraction from ARMeshAnchors |
| `MeshColorMode.swift` | Color modes (Texture / Photo / Surface type / Plain) + sRGB helpers |
| `MeshPreview.swift` | SceneKit preview: Outside (orbit, pinch flies in) and Inside (eye height) camera, front faces only (see-through walls), tap hit test for measuring |
| `ResultView.swift` | Result screen |
| `ScanMeasurement.swift` | Measuring tool model: two points, distance, horizontal / height |
| `MeasurementMarkers.swift` | SceneKit dots and bar for a measurement |
| `MeasurementBar.swift` | Measuring tool instructions and result in the result panel |
| `MeshExporter.swift` | Export dispatch (simplify, then write), format explanations, vertex-color OBJ / PLY / USDZ writers |
| `ExportSheet.swift` | Export sheet: format list with explanations, Detail picker |
| `ExportDetail.swift` | Detail levels (Full / 50% / 25% / 10%) |
| `MeshSimplifier.swift` | Quadric-error half-edge collapse simplification for the scan and the textured mesh |
| `TexturedExports.swift` | Textured OBJ + MTL + JPG (folder and zip) and textured USDZ |
| `GLBWriter.swift` | GLB (glTF 2.0 binary) writers, vertex colors or textured |
| `ExportModel.swift` | Runs exports (and debug packages) in the background, publishes progress |
| `DebugPackage.swift` | Debug package zip: report, model, ARKit mesh, photos, depth maps, cameras, processing report; app build info |
| `ProcessingReport.swift` | What a processing run did (processing.json in the capture): timings, alignment per photo, photo alignment, fusion, gains |
| `MeshArchive.swift` | Binary save format for library scans (v2 adds photo colors, v3 the textured mesh, v4 each textured face's keyframe; older versions still load) |
| `ScanStore.swift` | Saved-scan library + exported file list |
| `LibraryView.swift` | Library screen |
| `FloorPlanCapture.swift` | RoomPlan capture view controller and session state |
| `FloorPlanFlowView.swift` | Floor plan capture screen (Cancel / Done / open plan) |
| `FloorPlan.swift` | Top-view geometry and measurements from a RoomPlan `CapturedRoom` |
| `FloorPlanCanvas.swift` | Draws the floor plan (also for the PNG export) |
| `FloorPlanResultView.swift` | Floor plan screen: drawing, sizes, export |
