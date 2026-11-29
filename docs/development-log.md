# Development log

## 2026-11-29

- Git rejects ordinary worktree removal when the index or working directory is
  dirty, even when all pending contents already exist on the remote default
  branch. The cleanup preflight now checks every pending disk and index version
  against the current target and uses a single `--force` only for a verified
  match. Submodule entries prevent this exception because their working
  directories require a separate inspection. Branch and lock protections remain
  part of the same preflight.
- `git diff <target>` does not account for untracked files. Cumulative comparisons
  reconcile those files with the target so matching contents disappear and
  differing contents are displayed as one modification.
- The selected-file viewer uses `@pierre/diffs` in a local WebView; native
  navigation and cleanup decisions remain in Swift. Bundle-resource containment
  checks normalize both paths consistently, including macOS `/private/tmp`
  aliases used by development builds.
