# OpenWalkthrough

OpenWalkthrough is an MIT-licensed, self-hosted property walkthrough app. Capture a measured room on a LiDAR iPhone, choose the files to share, and inspect the same model, floor plan or photographs on a computer or Android phone. A single-user server keeps each file on the disk you choose. You can also open local files without a server or account.

## Open a walkthrough

Download the archive for your operating system from [Releases](https://github.com/NightSquawk/OpenWalkthrough/releases). Extract the entire archive and launch **OpenWalkthrough**. The desktop app opens its bundled viewer in the system browser on a private loopback port. Pick the sample room to try the controls, or open your own GLB, OBJ, PLY, JPEG, PNG or floor-plan PDF. Windows and Linux packages target x86-64. macOS packages are available for Apple silicon and Intel. Desktop downloads are development builds without vendor notarization or Windows signing.

| Platform | What you can do |
| --- | --- |
| macOS, Windows, Linux | View local or shared files, orbit and fit a model, inspect plans and photos, and add files to a self-hosted library. The archive includes the standalone library server and MCP adapter. |
| iPhone | Record a walkthrough using ARKit and RoomPlan, review notes, then send selected files from the saved visit to your own HTTPS server. The release contains an unsigned device build. For installation, use Xcode and your Apple signing team. [iOS setup](ios/README.md) |
| Android 8+ | Open the bundled viewer, inspect files from the document picker, or connect to a self-hosted HTTPS library. The debug APK is for sideloading. An unsigned APK is supplied for individual signing. Android supports review and reference photos. LiDAR room reconstruction is currently available on iPhone. [Android setup](android/README.md) |

## Share files across devices

Run the included `openwalkthrough-server` binary or build the Docker image with Compose. Generate a private access token, give the server a persistent data directory, and put HTTPS in front of it for phone access. The [self-hosting guide](server/README.md) has the commands, token-file permissions, volume layout and API contract.

You can also host the web viewer, file API and MCP endpoint in your own Cloudflare account. The [Workers deployment guide](cloudflare/README.md) covers local testing, a private R2 bucket, and connecting the released apps to one HTTPS address.

On iPhone, open a saved visit and choose the assets to send. On a desktop or Android device, open your server's viewer and pair it with its token. Select the shared scan to see the same uploaded bytes. Capture data stays on the originating device until you choose files for upload. Repeating an interrupted iPhone upload reuses its scan ID.

## MCP

Desktop MCP clients can launch `openwalkthrough-server mcp -server http://127.0.0.1:8787` over stdio. Compatible desktop and mobile MCP hosts can also connect to `https://YOUR-HOST/mcp` with a bearer token. The tools list shared scans and their files. Clients can request individual resources. Give assistants a separate read-only token when they only need to inspect a library. See [MCP configuration](server/README.md#mcp-for-desktop-and-mobile-clients).

## Build from source

Install Go 1.25 or later, Node.js 24, npm and Python 3. From the repository root run:

```sh
npm --prefix viewer ci
npm --prefix viewer test
npm --prefix viewer run build
go test ./...
python3 scripts/package.py --version 0.4.0 --target linux-amd64
```

Use `--target windows-amd64`, `darwin-arm64` or `darwin-amd64` for the other release targets. `scripts/package.py --help` lists additional architectures. Packages appear in `artifacts/`. Build Android with `android/build.sh` and the SDK prerequisites in its guide. Build iOS with Xcode on macOS.

## Version builds

The [version workflow](.github/workflows/build.yml) runs exclusively on self-hosted Linux x64 and Apple silicon macOS runners. It compiles the desktop apps, servers, Android APKs and unsigned iOS application. A trusted build controller checks the official `vMAJOR.MINOR.PATCH` tags every half hour, builds commits reachable from the source project’s `main` branch and records the source SHA and checksums in its release. Maintainers can also dispatch a version immediately. The public project and private controller use the same workflow. [Release setup and artifact promotion](docs/builds.md)
