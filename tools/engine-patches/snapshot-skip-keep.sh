#!/bin/sh
# Keeps the last good quick-boot snapshot when the engine cannot save the
# current session (any non-allowlisted Vulkan instance sets the skip flag, e.g.
# `cmd gpu vkjson`, Chrome, or Play services).
#
# Upstream deletes the snapshot in that branch, which makes the loss permanent:
# a crash or SIGKILL leaves the snapshot in place the same way, and a state that
# merely cannot be *saved* is not evidence that the stored one is unusable.
# Idempotent: re-running finds the marker and does nothing.
set -eu
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
QUICKBOOT="$ROOT/nemu-engine/aosp/external/qemu/android/android-emu/android/snapshot/Quickboot.cpp"

python3 - "$QUICKBOOT" <<'PY'
import sys
path = sys.argv[1]
s = open(path).read()
marker = 'Nemu: keep the snapshot from the last successful save'
if marker in s:
    raise SystemExit(0)
old = '''        Snapshotter::get().deleteSnapshot(c_str(name));
        SnapshotSkipReason vmReason = mVmOps.getSkipSnapshotSaveReason();'''
new = '''        // Nemu: keep the snapshot from the last successful save. A crash or
        // SIGKILL leaves it in place the same way, and deleting it here makes
        // the loss permanent even when the new state is what is incompatible.
        SnapshotSkipReason vmReason = mVmOps.getSkipSnapshotSaveReason();'''
assert old in s, 'delete site not found'
open(path, 'w').write(s.replace(old, new, 1))
print('snapshot-skip-keep patch applied')
PY
