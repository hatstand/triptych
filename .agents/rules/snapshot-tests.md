---
trigger: always_on
description: Run visual snapshot tests before committing iOS app changes, and stop to let the user inspect any snapshot diff instead of re-recording goldens silently.
---

# Snapshot Tests Before Committing

Visual snapshot tests must pass before committing any change under `ios/TriptychApp/`, `ios/TriptychCore/`, `ios/TriptychShareExtension/`, `ios/TriptychSnapshotTests/`, `ios/Triptych.xcodeproj/`, or `ios/project.yml`.

- **Run before committing:**
  ```bash
  ./ios/scripts/snapshot-tests.sh --result-dir .build/snapshot-results
  ```
  A full iPhone + iPad pass records a per-worktree stamp enforced by `.agents/hooks.json`. Commits touching only non-app paths (docs, `.agents/`, `scripts/`, backend/frontend dirs, etc.) skip this requirement.
- **If a snapshot test fails or diffs:**
  1. **Stop** — do not commit, and do **not** run `ios/scripts/snapshot-tests.sh --record` on your own.
  2. Tell the user which snapshot test(s) failed and export or point them to the visual diff attachments in `.build/snapshot-results/SnapshotTests-iPhone.xcresult` / `SnapshotTests-iPad.xcresult` (e.g. via `xcrun xcresulttool export attachments` or opening the `.xcresult`) so they can inspect the reference, failure, and diff images.
  3. Wait for the user to decide whether to fix the UI regression or approve re-recording goldens (`--record`), then re-run a full non-record pass to verify before committing.
