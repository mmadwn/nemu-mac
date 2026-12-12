# vkgfx — offscreen Vulkan fill stress

Same path as the engine's guest Vulkan (`vulkan.ranchu.so` → gfxstream →
MoltenVK/Metal), but without a swapchain: render a full-screen triangle N times
into a 1024×1024 RGBA8 image in one render pass, then read one pixel back.

The fragment shader does 64 FMA per pixel and mixes in a per-draw push constant,
so each draw's output differs and the driver cannot fold the loop across draws.

## Build

```sh
NDK=/path/to/ndk ./build.sh     # needs NDK clang + glslc (shader-tools/)
adb push vkgfx /data/local/tmp/ && adb shell chmod 755 /data/local/tmp/vkgfx
```

## Run

```sh
adb shell /data/local/tmp/vkgfx <seconds> <draws-per-frame>
# e.g. adb shell /data/local/tmp/vkgfx 10 32
```

Prints per-second `mpix_s` (shaded pixels/s) and a final line with the
readback pixel; a non-zero readback proves the fragment shader ran.

## What the number is and is not

- Pixels counted = 1024×1024 × draws, so it includes overdraw.
- A tiled GPU keeps each tile on-chip until the pass ends, so this is an
  **upper bound on rasterization throughput**, not DRAM fill bandwidth.
- The shader is deliberately cheap; this is not an ALU benchmark.
- Additive blending (to force ROP read-modify-write) produced an empty readback
  on this stack, so the harness leaves blending off.
- Measured on the M5 host through the emulator (2026-12-12): 5.6 Gpix/s at 8
  draws, ~29–53 Gpix/s at 32, 298 at 256, 415 at 1024. See
  `../../docs/PERFORMANCE.md`.
