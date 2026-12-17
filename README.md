# Room Scanner

A personal iOS app for LiDAR 3D room scanning (iPhone Pro, iOS 17+). The app is built on GitHub Actions as an **unsigned .ipa** and installed from Windows with **Sideloadly**.

## Features

- Live LiDAR scanning with a mesh wireframe, occlusion, coaching overlay, tracking hints, and chunk/triangle/photo counts
- The merged world-space mesh is classified by surface type (wall, floor, ceiling, table, seat, window, door)
- **Photo colors:** while you scan, the app keeps up to ~300 camera keyframes (full-resolution photo + LiDAR depth, taken when the phone has moved ~15 cm or turned ~12° and isn't moving fast enough to blur). At Finish it colors every vertex from the best few photos that see it (in view, facing the camera, not hidden behind something according to the depth map). Vertices no photo saw take the color of their neighbors, or gray.
- **Photo texture:** at Finish the app also builds a texture from the same photos. Every triangle takes the photo that sees it best (all corners in view and not hidden, facing the camera, large on screen, little motion blur); neighboring triangles prefer the same photo so there are fewer seams; brightness and white-balance differences between photos are evened out. The pieces are packed into one atlas image (JPEG, up to 8192 × 8192). Triangles no photo saw get their vertex color.
- 3D preview with an orbit camera, a color picker (**Texture** / **Photo** / **Surface type** / **Plain**), a hide-ceiling toggle and a wireframe toggle. Texture and photo colors are shown unlit, because the photos already contain the room's lighting.
- Export to OBJ, binary PLY, GLB (glTF 2.0), or USDZ (with the photo texture in Texture mode, see below), saved to `Documents/Scans` (visible in the Files app under *On My iPhone › Room Scanner*) and shareable. Exports use the color mode selected in the preview.
- Library (books icon on the scan screen): save scans (photo colors and texture included) to reopen later, rename or delete them, and share, rename or delete exported files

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

All exports use the color mode selected in the preview (Texture, Photo, Surface type, or Plain).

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

## Development

There's no Mac, so builds only run in CI:
- `project.yml` → XcodeGen generates `RoomScanner.xcodeproj` in CI. Don't commit the `.xcodeproj`.
- `.github/workflows/build.yml` builds with code signing disabled and packages `Payload/RoomScanner.app` into `RoomScanner.ipa`.
- After pushing, check the build with `gh run watch` and `gh run view --log-failed`.

Source layout (`RoomScanner/`):

| File | Purpose |
|---|---|
| `RoomScannerApp.swift` | App entry |
| `ContentView.swift` | Scan UI, LiDAR-required screen |
| `ARViewContainer.swift` | RealityKit ARView + coaching overlay |
| `ScanController.swift` | AR session, mesh anchor tracking, stats, keyframe selection |
| `KeyframeRecorder.swift` | Writes keyframes (JPEG + raw depth) to a temp folder on a background queue |
| `ScanProcessor.swift` | Finish pipeline: merge anchors, color from photos, build the texture |
| `KeyframeSet.swift` | Keyframe cameras, frustum culling, projection and depth (occlusion) tests |
| `PhotoColorizer.swift` | Per-vertex photo colors from the best keyframes, exposure gains |
| `ExposureGains.swift` | Solves per-photo RGB gains that even out exposure and white balance |
| `TextureAtlasBuilder.swift` | Per-triangle photo choice, charts, atlas packing and pixel copy |
| `TexturedMesh.swift` | Textured mesh model (UVs + atlas JPEG) |
| `RGBAImage.swift` | Decodes keyframe photos into RGBA buffers, bilinear sampling |
| `ProgressCounter.swift` | Thread-safe progress for parallel work |
| `CapturedMesh.swift` | Merged mesh model + extraction from ARMeshAnchors |
| `MeshColorMode.swift` | Color modes (Texture / Photo / Surface type / Plain) + sRGB helpers |
| `MeshPreview.swift` | SceneKit preview |
| `ResultView.swift` | Result screen |
| `MeshExporter.swift` | Export dispatch + vertex-color OBJ / PLY / USDZ writers |
| `TexturedExports.swift` | Textured OBJ + MTL + JPG (folder and zip) and textured USDZ |
| `GLBWriter.swift` | GLB (glTF 2.0 binary) writers, vertex colors or textured |
| `ExportModel.swift` | Runs exports in the background, publishes progress |
| `MeshArchive.swift` | Binary save format for library scans (v2 adds photo colors, v3 the textured mesh; older versions still load) |
| `ScanStore.swift` | Saved-scan library + exported file list |
| `LibraryView.swift` | Library screen |
