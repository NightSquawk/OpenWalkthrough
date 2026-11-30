# OpenWalkthrough for iPhone

Capture a room with a LiDAR-equipped iPhone running iOS 18 or later. Saved visits include measured geometry, floor plans, photo processing, manual plan corrections, inspections and tours. Capture and review work locally. Sharing and AI photo review each have their own connection in Settings.

Open a saved visit’s **Floor plan** to see which walls would benefit from another pass. A rust-colored stripe identifies a wall where the upper LiDAR surface disagrees with the plan or where a short adjoining wall has little supporting geometry. A diamond pinpoints the shortest segments. **Walls to rescan** lists the wall IDs and how to capture them. The exported floor plan repeats the flags in its drawing and measurement table.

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
bash ios/Tests/run-wall-rescan-regression.sh
bash ios/Tests/run-walkthrough-regression.sh
bash ios/Tests/run-coverage-regression.sh
```

To verify transfers against a built OpenWalkthrough server as well, pass its executable to `python3 ios/Tests/run-sharing-regression.py --server-binary /path/to/openwalkthrough`. The test starts a temporary loopback library with a generated test token.
