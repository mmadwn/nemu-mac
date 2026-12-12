# Performance notes

## Streaming pipeline

- The engine streams either the composed display or a directly captured HWC
  layer (`GFXSTREAM_CAPTURE_LAYER`, on by default in `Engine.boot`).
- Direct capture is used only when the topmost full-screen layer is opaque;
  transparent windows (launcher) fall back to composed capture so the
  wallpaper and icons stay visible.
- Frames arrive display-oriented: the engine keeps the display aspect when
  sizing screenshots, and the player shows them as delivered (window aspect and
  touch mapping follow the frame dimensions).

## Minetest stutter tuning (guest)

Measured in-world (walking + camera rotation), 576x1280 gRPC stream, 60 Hz
display.

| Settings                    | fps   | p95       | p99       | jank |
|-----------------------------|-------|-----------|-----------|------|
| `vsync=true,  fps_max=60`   | 57–60 | 18–34 ms  | 18–38 ms  | 0–5% |
| `vsync=false, fps_max=60`   | 58–59 | 18–20 ms  | 34–37 ms  | 2–3% |
| `vsync=false, fps_max=65`   | 59–61 | 18–19 ms  | 18–21 ms  | 0%   |

Applied in the guest `minetest.conf`:

```
vsync = false
fps_max = 65
```

`vsync=false` removes `eglSwapBuffers -> dequeueBuffer` waits; a cap slightly
above the refresh rate keeps a frame ready at every vblank and removes the
periodic double frames.

Perfetto (fps65, 12 s walking): main-thread Running slices >16.67 ms = 0,
`waitForBufferRelease` = 0, SurfaceFlinger `present` max ≈ 11 ms.

## Composition modes

During heavy gameplay SurfaceFlinger uses client (GPU) composition: HWC sees a
single 720x1600 opaque layer, so direct layer capture has nothing extra to
select. Device-composition scenes (e.g. the death screen) expose the app layer
and stream at its natural aspect (576x259 for 1600x720).

## Reproduce

```sh
adb shell perfetto -o /data/misc/perfetto-traces/tune.pftrace -t 12s \
  sched gfx view am wm hal freq idle
NEMU_STREAM_STATS=1 build/Nemu.app/Contents/MacOS/NemuApp --player <name>
```

## Vulkan workload + two-instance soak (2026-12-12)

Host: M5, 16 GB, macOS 26.5.2; engine = this fork (36.1 base). Two instances booted at
once: `Test` (4 GB, 4 vCPU, display preset 1600x720) and `EngineTest` (4 GB, 4 vCPU).

Workloads:

- `Test`: SuperTuxKart 1.4 (F-Droid APK) in a story-mode race. STK's Android build is
  **GLES** (`dumpsys gfxinfo` reports `Pipeline=Skia (OpenGL)`), so this exercises the 3D
  game path, not guest Vulkan.
- `EngineTest`: a native arm64 Vulkan compute stress (`vkstress`, NDK, one 262144-wide
  dispatch × 8 per submit, device `Goldfish GFXStream (Apple M5)`, API 1.2.293). 256 KiB
  of storage-buffer traffic per dispatch, 900 s.

Results:

| Metric | Value |
|---|---|
| Vulkan stress | 255,705 submits / 2,045,640 dispatches over 900 s = **2,273 dispatch/s** sustained |
| Same stress, single instance (earlier) | 2,774 dispatch/s → **−18%** with a second instance + game load |
| Stream, Test | every 30 s sample served a frame (`nemuctl shot`), PNG 1.02 → 1.13 MB as the race animated |
| Stream, EngineTest | served a static 772 KB frame each sample |
| Engine processes | 0.64–0.88 CPU (ps); RSS swung 0.10–1.01 GB per engine (page cache/reclaim), no monotonic growth |
| Host swap | 8.4 GB used at the start of the window, 8.0 GB at the end (system-wide, not engine-only) |
| Crashes / fatals | none in either engine log |
| Shutdown | both reported `Not saving state` (Vulkan instance seen); the stored snapshot was **kept**, not deleted (`snapshot-skip-keep`) |

