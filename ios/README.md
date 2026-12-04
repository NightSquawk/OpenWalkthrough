# OpenWalkthrough for iPhone

Capture a room with a LiDAR-equipped iPhone running iOS 18 or later. Saved visits include measured geometry, floor plans, photo processing, manual plan corrections, inspections and tours. Capture and review work locally. Sharing and AI photo review each have their own connection in Settings.

Open a saved visit’s **Floor plan** to see which walls would benefit from another pass. A rust-colored stripe identifies a wall where the upper LiDAR surface disagrees with the plan or where a short adjoining wall has little supporting geometry. A diamond pinpoints the shortest segments. **Walls to rescan** lists the wall IDs and how to capture them. The exported floor plan repeats the flags in its drawing and measurement table.

Select **3D Plan** to tap a wall and read its recorded height in meters and feet/inches. Tap the floor to measure the surface directly overhead. The app checks independent LiDAR views of both endpoints and names the surface a ceiling when the captured mesh classification agrees. Older recordings can provide a floor-to-overhead reading where their depth coverage is sufficient. The dashed ceiling outline is a separate estimate from wall tops.

## Tracking across passes

A sudden change in camera pose triggers a local check against the motion visible in the photos and LiDAR depth. If the check confirms a jump, the app pauses the visit and saves the preceding floor-plan checkpoint when available. Tap **Resume** from a familiar corner to start a separately mapped part. A shifting wall or an inconclusive check shows guidance while capture continues.

New recordings get an alignment review during local photo processing. For an older recording, open its saved scan and tap **Check and repair alignment**. The review checks for abrupt jumps and revisits to earlier views. It realigns camera poses when independent views and surfaces support a common position. Unresolved intervals are excluded from the rebuilt spatial outputs. The floor plan can adjust a wall and still flag it for a rescan if the adjustment leaves substantial error. A flagged length reads **Verify** in the PDF.

**Frames excluded on return visits** lists the matching views, the time between them and the individual frames withheld. This check can catch a return to a different recorded position even when every adjacent camera step looks normal. The alignment review PDF includes the number of excluded frames.

The reviewed plan, dimension checks and PDF share the same wall references. Spatial photo tools use the accepted camera poses. A rebuilt photo mesh from a partly excluded or realigned scan omits faces lacking depth support. Explicit manual drawings take precedence in the plan and PDF. Use **Original scan** to inspect the captured geometry. Photos and measured source files remain available locally. Each resumed part has its own coordinate system. After a camera correction or exclusion, the reviewed level maps use measured floor and stair geometry to place landings.

## Stairs and levels

For two floors in one building, keep the scan running. Sweep the floor at the foot of the staircase, follow the flight at a comfortable walking pace, then capture the landing and nearby floor and walls. The mini-map shows the stair footprint and uses camera elevation to select the level. The status below the preview shows when the scan has found stairs or still needs a landing. **Pause** and **Resume** start a separate coordinate system and remain appropriate for a detached building.

Open the visit’s **Floor plan** and use **Floor level** to switch levels. The plan distinguishes a floor measured by RoomPlan, a floor elevation estimated from a continuous walk up or down the stairs, and a possible level with an unmeasured landing. Elevations are relative to the lowest established level in the scan. The drawn bars identify a stair footprint and are schematic. A suggested level carries no floor dimensions until measured. **Files** previews and exports the levels together in one PDF. The saved Room 3D and Photo 3D viewers have separate rendering paths.

To measure individual steps on a straight flight, include the tread tops, front edges and vertical faces in several overlapping views from different positions. A view looking up the flight helps capture the riser below each tread. Include both landings and keep recording as you move between floors.

In a saved **Floor plan**, select the level and tap the stair footprint in the 2D plan, or choose **Measure stair treads and risers** below the 2D or 3D plan. Each row identifies an upper tread by its elevation above the base of the detected staircase. **Riser height** is the rise to that tread. **Tread depth** is the horizontal distance from its front edge to the next higher tread’s front edge. When the edges are obscured, tread depth can remain unmeasured even if the vertical faces are clear enough to report **Riser face spacing**. The inspector can read earlier scans, including build 22 recordings, when they contain a detected stair footprint and enough local LiDAR observations.

## Repeated passes and tracking

