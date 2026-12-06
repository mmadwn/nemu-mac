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
