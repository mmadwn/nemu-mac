# nemu-mac

Android emulator for macOS: a Swift + Metal client that streams frames from a locally built
AOSP emulator engine (qemu + gfxstream) over gRPC. Public repo.

## What

- `NemuApp` — AppKit GUI: instance list, create/delete (Trash + undo), boot/cold boot, snapshots,
  log viewer, logcat, APK install with progress/cancel, multi-instance.
- `nemuctl` — CLI over the same core: list/create/boot/stop, snapshots, `shot`, install/apps/launch.
- `NemuCore` — instances, AVD/AVD config, engine spawn/stop, paths.
- `NemuGRPC` — emulator-controller client: screenshot stream (mmap zero-copy), unary frames,
  touch/key/wheel, audio.

## Stack

Swift 6 (language mode 5) · SwiftPM · AppKit · Metal (CAMetalLayer, no-copy MTLBuffer view over the
emulator's mmap region) · grpc-swift 1.24.2 · swift-protobuf 1.28.2 · macOS 13+.

The engine is a separate local AOSP checkout (default `../nemu-engine`, override with
`NEMU_ENGINE_DIR`); it is not vendored here.

## Commands

```bash
./scripts/build-engine.sh   # apply engine patches, ninja install_prep/all, validate staged files
./scripts/make-app.sh       # swift build release + assemble build/Nemu.app (ad-hoc signed)
swift build                 # compile only
swift build -c release --product NemuApp
```

No test target: verify by building and driving the app/stream (`docs/PERFORMANCE.md` records the
harness and ceilings).

## Rules that cost

- **Build the engine through `build-engine.sh`**, not the bare qemu target. `install_prep/all` is
  what stages `lib64/*.dylib`, Qt, Vulkan and `lib/advancedFeatures.ini`; without it the launcher
  fails in dyld, crashes in the GL translator, or panics in Android init (no bootconfig).
- **Engine env:** `GFXSTREAM_CAPTURE_LAYER=1` streams the app's HWC layer instead of the composed
  panel; `GFXSTREAM_DISPLAY_ORIENTED=1` keeps that layer's aspect/rotation (the client then only
  aspect-fits and applies no rotation).
- **Snapshots:** the engine patch `snapshot-skip-keep` stops Quickboot from deleting the stored
  snapshot when a save is skipped (any non-allowlisted Vulkan instance). Keep it; quick boot is
  feature-specific — a snapshot saved with guest Vulkan off will not load with Vulkan on.
- **Landscape preset** is `wm size <h>x<w>` on the guest, not host rotation. The client reshapes
  from `wm size` and crops composed panel frames to the logical display.
- **Mmap stream:** frame width must keep the row stride 16-byte aligned (the client caps width to a
  multiple of 36); a frame whose size equals the requested panel box is the composed panel, not a
  captured layer.
- Public repo: no personal paths, emails, hosts, or credentials.

## Docs map

| Path | What |
|---|---|
| `docs/PERFORMANCE.md` | stream/GPU ceiling measurements, offscreen harness, tuning knobs |
| `tools/engine-patches/` | source patches applied to the AOSP engine (+ exported qemu commits) |
| `tools/gpu-offbench/` | offscreen GPU benchmark used for the ceiling numbers |
