# Room Scanner

A personal iOS app for LiDAR 3D room scanning (iPhone Pro, iOS 17+). The app is built on GitHub Actions as an **unsigned .ipa** and installed from Windows with **Sideloadly**.

## Features (v1)

- Live LiDAR scanning with a mesh wireframe, occlusion, coaching overlay, tracking hints, and chunk/triangle counts
- The merged world-space mesh is classified by surface type (wall, floor, ceiling, table, seat, window, door)
- 3D preview with an orbit camera, color by surface type, a hide-ceiling toggle and a wireframe toggle
- Export to OBJ (vertex colors + normals), binary PLY, GLB (glTF 2.0), or USDZ, saved to `Documents/Scans` (visible in the Files app under *On My iPhone › Room Scanner*) and shareable
- Library (books icon on the scan screen): save scans to reopen later, rename or delete them, and share, rename or delete exported files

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

- `.obj`: text, `v x y z r g b` vertex colors + `vn` normals, meters, Y-up. Opens in Blender, MeshLab, CloudCompare.
- `.ply`: binary little-endian, positions + normals + RGB. Best for MeshLab and CloudCompare.
- `.glb`: glTF 2.0 binary with positions, normals, and vertex colors (COLOR_0). Opens in Blender, three.js, and online glTF viewers.
- `.usdz`: opens in Quick Look on iOS/macOS. Only offered when the device supports it.

Find them in **Files › On My iPhone › Room Scanner › Scans**, or use the Share button after export.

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
| `ScanController.swift` | AR session, mesh anchor tracking, stats |
| `CapturedMesh.swift` | Merged mesh model + extraction from ARMeshAnchors |
| `MeshPreview.swift` | SceneKit preview |
| `ResultView.swift` | Result screen |
| `MeshExporter.swift` | OBJ / PLY / USDZ writers |
| `GLBWriter.swift` | GLB (glTF 2.0 binary) writer |
| `ExportModel.swift` | Runs exports in the background, publishes progress |
| `MeshArchive.swift` | Binary save format for library scans |
| `ScanStore.swift` | Saved-scan library + exported file list |
| `LibraryView.swift` | Library screen |
