# Building Euro-Office DesktopEditors

This directory holds everything needed to build **Euro-Office DesktopEditors**
(a fork of ONLYOFFICE DesktopEditors) from source, on Linux, Windows, and macOS.

If you just want to build, go straight to your platform:

- **[Linux](./linux/README.md)** — a Docker-based build (`docker buildx bake`)
- **[Windows](./windows/README.md)** — a PowerShell-driven MSVC build (`build.ps1`)
- **[macOS](./macos/README.md)** — a native CMake + Xcode build

The rest of this page explains the model all three platforms share. Read it
once and the platform guides will make a lot more sense.

## Prerequisites (all platforms)

This is a *super-repository*: almost none of the source lives here directly. The
real code is in submodules — `core`, `core-fonts`, `desktop-apps`, `desktop-sdk`,
`dictionaries`, `document-templates`, `sdkjs`, `sdkjs-forms`, `web-apps`. You
**must** check them out before building:

```sh
git clone https://github.com/Euro-Office/DesktopEditors.git
cd DesktopEditors
git submodule update --init --recursive
```

Every command in these guides assumes you are running from the **repository
root** (the directory that contains this `build/` folder), not from inside
`build/` itself.

## The big picture: three jobs, two platforms, one definition

A full release is produced by three jobs in the **"Build (Windows/Linux)"** CI
workflow:

| Job             | Runs on          | Produces                                                                       |
| --------------- | ---------------- | ------------------------------------------------------------------------------ |
| `build-common`  | Linux / Docker   | the JS + WASM **editors web payload** ("common"), published as `common-files`  |
| `build-linux`   | Linux / Docker   | the desktop app + Linux packages                                               |
| `build-windows` | Windows / MSVC   | the desktop app + ZIP and Inno installer (optionally an MSI)                   |

The single most important thing to understand:

> **Both `build-linux` and `build-windows` consume the output of `build-common`.**

`build-common` compiles the web editors (HTML/JS) and the core WASM once, on
Linux, because that part is platform-independent. The two desktop builds then
overlay that payload onto the native application they compile. So when you build
the desktop app, you don't rebuild the editors — you **supply** them. How you
supply them differs per platform and is covered in each guide.

## Build *definition* vs. build *orchestration*

The build is split into two layers, and keeping them straight is the key to
understanding why there are two very different-looking build systems here:

- **The build definition** — *what* to compile and how to link it — lives in
  **`desktop-apps/win-linux/CMakeLists.txt`**. This is a single, shared,
  cross-platform CMake project. It is the same on Linux and Windows. It is
  configured and built by **`desktop-apps/scripts/build.sh`** (Linux, macOS) and
  **`build.ps1`** (Windows), which link core as a package: the prebuilt one
  from the build cache for the `core` checkout, or core built first when there
  is none or `core` has local changes (see `core/scripts/core_package.py`).
  The editors' WebAssembly modules come from core's `wasm/engine` package the
  same way (`build/fetch-core-wasm.sh`, bake variable `CORE_WASM_PACKAGE`).

- **The orchestration** — provision a toolchain, fetch dependencies, invoke
  CMake, run post-build steps, package — is **per-platform**:
  - Linux: a Dockerfile driven by `docker-bake.hcl` (see [linux/](./linux/README.md))
  - Windows: `windows/build.ps1` (see [windows/](./windows/README.md))

Both orchestrators do essentially the same sequence — build through
desktop-apps' build script, install, overlay the common payload, generate fonts
and theme thumbnails, package — just with platform-appropriate tooling.

### Why not just use Docker for both?

The native Windows toolchain (MSVC, Qt, CEF, the v8 engine, the Windows SDK)
cannot be hermetically containerized on the standard hosted runners the way the
Linux toolchain can, and a Linux container obviously can't emit Windows binaries.
So the Linux build is a clean, reproducible Docker build, while the Windows build
is a script that provisions and runs against the host. The asymmetry is
deliberate, not an oversight.

