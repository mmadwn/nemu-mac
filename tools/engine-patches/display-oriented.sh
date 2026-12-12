#!/bin/sh
# Adds GFXSTREAM_DISPLAY_ORIENTED support to the vendored emulator engine.
# Idempotent: re-running finds the marker and does nothing.
set -eu
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
QEMU="$ROOT/nemu-engine/aosp/external/qemu"
GFX="$ROOT/nemu-engine/aosp/hardware/google/gfxstream/host"

python3 - "$QEMU/android/android-grpc/services/emulator-controller/server/src/android/emulation/control/EmulatorService.cpp" "$GFX/FrameBuffer.cpp" <<'PY'
import sys
svc, fbo = sys.argv[1], sys.argv[2]
s = open(svc).read()
marker = 'GFXSTREAM_DISPLAY_ORIENTED'
if marker not in s:
    old = '        auto rotation = ScreenshotUtils::deriveRotation(mAgents->sensors);\n'
    new = old + '''        // Nemu: deliver display-oriented frames without a host rotation; the
        // client aspect-fits the frame it gets.
        if (getenv("GFXSTREAM_DISPLAY_ORIENTED") != nullptr) {
            rotation = Rotation_SkinRotation_PORTRAIT;
            xaxis = 0; yaxis = 0; zaxis = 1;
        }
'''
    assert old in s
    s = s.replace(old, new, 1)
    open(svc, 'w').write(s)

f = open(fbo).read()
if marker not in f:
    old = '''        if (cw > 0 && ch > 0 && maxW > 0 && maxH > 0) {
            double scale = std::min((double)maxW / cw, (double)maxH / ch);'''
    new = '''        // Nemu: display-oriented frames keep the streamed layer's own aspect,
        // scaled down only when it does not fit the requested (or client
        // mmap) box, never upscaled.
        const bool displayOriented = getenv("GFXSTREAM_DISPLAY_ORIENTED") != nullptr;
        if (cw > 0 && ch > 0 && maxW > 0 && maxH > 0) {
            double fit = std::min((double)maxW / cw, (double)maxH / ch);
            double scale = displayOriented ? std::min(1.0, fit) : fit;'''
    assert old in f
    f = f.replace(old, new, 1)
    open(fbo, 'w').write(f)
print('display-oriented patch applied')
PY

# The engine reads feature flags from objs/lib/advancedFeatures.ini. Without
# it androidboot.* stays on the kernel cmdline, which Android 16 images ignore,
# and init panics before first-stage mount. `scripts/build-engine.sh` stages
# this file (plus Qt and Vulkan) through install_prep/all; keep this fallback
# for trees that were not rebuilt with it.
OBJS="$ROOT/nemu-engine/aosp/external/qemu/objs"
INI="$ROOT/nemu-engine/aosp/external/qemu/android/data/advancedFeatures.ini"
if [ -d "$OBJS" ]; then
    mkdir -p "$OBJS/lib"
    cp -n "$INI" "$OBJS/lib/advancedFeatures.ini" 2>/dev/null || true
fi
