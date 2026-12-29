# Releasing

`VERSION` at the root holds the version. `CORE_REF` names the desert-ant-core ref the CLI follows: `main` to track core day to day, or a tag like `v3.1.0` or a commit to pin a release. CI, the release workflow, `Tools/sync-manifest`, and `Tools/check` all read it through `Tools/core-ref`, so the vendored manifest, the checked-out core, and the guard that compares them never disagree. Set it to a tag before cutting a release. `Tools/embed` compiles the manifest, version, and docs into the binary.

```
$EDITOR release-notes/0.2.0.md
Tools/release 0.2.0
git push --follow-tags
```

Once the release workflow finishes, it automatically pushes `Formula/desertant.rb` to `Desert-Ant-Labs/homebrew-tap` and `bucket/desertant.json` to `Desert-Ant-Labs/scoop-bucket` using the `PACKAGE_MANAGERS_TOKEN` repository secret. If that secret is not set (or to re-run manually from a maintainer's machine):

```
Tools/publish-formula
Tools/publish-scoop
```

The workflow also publishes the Pi package in `integrations/pi` to npm as `@desert-ant-labs/pi-desertant`, at the same version as the CLI. npm accepts the publish because the package trusts this repo, `release.yml`, and the `npm` environment, so there's no npm token to store. If that job fails, run it again, or publish from the release tag with your own `npm login`:

```
Tools/publish-npm --dry-run
Tools/publish-npm
```

`release-notes/<version>.md` is the GitHub release body, and `Tools/release` refuses to tag without it. The first line names the desert-ant-core version the release follows, since the CLI keeps its own version numbers. Then list what changed for someone running the CLI, one line each, and end with how to update. Follow `brand/VOICE.md`.

`Tools/release` syncs the manifest from the sibling `desert-ant-core` checkout, writes the version to `VERSION` and the formula, re-embeds, runs `Tools/check` (build, tests, manifest in sync, voice), commits, and tags `v0.2.0`. The push triggers `.github/workflows/release.yml`, which builds `desertant` for macOS arm64, Linux x86_64 and arm64, and Windows x64, installs each archive into clean systems and runs `Tools/smoke` against it (`verify.yml`), and only then attaches the archives and a `checksums.txt` to the GitHub release, with `Formula/desertant.rb` and the Scoop manifest `desertant.json` rendered with the real checksums.

## How people install and update

Every path below pulls the same release assets, so there's one thing to publish.

- The script: `curl -fsSL https://desertant.com/install.sh | sh`. Updates with `desertant update`, which runs the script again.
- On Windows, the PowerShell script: `irm https://desertant.com/install.ps1 | iex`. `desertant update` downloads the script and runs it again.
- Homebrew: `brew install desert-ant-labs/tap/desertant`, updates with `brew upgrade`. The formula lives in `Desert-Ant-Labs/homebrew-tap`, beside the Clipper cask. After the release workflow is green, `Tools/publish-formula` downloads the rendered formula from the release and pushes it to the tap from your machine, the way the cask is published.
- Scoop, on Windows: `scoop bucket add desert-ant https://github.com/Desert-Ant-Labs/scoop-bucket`, then `scoop install desertant`; updates with `scoop update desertant`. `Tools/render-scoop` writes the manifest from `checksums.txt`, and the release attaches it as `desertant.json`. After the release workflow is green, `Tools/publish-scoop` downloads it and pushes it to `bucket/desertant.json` in `Desert-Ant-Labs/scoop-bucket`. The zip has no top-level folder, so Scoop keeps the DLLs and resource bundles beside `desertant.exe`, and the manifest's `bin` alias adds the `da` shim. The manifest suggests `extras/vcredist2022` for the Visual C++ Redistributable and notes the `winget` command. `verify.yml` installs the zip with Scoop on the Windows runner, runs `Tools/smoke` through the shim, checks `da --version`, and uninstalls.
- mise: `mise use -g "ubi:Desert-Ant-Labs/desert-ant-cli[extract_all=true]"`, updates with `mise upgrade`. `extract_all` keeps the whole tarball together; without it mise installs the executable alone, and Tongue, Title, and every Linux model stop working.

`desertant update --check` and `desertant doctor` report a newer release whichever way the CLI was installed, and `desertant update` knows which command applies.

## When core ships a new model

Discovery reads the bundled manifest, so a new model becomes visible in the CLI with the next release: `Tools/release` syncs the manifest as its first step. Running the model needs an adapter (see `AGENTS.md`), which can ship in the same release or a later one; until then `info` says the model has no runner on this platform.

## What a release archive holds

`desertant` and what the binary needs beside it: the SwiftPM resource bundles (Tongue's weights among them), `fonts/` with the caption font and its license, `LICENSE.md`, `THIRD_PARTY_NOTICES.md`, nothing more on macOS or Linux, and the Swift runtime DLLs on Windows. The script and the formula keep them together in a private directory (`~/.local/share/desertant`, Homebrew's `libexec`) and symlink `desertant` and `da` into `bin`.

## Ant Stride

Every release links [Ant Stride](https://github.com/Desert-Ant-Labs/stride), a precompiled static library. `stride.lock.json` pins its version and the SHA-256 of each archive. `Tools/package` downloads the archive with `Tools/vendor-antstride`, stops when the checksum differs, and checks that `desertant --version` names that version, also for a library in `ANTSTRIDE_LIB`. Homebrew, Scoop, and the install scripts need nothing extra, because the library is inside `desertant`.

To move to a new version, copy `stride.lock.json` from that release, and `antstride.h` when it changed. On Linux and Windows the library must come from the same Swift version as the release build; the lock file names it.

`STRIDE=0 Tools/package <target>` builds without the library, and so does `swift build`. `Tools/check` tests that build. Set `ANTSTRIDE_LIB` to a library to build or test with it.

## Linux

The Linux binary links the Swift runtime and Foundation statically, so a machine needs no Swift toolchain. Core's kernels link in statically too. At run time it needs only system libraries: glibc 2.35 or later, libstdc++ from GCC 12 or later, libgcc_s, and libcurl. It uses Vulkan when the machine has it, and the CPU otherwise. The glibc floor comes from the build image, `swift:6.2-jammy` (`Tools/linux.Dockerfile`). `install.sh` refuses an older glibc or a musl system with a message instead of installing a binary that cannot start.

The binary links against upstream curl, built in the image for linking only. Debian's libcurl tags its symbols with versions that Fedora, openSUSE, and Arch don't have, and their loader would print a warning on every run.

ffmpeg is optional. Core reads and writes WAV in Swift, and ffmpeg reads other audio, video, and images.

An Amazon Linux 2 build image would lower the floor, and doesn't work. On x86_64 the binary stops with a libcurl error on Ubuntu 22.04 and Rocky 9, whose curl is older than the one that image's Foundation expects.

`Tools/linux` runs any command in the build image, from a Mac or a Linux host, with this repo and core mounted. CI and the release workflow build through it too.

```
Tools/linux Tools/check                    # the commit gate on Linux
Tools/linux Tools/package linux-arm64      # dist/desertant-linux-arm64.tar.gz
Tools/linux-matrix                         # install that tarball into each distribution and smoke-test it
Tools/linux-matrix --ffmpeg ubuntu:24.04   # the same, with ffmpeg installed
Tools/smoke path/to/desertant              # one binary, end to end
```

`--arch x86_64` builds and tests the other architecture, under emulation on Apple silicon. `Tools/smoke` runs every model the platform supports, the file handling, and the errors a person sees. `Tools/smoke` fails on any log line on stderr it does not expect. CI and the release workflow run the same scripts through `verify.yml`.

## Windows

The Windows release is a zip, `desertant-windows-x86_64.zip`, with `desertant.exe` and every DLL the binary loads that Windows doesn't ship: the Swift runtime and Foundation. Core's Ant Kernels (`antkernels.lib` and `antgpu.lib`) link statically into `desertant.exe`. `Tools/package` finds the runtime DLLs by reading the COFF import table of each file it ships, so a new Swift library needs no list to update. A machine needs no Swift toolchain. It needs the Microsoft Visual C++ Redistributable, which Windows Update keeps patched. `install.ps1` checks for the redistributable and prints the `winget` command when it's missing.

`install.ps1` installs into `%LOCALAPPDATA%\Programs\desertant`, adds `da.exe` as a hard link to `desertant.exe`, and puts the folder on the user's PATH. Windows doesn't let a running `.exe` or a loaded DLL be overwritten, so `desertant update` renames them, and the next install removes the renamed copies.

The tools run in Git Bash, as in core's Windows CI. Core's `Tools/dal.sh` vendors the SHA-256-verified Ant Kernels static libraries into `Vendor/antkernels/windows-x64/lib`, so a Windows machine needs Git Bash, PowerShell, Python 3.12, and Swift on PATH. CI uses the same.

```
Tools/check                        # the commit gate
Tools/package windows-x86_64       # dist/desertant-windows-x86_64.zip
Tools/install                      # package, then install the zip with install.ps1
Tools/smoke path/to/desertant.exe  # one binary, end to end
```

`verify.yml` installs the zip with `install.ps1` on a runner without Swift, so a DLL the zip lacks fails the run there.

Core keeps downloaded models in Foundation's caches folder, which is the temp folder (`%TEMP%`) on Windows. `desertant doctor` prints the folder.