## Shared concepts

These apply to both platforms; the platform guides won't repeat them.

### Dependencies via vcpkg (manifest mode)

Native third-party libraries are resolved by **vcpkg in manifest mode**. The
manifest and its version pins live in **`core/vcpkg.json`** (`VCPKG_MANIFEST_DIR`
points CMake at `core`). The exact dependency versions are pinned through the
manifest's `builtin-baseline`, so a fresh checkout of vcpkg still resolves the
same versions. If a bleeding-edge vcpkg HEAD ever misbehaves, check out the
baseline commit referenced in `core/vcpkg.json`.

### Compiler caching + the Ninja generator

Both builds use a compiler cache to avoid recompiling unchanged translation
units — **ccache** on Linux, **sccache** on Windows — wired in through
`CMAKE_C_COMPILER_LAUNCHER` / `CMAKE_CXX_COMPILER_LAUNCHER`. Because of that,
**both builds use the Ninja generator**: MSBuild ignores the compiler-launcher
variables, Ninja honours them. The cache is optional locally (the build just runs
slower without it) but strongly recommended in CI.

### Versioning and branding

In CI, `PRODUCT_VERSION` and `BUILD_NUMBER` come from the tag (`v9.3.6` →
`9.3.6` / `0`, `v9.3.6-rc.1` → `9.3.6` / `0~rc.1`), otherwise from `VERSION.txt`
and `dev.1`. They can be overridden locally:

| Variable                          | Meaning                                  | Default                |
| --------------------------------- | ---------------------------------------- | ---------------------- |
| `PRODUCT_VERSION`                 | marketing version                        | `VERSION.txt`          |
| `BUILD_NUMBER`                    | build identifier                         | `dev.1`                |
| `COMPANY_NAME` / `PRODUCT_NAME`   | shown in the app's About page            | `Euro-Office` / `DesktopEditors` |

### In-app updates (Windows, macOS)

Sparkle (macOS) and WinSparkle (Windows) read a signed feed. A brand's
releases have an updater when its `updater` field in the build workflow's
brand list is true and its public key is set; other builds when `updater_test`
is true (Euro-Office only, since only its packages go to `updater-test`) and
the test key is set. Make a key pair with `build/updates/appcast.py genkey`.
`build/updates/test_versions.py` checks that the versions sort as releases do.

| Repository setting                        | Kind     | Used by                                       |
| ----------------------------------------- | -------- | --------------------------------------------- |
| `UPDATE_TEST_PUBLIC_KEY`                  | variable | builds of no tag                              |
| `UPDATE_TEST_PRIVATE_KEY`                 | secret   | manual runs with `publish_updater_test`       |
| `EURO_OFFICE_UPDATE_PUBLIC_KEY`           | variable | Euro-Office releases                          |
| `EURO_OFFICE_UPDATE_PRIVATE_KEY`          | secret   | `update-feeds` on tags                        |
| `NEXTCLOUD_OFFICE_UPDATE_PUBLIC_KEY`      | variable | Nextcloud Office releases                     |
| `NEXTCLOUD_OFFICE_UPDATE_PRIVATE_KEY`     | secret   | `update-feeds.yml`, run by hand               |

The feeds sign the files on the release, so they come last. Euro-Office
releases get them from the build workflow. Nextcloud Office is code-signed by
hand (`windows/sign-package.ps1`), so once its signed files are uploaded run
`gh workflow run update-feeds.yml -f tag=<tag> -f brand=nextcloud-office`.

Releases look for updates in the brand's latest release
(`releases/latest/download/<brand>-appcast-<macos|windows>.xml`), other builds
in this repository's `updater-test` pre-release. To test: run the workflow by
hand with `publish_updater_test` twice and update the first build to the
second.

## Where to go next

- Building on **[Linux](./linux/README.md)**
- Building on **[Windows](./windows/README.md)**
- Building on **[macOS](./macos/README.md)** (staging automated, native build + Xcode still manual)