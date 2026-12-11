# Nemu (nemu-mac)

macOS client for Android emulator instances on Apple Silicon. `nemuctl` manages instances (AVDs): create, configure, boot, snapshot, install, launch. `NemuApp` is an AppKit player: it streams the emulator display over the emulator's gRPC controller into a Metal layer through a shared memory-mapped frame buffer, and forwards input (keymap, mouse, hardware buttons).

## Stack (majors)

- SwiftPM (tools-version 6.0; targets compile in Swift 5 language mode), macOS 13+, no Xcode project
- AppKit + Metal (`CAMetalLayer`); grpc-swift 1 + swift-protobuf, both pinned `exact:` in `Package.swift`
- Targets: `NemuCore` (instances, AVD creation via `avdmanager`, engine boot, adb, config files), `NemuGRPC` (emulator-controller client, `MappedFrameBuffer`), `nemuctl` (CLI), `NemuApp` (player)

## Commands

```bash
swift build                              # debug build of every target
swift build -c release --product nemuctl
scripts/make-app.sh [release|debug]      # → build/Nemu.app (ad-hoc signed, bundles nemuctl)
.build/debug/nemuctl                     # prints usage: list, create, config, boot, stop, snapshots, shot, install, launch, ...
build/Nemu.app/Contents/MacOS/NemuApp --player <name>
```

**Host requirements:** an Android SDK (`ANDROID_SDK_ROOT`, `ANDROID_HOME`, or the default `~/Library/Android/sdk`) with `emulator`, `platform-tools` and `cmdline-tools/latest`; Java (`JAVA_HOME` or Android Studio's bundled JBR); the system image named in `Engine.create`, installed with `sdkmanager`.

**State on disk:** `~/Library/Application Support/Nemu/` (`instances.json`, `keymaps/`), logs in `~/Library/Logs/Nemu/<avd>.log`, AVDs as `~/.android/avd/nemu_<id>`.

## The engine

- By default `NemuCore` boots the SDK's `emulator`. `NEMU_ENGINE_BIN` switches to a locally built engine (AOSP emulator + gfxstream), with `NEMU_ENGINE_DYLD_LIBRARY_PATH` for its libraries.
- The engine source is **not in this repo**. It is a separate AOSP checkout expected next to this repo as `nemu-engine/` (see `tools/engine-patches/display-oriented.sh`). That checkout tracks upstream read-only, so Nemu's engine changes are kept here as patch mails in `tools/engine-patches/` plus the idempotent `display-oriented.sh`.
- Debug and tuning env vars: `NEMU_STREAM_STATS`, `NEMU_STREAM_WIDTH` (default 576), `NEMU_INPUT_DEBUG`, `NEMU_UI_DEBUG`, `NEMU_NO_MMAP`, `NEMU_NO_SNAPSHOT=1`, `NEMU_NO_AUDIO=1`, `NEMU_UNDO_SECONDS`; `GFXSTREAM_CAPTURE_LAYER` defaults to `1`.

## Rules that cost

1. **Public repo.** No personal data, hostnames, IP addresses, emails, tokens or absolute home paths in code, docs, logs you commit, or commit messages.
2. **Don't hand-edit `Sources/NemuGRPC/Generated/`.** Regenerate from `emulator_controller.proto` with protoc plugins that match the pinned grpc-swift / swift-protobuf, and bump the pins and the generated code together.
3. **Keep the AVD `target=` rewrite in `Engine.create`.** `avdmanager` writes `target=android-0`, which makes the emulator silently fall back to TCG (software CPU) instead of HVF.
4. **Engine changes go in as patches** in `tools/engine-patches/`, never as edits only in the local engine checkout.

## Docs map

- `docs/PERFORMANCE.md`: streaming pipeline, composition modes, guest tuning, how to reproduce a measurement
- `tools/engine-patches/`: engine patches and how they apply
- `tools/gpu-offbench/`: offscreen GLES3 benchmark APK, built without Gradle (`build.sh`)

**Status:** tracked outside this repo, in the maintainer's workspace `STATUS.md`.
