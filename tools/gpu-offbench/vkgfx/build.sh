#!/bin/bash
# Build the offscreen Vulkan fill stress for the guest (arm64 Android).
# Needs the Android NDK (glslc lives in its shader-tools/) and python3.
#   NDK=/path/to/ndk ./build.sh
set -euo pipefail
cd "$(dirname "$0")"
NDK="${NDK:-$HOME/Library/Android/sdk/ndk/27.1.12297006}"
GLSLC="$NDK/shader-tools/darwin-x86_64/glslc"
CC="$NDK/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android31-clang"
[ -x "$GLSLC" ] || { echo "glslc not found under $NDK" >&2; exit 1; }
[ -x "$CC" ] || { echo "clang not found under $NDK" >&2; exit 1; }

"$GLSLC" --target-env=vulkan1.1 -O fullscreen.vert -o fullscreen.vert.spv
"$GLSLC" --target-env=vulkan1.1 -O fill.frag -o fill.frag.spv
python3 - <<'PY'
for src, var, out in (("fullscreen.vert.spv", "vert_spv", "vert_spv.h"),
                      ("fill.frag.spv", "frag_spv", "frag_spv.h")):
    b = open(src, "rb").read()
    with open(out, "w") as f:
        f.write("#pragma once\n#include <stdint.h>\nstatic const uint32_t %s[] = {\n" % var)
        for i in range(0, len(b), 4):
            f.write("0x%08x,\n" % int.from_bytes(b[i:i+4], "little"))
        f.write("};\nstatic const unsigned %s_len = %d;\n" % (var, len(b)))
PY
"$CC" -O2 -fPIE -pie -o vkgfx vkgfx.c -lvulkan -lm
echo "built $(pwd)/vkgfx"