If the live view reports lost tracking, point the phone at a recognizable doorway or corner from the same scan and wait for tracking to recover. Two passes can place a wall differently even while camera tracking reports normal. For recordings made with build 20, open **Files → Recording and diagnostics → Scan tracking** to see tracking interruptions, gaps between samples, and the strongest recorded change to a wall estimate. The summary stays on the device. The bounded budget for diagnostic depth samples is separate from the original RGB-D recording.

To compare a quick and a slow recording on a computer with Python 3 and NumPy, use a local copy of each scan part containing `Scan.json` and `raw/`.

```sh
python3 scripts/compare-scan-passes.py QUICK_PART SLOW_PART
```

The report compares nearby-in-time views with later views of the same wall **within each recording**, then compares those measurements between the two recordings. Camera origins can differ. `--diagnostics-a` and `--diagnostics-b` accept separate diagnostic log files. `--json` includes timestamps and match counts. The analysis requires valid people masks by default. For recordings without mask metadata, `--allow-unmasked` includes those frames and counts their contribution separately. A report with insufficient overlapping depth cannot establish the size or cause of a discrepancy.

## Share a saved scan

1. In **Settings → Sharing server**, enter the HTTPS origin and bearer token for your OpenWalkthrough server. **Check connection** reads the library. **Save connection** stores the destination and credential together in the device’s Keychain. HTTP loopback is supported for local development. On a physical iPhone, loopback addresses refer to the iPhone itself.
2. Open a saved visit. For a multi-part visit, choose the part to share. In **Files**, preview the exports and open **Share to server**.
3. Enter the title that others should see in the shared library. Choose the floor plan PDF, photo-textured GLB, measured OBJ, or individual note texts. The floor plan follows the current furniture setting and uses saved edits when available. GLB textures can reveal identifiable details in the room. The selected notes are combined verbatim in `notes.txt`. Property GPS fields, raw capture photos, inspection attachments and diagnostic logs are excluded.
4. Tap **Review upload**, check the server and filenames, then **Upload**. The app verifies the filenames and sizes returned by the server. Open the shared scan in the desktop or web viewer using the same server.

A failed or interrupted upload keeps a device-local copy of the reviewed files. **Resume upload** reuses the same remote scan ID and bytes. **Discard local upload** releases that copy. Files the server already received remain in its library.

For optional AI photo review, configure your own HTTPS Responses-compatible proxy, vision model ID and client key under **Settings → AI photo review**. Select and review the images in **Photos & Notes** before sending.

## Build and test

Open `OpenWalkthrough.xcodeproj` in Xcode. For a personal device build, select a signing team in Xcode and use a bundle identifier available to that team. The project retains the existing application bundle ID for upgrades by its original signing team.

The unsigned Release build on a Mac with Xcode can be run from the repository root.

```sh
xcodebuild -project ios/OpenWalkthrough.xcodeproj -scheme OpenWalkthrough \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$TMPDIR/OpenWalkthrough-iOS" CODE_SIGNING_ALLOWED=NO build
```

The app is written to `Build/Products/Release-iphoneos/OpenWalkthrough.app` under the derived-data directory. The synthetic regression suites run without a device on an Apple silicon Mac with Xcode and Python 3.

```sh
python3 ios/Tests/run-sharing-regression.py
bash ios/Tests/run-ai-connection-regression.sh
bash ios/Tests/run-floor-regression.sh
bash ios/Tests/run-stair-evidence-regression.sh
bash ios/Tests/run-diagnostic-tracking-regression.sh
bash ios/Tests/run-wall-rescan-regression.sh
bash ios/Tests/run-walkthrough-regression.sh
bash ios/Tests/run-coverage-regression.sh
bash ios/Tests/run-live-registration-regression.sh
bash ios/Tests/run-registration-motion-regression.sh
bash ios/Tests/run-registration-repair-regression.sh
bash ios/Tests/run-registration-walls-regression.sh
bash ios/Tests/run-registered-photo-regression.sh
bash ios/Tests/run-registration-pipeline-regression.sh
bash ios/Tests/run-photo-mesh-support-regression.sh
bash ios/Tests/run-plan-ceiling-measurements-regression.sh
bash ios/Tests/run-plan-height-selection-regression.sh
bash ios/Tests/run-stair-step-measurements-regression.sh
bash ios/Tests/run-stair-step-depth-regression.sh
```

To verify transfers against a built OpenWalkthrough server as well, pass its executable to `python3 ios/Tests/run-sharing-regression.py --server-binary /path/to/openwalkthrough`. The test starts a temporary loopback library with a generated test token.