Limit: no downloadable Vulkan game APK was found for this image, so Vulkan here is a
sustained compute load (ALU + buffer traffic) rather than a fill-rate rendering game.

## Vulkan graphics fill stress (2026-12-12)

`tools/gpu-offbench/vkgfx` renders a full-screen triangle N times into an
offscreen 1024×1024 RGBA8 image in one render pass over the guest Vulkan stack
(`vulkan.ranchu.so` → gfxstream → MoltenVK), with a 64-FMA fragment shader and a
per-draw push constant. One pixel is read back afterwards; a non-zero value
proves the fragment shader ran.

| Draws per frame | Shaded pixels/s | Frames/s |
|---|---|---|
| 8 | 5.6 Gpix/s | 672 |
| 32 | 29–53 Gpix/s | 855–1591 |
| 256 | 298 Gpix/s | 1111 |
| 1024 | 415 Gpix/s | 387 |

Readback after a run: `px=10,13,17,255` (non-zero → shading happened).

Read this as an **upper bound on rasterization**, not a fill-rate figure:

- the count includes overdraw inside a single pass, and a tiled GPU keeps each
  tile on-chip until the pass ends (no DRAM write per draw);
- the shader is cheap, so this is not ALU-bound either;
- the same stack was suspiciously fast at high draw counts (throughput grows
  with draws/frame), which points at tile-level overdraw merging rather than
  raw pixel work;
- additive blending (to force ROP read-modify-write) returned an empty readback
  on this stack, so blending stays off.

For game-like fill behaviour use a real game (Minetest/STK measurements above);
vkgfx is for comparing stacks and spotting regressions, not for a hardware
number.

## Real Vulkan game: Godot 4.3 platformer (2026-12-12)

First real game-engine run over the guest Vulkan path, not a synthetic harness.

- Guest: Test (Android 36.1 arm64, 4 vCPU / 4 GB), 720x1600 @320 dpi,
  streamed landscape 1600x720.
- App: Godot **4.3-stable**, `godot-demo-projects` `3d/platformer` (branch 4.3),
  Forward Mobile renderer (Vulkan), debug export, arm64, 27 MB APK.
- Launch: `nemuctl install Test platformer43.apk`, `nemuctl launch Test
  org.godotengine.platformer3d`; FPS from an autoload printing
  `Engine.get_frames_per_second()` to logcat every 5 s.

Result:

```
I godot: Vulkan 1.2.293 - Forward Mobile - Using Device #0: Apple - Goldfish GFXStream (Apple M5)
I godot: FPS 60 draw_calls 180      (steady state, 13 samples)
```

- 59-61 FPS for a minute after warm-up (37-51 during the first ~40 s), 180 draw
  calls, vsync-capped; no Vulkan errors or mvk errors in logcat.
- Touch input works: a swipe moved and turned the character; two captures
  differ.
- Field of view, directional shadows, textures and lighting all render.

Godot **4.7.2** does not run the same project on this driver:

```
[mvk-error] program_source:295:680: error: 'sampler' attribute parameter is out of bounds:
            must be between 0 and 15
[mvk-error] VK_ERROR_INVALID_SHADER_NV: Fragment shader function could not be compiled
ERROR: Couldn't create Vulkan graphics pipelines (VkResult error -1000012000)
```

Metal caps inline samplers at 16 per stage; the device correctly reports
`maxPerStageDescriptorSamplers=16`, but the 4.7 Forward Mobile scene shader
binds 17. This is the upstream Godot regression tracked as godotengine/godot
#123421 (4.1-4.3 unaffected), not an engine bug: 4.3 runs, 4.7 fails on the
same device and driver.

Caveat: an open-source demo game, not a commercial title, and the 60 FPS
vsync cap hides headroom. The 4.7 result means a current Vulkan game that
keeps more than 16 samplers per stage will fail on MoltenVK regardless of the
emulator.
