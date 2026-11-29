# Development log

## 2026-11-29

- Uncommitted review groups files by path and retains independent index contents
  even when working-directory edits cancel them out relative to HEAD. Preview
  selection uses Git's change metadata, so staged deletions, renames and mode
  changes remain reviewable without reading every file's contents. File-level
  version switching shares the existing patch and context viewer; discarding
  continues to restore all uncommitted versions of the confirmed file together.

- Discard is a separate, explicitly confirmed mutation from worktree cleanup.
  It restores a file's index and working copy together to the worktree's own
  HEAD, and sends new files to macOS Trash. Confirmation snapshots include both
  sides of renames and distinct staged versions. The core rejects changed
  snapshots before mutation and reports partial completion if a later step
  fails; the app refreshes cleanup eligibility rather than deleting the
  worktree automatically.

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
