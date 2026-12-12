@AGENTS.md

## Claude-specific

- Verify through the real surface: build the app, boot an instance, then inspect the player window.
  A green build is not proof that the stream, input mapping, or orientation is correct.
- After editing `tools/engine-patches/`, rerun `scripts/build-engine.sh`; the patches are idempotent
  and the script validates the staged runtime files.
- Keep status and changelog out of this repo; record them where the workspace keeps status.
