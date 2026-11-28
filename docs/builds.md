# Self-hosted version builds

A version is a `vMAJOR.MINOR.PATCH` tag on a source commit reachable from `main`. The release manifest records its source repository and commit. Do not move an existing version tag. Update the Android and iOS application versions before tagging a new release.

The workflow targets `[self-hosted, Linux, X64]` and `[self-hosted, macOS, ARM64]`. The Linux runner builds Linux and Windows desktop packages, their servers, and Android test and unsigned APKs. The Apple silicon runner builds desktop packages for Apple silicon and Intel, runs the iOS sharing test, and compiles the unsigned iOS app. Release assets include `SHA256SUMS.txt`. Actions are pinned to commit IDs. Jobs run for version builds rather than pull requests.

## Direct builds

In a repository whose own runners are eligible, push a version tag or run **Actions → Build a version** with its tag. Install Xcode and its iPhoneOS SDK on the Mac. The Linux builder needs a C compiler for Go race tests. Both runners need git, Python, network access to the dependency registries, and enough disk space for the toolchains. The workflow installs Node, Go, the JDK and Android SDK under the runner account. The publishing job uses the repository's own Actions token.

## Private controller for shared runners

The upstream project uses a private build controller to keep its existing shared runners restricted to trusted repositories. The application, tests and controller implementation are all in this public repository.

1. Copy `.github/workflows/build.yml` and `.github/scripts/` into a private repository with access to both runners. Keep these control files in sync when changing release automation.
2. Set the private repository Actions variable `OW_SOURCE_REPOSITORY` to the public `OWNER/REPO`. Set `OW_PRIVATE_CONTROLLER=true` on the public repository so its direct-build jobs are skipped.
3. On its half-hourly schedule, the controller checks the upstream version tags. It builds the oldest outstanding version from its immutable SHA. Additional tags are picked up on subsequent runs. **Run workflow** in the private repository starts a version immediately. Fork pull requests cannot dispatch these jobs.
4. After both jobs succeed the controller publishes a private build receipt with the compiled files. For public distribution, download those assets, verify the checksum file and source SHA, then upload the same assets to the matching public GitHub Release. The controller's automatic credential has write access only to the private repository. Public promotion is a separate maintainer action.

Maintainers can use the included release helper for promotion. Download the private receipt's assets, retain and verify the checksum file, and run `.github/scripts/release.py publish ARTIFACT_FOLDER` with `GITHUB_REPOSITORY` and `OW_SOURCE_REPOSITORY` both set to the public repository, `OW_TAG` set to the version, `OW_SHA` set to the approved source SHA, and a `GITHUB_TOKEN` with release access supplied through the environment. The helper regenerates the checksum file and checks for conflicting assets or an existing receipt for a different source.
