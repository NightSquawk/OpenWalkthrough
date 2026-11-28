# OpenWalkthrough for Android

Open the app to explore the included example or choose **Open files → Choose documents**. Use the Android file picker to select a GLB, floor-plan PDF, photo or several exports. For an Android reference photo, use **Open files → Take a reference photo** when the device has a compatible camera app. **Save file** writes a copy through Android’s Save As picker. Selecting a file or taking a photo opens it locally. Choose **Upload to library** and confirm the destination to share a local selection.

For shared files, tap **Server**, enter your root HTTPS origin (for example `https://walkthrough.example`), and connect. Enter your library token in the shared viewer. The app remembers the server address. Its viewer keeps the token in memory and uses it for the selected server’s file API. The server needs a TLS certificate trusted by Android. A reverse proxy with a public certificate and the backend’s matching `WALKTHROUGH_ORIGIN` works on a private network. Return to **Server → Local files** to clear the session and reopen the bundled viewer offline. An updated Android System WebView and WebGL 2 support are needed for 3D previews.

The camera captures individual reference photographs. RoomPlan, LiDAR reconstruction and calibrated scanning are available in the iPhone app. Android can open and share the resulting exported files. For read-only MCP access from a compatible Android MCP client use the server’s HTTPS `/mcp` endpoint and its read token.

## Build

The app uses platform Java APIs and the Android SDK directly. Install JDK 17, Python 3 and the Android command-line tools on the Linux builder. Provision `platforms;android-35` and `build-tools;35.0.0` under `ANDROID_HOME`, and run the following from the repository root.

```sh
(cd viewer && npm ci && npm run build)
android/build.sh
```

`android/build/output/OpenWalkthrough-android-debug.apk` is installable on Android 8.0 (API 26) and later. Use `adb install -r android/build/output/OpenWalkthrough-android-debug.apk` with a development device. The build checks the origin policy, embeds the current `viewer/dist`, compiles the activity with `javac` and `d8`, and verifies the signature. The local debug key lives under `ANDROID_USER_HOME` or `~/.android`. For distribution, use `OpenWalkthrough-android-unsigned.apk` and sign it with your own Android release key using `apksigner`. Updates require the same signing key. The Java origin test also runs as part of every build.

The Android shell serves its bundled HTML, scripts, fonts and example assets at the selected origin. API requests go directly to the chosen server under TLS. Local document/camera reads require a user selection and Save As uses the selected document provider. A single save supports up to 512 MiB and writes in 96 KiB chunks. Memory available to the particular device and WebView also limits interactive previews.
