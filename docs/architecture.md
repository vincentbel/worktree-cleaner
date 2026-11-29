# Worktree Cleaner Architecture

Status: Accepted  
Last updated: 2026-11-29

## Product goal

Worktree Cleaner is a native macOS application for discovering Git repositories
under a user-selected directory, inspecting their worktrees, and providing
conservative cleanup recommendations. It is aimed at developers who create many
worktrees for parallel agent tasks and need one place to understand their state
and disk usage.

## Confirmed technical decisions

- Build a native macOS application with Swift 6 and SwiftUI.
- Support macOS 14 and later so the app can use Observation and
  `NavigationSplitView` without compatibility wrappers.
- Use a standard Xcode application target for the app shell and a local Swift
  package named `WorktreeCore` for Git and domain logic.
- Use Foundation `Process` to invoke Git directly. Do not use a shell or embed
  libgit2.
- Keep UI state in a small `@Observable`, `@MainActor` store. Do not introduce a
  third-party state-management framework.
- Persist the configured base-directory list plus a small, discardable cache of
  root-to-repository associations, the last scope and project selection, and
  disk-usage measurements in `UserDefaults`. Git status remains derived at
  runtime, so the first version does not need a database.
- Distribute the first version with Developer ID signing and notarization, with
  App Sandbox disabled. This allows a repository below the selected root to
  reference registered worktrees outside that root.
- Use Sparkle 2 for direct-distribution updates. Update archives and the appcast
  are EdDSA signed, and release builds remain Developer ID signed and notarized.
  The same signed and notarized DMG serves manual installation and automatic
  updates, with the app and an Applications shortcut at the volume root.
  The public source repository also hosts GitHub Release assets and the appcast,
  so the application can update without embedding a shared GitHub credential.
- Keep local screenshot demos in the main branch. Compile all app-side demo
  behavior only under `#if DEBUG`; Release apps contain no demo launch hooks or
  workspace persistence overrides. Generate disposable repositories with the
  development script outside the app bundle, and check the exported Release app
  for demo code and fixtures before packaging.

## Module seam

`WorktreeCore.GitWorkspace` is the public seam used by the app and by integration
tests. Its initial responsibilities are deliberately small:

1. Stream logical Git repositories found below a directory.
2. Produce a Git-state worktree snapshot for a discovered repository.
3. Stream disk-usage measurements for that snapshot separately.
4. Perform a preflight check and remove an eligible linked worktree.
5. Return cumulative file changes for staged, unstaged, ahead, behind, and direct
   comparisons, unified uncommitted files and their preview versions, plus a
   selected file's patch and on-demand full contents.
6. Prepare and execute a confirmed discard of one file's or all uncommitted
   changes, with a fresh check of the confirmed contents before mutation.

Git command execution, output parsing, traversal, bounded concurrency, disk
measurement, and recommendation rules remain implementation details behind this
seam. Tests exercise the public behavior against temporary real Git repositories
instead of mocking internal collaborators.

## Repository discovery

The app accepts multiple base directories. Exact duplicates and parent/child
overlaps are rejected so a subtree is not intentionally scanned twice. Each
configured root is still independent: an inaccessible root remains configured
and reports its own scan error instead of hiding cached projects from every
other root.

The scanner recursively looks for both `.git` directories and `.git` files. Each
candidate is validated with Git rather than accepted from its filesystem shape
alone. A validated logical repository is emitted immediately; the app updates
the sidebar without waiting for the rest of that directory to finish.

- `git worktree list --porcelain -z` identifies the main working-tree root and
  validates that the candidate belongs to a registered worktree set. The same
  output supplies the number of extra linked worktrees shown in the sidebar, so
  discovery does not run status checks for every repository.
- `git rev-parse --git-common-dir` identifies the shared repository metadata.
- The normalized common Git directory is the logical repository identity. This
  prevents a linked worktree from appearing as a second project in the sidebar,
  including when the main worktree and a linked worktree are discovered under
  different configured roots. The catalog retains every root association so a
  directory-scoped filter still shows the project in both places.
- Finding a repository does not stop traversal of its ordinary subdirectories,
  so nested repositories and submodules remain discoverable.
- The scanner does not descend into `.git`, does not follow directory symbolic
  links, and stops traversing common generated or dependency directories. The
  skipped names cover Swift/Xcode, Node, Python, Java, Rust, Terraform, CocoaPods,
  Carthage, vendored dependencies, and common build/cache output.
- Cancellation stops traversal between filesystem entries. Starting another
  scan for the same root supersedes its previous stream so stale results cannot
  update the UI. At most two configured roots scan concurrently; additional
  roots wait in order while each active root continues publishing repositories
  progressively.

## Worktree inspection

Machine-readable Git output is the source of truth:

- `git worktree list --porcelain -z`
- `git status --porcelain=v2 --branch -z`
- `git rev-parse`
- `git merge-base --is-ancestor`
- `git for-each-ref --contains=<HEAD> refs/heads/`

A worktree snapshot can contain its path, HEAD, branch or detached state, main
worktree flag, lock/prunable state, tracked and untracked changes, conflicts,
upstream divergence, and cleanup recommendation. Disk usage is not part of this
blocking snapshot.

Inspection supplies `--expire now` when listing worktrees so stale registrations
remain visible immediately. A directory or its `.git` file may be missing; a
prunable record does not imply that the directory and its files are gone. Such a
record has no filesystem status or worktree disk measurement. An unlocked linked
worktree record is eligible for registration cleanup.

Snapshots include the committer timestamp of each current HEAD. Unique HEADs
are read in bounded batches with `git log --no-walk --ignore-missing`, so shared
commits are resolved once and the app does not spawn a query for every row.
Unavailable commit objects produce an unknown date for the affected rows.
Uncommitted edits do not change this timestamp. Targeted removal preflights
do not request this display metadata.

The app shows Git status first, then checks for squash merges. Worktree commit
subjects locate candidates in recent first-parent history on the cleanup target.
On every path changed by the worktree, both the old and new Git objects and
file modes must match the candidate's change from its first parent. Positive
matches are cached for the current target and worktree HEAD. A separate
comparison checks staged, working-tree and untracked contents against the target,
including Git object identities, executable modes, symlink targets and deletions.
Uncommitted contents may be removed when every changed file is verified as saved
on the target, including any distinct staged version. Different or unverified
contents still block removal. Worktrees containing submodule entries remain
ineligible for removal while dirty, because removing them would also delete
submodule working directories that this comparison does not inspect.

The cleanup target is `refs/remotes/origin/HEAD`. After opening or refreshing a
project with linked worktrees, the app checks `origin` in the background. It
fetches the remote's default branch only when its tracking reference is missing
or outdated, then updates `origin/HEAD` if needed. It never guesses the branch
name, fetches unrelated branches, or changes checked-out files. The local
snapshot remains visible while synchronization runs, with cleanup disabled until
it finishes. Switching projects cancels the previous synchronization. Errors
are shown alongside the local snapshot; without a usable local target, worktrees
remain ineligible for cleanup.

## Cleanup safety policy

Saved agent projects affect automatic batch selection. `WorktreeCore.AgentProjectCatalog`
reads Codex's current versioned state database through the system SQLite3 library
with a read-only connection. It reads Claude Desktop's account-scoped
`local-agent-mode-sessions/<organization>/<account>/spaces.json` files for explicit
Code folder bindings (`ccdFolderPath`). A saved project folder matches a worktree
when it is the worktree root or lies inside it, after resolving symbolic links.

Project reads run separately from Git inspection, in a background actor, when a
repository is opened or refreshed. File size, modification time, and identity
cache unchanged sources; the Codex database's WAL is included in that check.
Read failures are logged and preserve the last successful source snapshot.
Without a successful initial read, automatic batch selection waits for a
successful refresh. Missing source files are an ordinary empty project list.

Associated rows show the application's official icon with a hover popover naming
the project, its folder, and the reason it is not selected by default. The native
icon view clips to its 16-point bounds so mouse tracking covers only the visible
icon. Installed application icons are loaded once. Bundled fallbacks come from
Codex's supplied `icon-codex-light.png` and Claude Desktop's supplied `electron.icns`
artwork.
Individual selection, Shift selection, Select All, and single-row cleanup
remain available under the existing Git eligibility checks. Explicit selection
and deselection survive refreshes; a newly associated worktree loses only its
automatic selection. Directory-removal confirmation explains when selected
project folders will become unavailable.

The UI uses the phrase "cleanable based on local Git checks" rather than
claiming absolute safety. A high-confidence cleanup recommendation requires all
of the following:

- It is not the main worktree.
- Its directory still exists.
- It is not locked.
- It has no uncommitted contents, or every staged, modified and untracked entry
  is verified as saved on the target. Conflicts and unverified entries block removal.
- Its HEAD is an ancestor of the target, or its changes match a commit on the
  target and a local branch keeps the original commits reachable.
- The same checks pass again immediately before removal.

A user may also explicitly remove a linked worktree with no unique uncommitted
contents whose merge is
unconfirmed. The UI must name the target branch, use a
stronger destructive warning, and explain that the worktree directory cannot be
restored automatically. A local branch must preserve the commits. For a detached
HEAD, inspection checks whether any local branch contains that commit, including
when the branch has advanced beyond it. The recommendation and single-removal
confirmation name one preserving branch, selected in refname order. Remote
tracking refs and tags alone do not qualify for this override. The final preflight
repeats the local-branch containment check and still rejects main, missing,
locked, or worktrees with unique or unverified uncommitted contents. An
unavailable cleanup target is not enough evidence to offer this override.

Removal uses `git worktree remove <absolute-path>`. It adds a single `--force`
only when the final preflight finds uncommitted contents and verifies every one
against the current target again. This does not bypass main-worktree, branch
preservation, lock, conflict or submodule checks. Removal never deletes the
associated branch as a side effect. Batch cleanup
removes selected missing-directory registrations individually with `git worktree
remove <absolute-path>`. When the directory survives but its `.git` file is
missing, cleanup removes only the unique administrative directory under the
common Git directory's `worktrees` folder whose `gitdir` points to that path.
Git's `worktree prune` command has no per-record selector. Registration cleanup
repeats inspection and checks the lock and missing `.git` file immediately before
removing that administrative directory. It preserves unselected registrations,
branches, and all existing working-directory files.

The separate record-pruning action uses `git worktree prune --expire now`.
Pruning requires an explicit confirmation, repeats inspection as a preflight,
rejects a restored or locked target record, and may remove every stale unlocked
registration in that repository. It never deletes branches or existing worktree
files.

Batch removal selects worktrees currently classified as `cleanable` and unlocked
missing linked worktree registrations by default, except those associated with
saved agent projects.
Worktrees classified as `notMerged` with no unique uncommitted contents can also
be selected explicitly when
a local branch keeps their commits reachable, including detached worktrees.
An unmerged detached HEAD without a preserving local branch receives its own
non-removable recommendation until the user creates a branch. Other blocked
worktrees, the main worktree, and existing worktrees with unavailable cleanup
targets cannot be selected for the batch. The main table keeps status,
measured size, recommendation, and path visible while the user makes the
selection. A stronger destructive confirmation presents the total only in its
title, then shows merged, unmerged, and leftover-record counts as a single
vertical breakdown so the categories cannot be mistaken for additional selected
items. User-facing
copy distinguishes unique uncommitted changes, which would be lost with their
directory, from committed-but-unmerged code that remains reachable from its
branch.
Removal runs sequentially and repeats the applicable
directory-removal or registration-cleanup preflight immediately before every
item; a failed item is reported and skipped without stopping the remaining
confirmed removals. Git branches are preserved for every successful item.
Each removal reads the current Git worktree list and inspects only the selected
target. Existing worktrees receive fresh status and ancestry checks;
registration-only cleanup checks the record's path and lock state. Removal
completes the mutation without producing a repository snapshot. The UI refreshes
once after a single removal or after the entire batch, so unrelated worktrees
are inspected once rather than twice per removed item.

This policy is intentionally conservative:

- Squash or rebase merges can produce different commit identities, so a merged
  change may remain "needs review" without hosting-provider data.
- A clean worktree may still be in use by an agent. Git state alone cannot prove
  process inactivity, so removal always requires explicit confirmation.
- Recommendations are based on local refs. Background synchronization reports
  authentication and network failures; an older local result is labeled when
  synchronization fails.

## Diff review

The window root owns the review drawer alongside the repository navigation.
The drawer fills the window height and 90% of its width. Its presentation hides
the main window toolbar through SwiftUI's toolbar visibility API; dismissal
restores it. The comparison tab is first and selected by default. The action
column's document-diff icon opens comparison; the uncommitted-status button opens
uncommitted changes.

`DiffReviewState` owns requests, cancellation, per-tab selection, expansion state
and an eight-entry patch cache. Refresh invalidates that cache. `DiffFileTree`
wraps AppKit's `NSOutlineView` with a data source and delegate. Its nodes are
presentation data derived from the core file lists, with compressed folder
chains. Node identities include scope and path. The uncommitted tab has one
file tree with each path listed once; comparison scopes remain separate groups.
Each group builds a tree from at most 2,000
files; larger groups show a truncation notice while retaining complete file and
line totals. This is a presentation limit and does not affect cleanup checks.
Pending-file identities are cached once per comparison rather than rebuilt for
every visible row. The outline and diff canvas share the text-background color.
Folder and group rows invoke their native disclosure button across the full
width, sharing its animation and expansion behavior. Group headings
keep file and line totals on one row, with a second row only for commit summaries.
The drawer toolbar controls the unified/split layout and line wrapping for all
files. Line wrapping is enabled by default; display choices survive file and
tab switches. The toolbar stacks into two rows in narrower windows. Individual
file headers show the path, line totals and a menu for copying the path or
expanding the entire file; context can also be expanded inline.

The uncommitted list combines changes from HEAD to disk with independent staged
changes. `WorktreeUncommittedFile` supplies a default preview and its available
versions. Current-file differences are shown first. If only a staged difference
remains, that version is shown directly and labeled in the file header. When
both differ from HEAD and from each other, a file-level picker switches between
current and staged versions, each compared with HEAD. Git change metadata also
preserves deletions, renames, binaries and permission-only changes. The tree
totals use each file's default preview once; the selected-file totals follow its
displayed version. Version choices are remembered per file while valid, and
patch/context requests and caches include the version identity.

File headers and tree context menus offer a confirmed discard of the file's
staged and unstaged changes together. The same action appears on hovered and
selected file-tree rows. Ahead and direct comparison scopes offer this action
for files with pending changes; behind and committed-only files remain read-only.
A visible toolbar above the tree offers discarding all uncommitted changes.
Confirmation states which existing files
will return to this worktree's HEAD and which new files will move to macOS
Trash; it calls out staged changes and can navigate to the other file version
before confirmation. Comparison confirmations explicitly preserve committed
contents. After discarding, the drawer selects the next pending file
in tree order, preserves expansion and scroll position, and refreshes both the
comparison and repository cleanup recommendations. Discarding never removes a
worktree or branch.

`GitWorkspace.prepareDiscard` captures HEAD and its symbolic branch, selected
index entries, and streamed SHA-256 hashes of disk contents and permissions.
`discardChanges` rechecks that snapshot before mutation. A rename includes both
paths. New files, including staged additions, go to Trash before a literal,
NUL-delimited `git restore --source=<confirmed HEAD> --staged --worktree`
restores the selected tracked paths. Ignored files remain outside the operation.
Conflicts, submodules, nested repositories, directory replacements and paths
through symbolic-link parents are rejected. A changed confirmation is rejected;
an error after mutation starts reports possible partial completion and refreshes
the UI. These filesystem and Git operations are not one atomic transaction, so
editors and other Git clients should remain idle during execution.

`WorktreeCore` fixes the current HEAD, remote default-branch commit and merge base
for each comparison. Ahead compares the merge base with the working directory;
behind compares it with the target; all compares the target with the working
directory. Ahead and all include staged, unstaged and untracked files. Commit
counts use commit ancestry and are independent of those content comparisons.
Untracked paths already present on the target are compared by contents and mode,
rather than displayed as both a deletion and an addition. Uncommitted changes remain
available when the remote default branch or common history is unavailable.

Only the selected file's code is rendered in `WKWebView`, using the pinned
`@pierre/diffs` vanilla JavaScript API. The viewer consumes Git patches, supports
unified and split layouts, and uses the library's `CodeView` scroll container
for virtual scrolling. Initial patches contain
three context lines. For the selected modified file, the viewer reads both
versions through the core and attaches them to the patch without recomputing its
hunks. Context controls then show actual remaining line counts, with no trailing
control at end of file. If a full-file read exceeds the limit, the patch remains
viewable with context expansion unavailable. Binary and conflicted files have
explicit text-preview states; reads and patch output are limited to 8 MB and cancellable Git commands
have a 30-second deadline.

The `DiffViewer` npm project is built with esbuild into the app's resource folder
by an Xcode build phase. Scripts, grammars, themes and license notices are local
bundle resources. The WebView uses an ephemeral data store, a resource-only URL
scheme, a restrictive content security policy, and structured messages for
content requests. It cannot run Git or authorize cleanup; removal always uses
the independent core preflight.

## Disk usage

Display working-copy disk usage separately from shared Git data:

- Worktree size excludes its `.git` entry and includes ignored build products
  and dependency directories.
- The common Git directory is measured once per logical repository.
- Stream allocated-byte results from a cancellable background task. The UI shows
  the Git snapshot first and fills each worktree size plus shared Git size as the
  measurements arrive.
- Reuse a complete disk-usage measurement for up to seven days. Display its
  timestamp, remeasure when it expires or a new worktree has no cached value,
  and let the user explicitly request an earlier recalculation.
- Persist disk usage separately from Git status. Switching projects or restarting
  the app may refresh Git status in the background without traversing every file
  again. Single removal, batch cleanup, and record pruning discard measurements
  only for worktrees absent from the resulting snapshot or marked as prunable.
  Remaining measurements, shared Git size, and their original timestamp are
  retained, and the repository total is updated from those retained values.
  If cleanup interrupts a measurement, it resumes only for unmeasured worktrees
  and shared Git data. Explicit recalculation still measures every current worktree.
- A large size can raise recommendation priority but can never make a worktree
  eligible for removal by itself.

The initial large-worktree threshold may be 5 GB. It is a transparent product
rule, not a safety rule, and can be revisited after real usage data exists.

## UI shape

The primary window uses a two-column `NavigationSplitView`:

- Sidebar: discovered logical repositories and their aggregate health. A scope
  picker switches between all configured directories and one directory without
  duplicating the project catalog. Refresh rescans the current scope.
- Repositories with extra linked worktrees appear first and show the extra
  worktree count. Repositories with only their main working tree appear in a
  muted section at the bottom. A refreshed snapshot updates this grouping after
  removal without requiring a rescan. When a complete disk measurement is
  cached, each repository row also shows total allocated bytes across all
  worktree directories (including the main worktree) and shared Git data.
- Detail: a native table of worktrees with branch, path, status, disk usage,
  recommendation, and actions.
- Worktree data can scroll horizontally, while a narrow trailing action column
  stays visible at the right edge for path actions and removal progress.
- The Last Commit column displays each HEAD's committer time in the local time
  zone, with the precise timestamp and its meaning in a tooltip. Clicking the
  Last Commit, Disk Usage, Branch, or Path header selects that sort or reverses its
  direction. The default is oldest commit first. The main worktree stays first,
  unknown dates and sizes stay last in both directions, and equal values use a
  stable branch/path order. Data rows and the action column share the same order.
- Path actions allow copying and opening through Finder or detected developer
  applications. Detection checks system, `/Applications`, and the user's
  `Applications` directory; opening uses native `NSWorkspace` and application
  icons come from the installed app bundles.
- Copying a path reports completion with a short, non-blocking toast. Destructive
  operation results continue to use explicit feedback because they warrant more
  attention.
- Toolbar: refresh the selected project's worktree status and recommendations;
  disk measurement remains a separate detail action. Recursive rescanning stays
  beside the sidebar scope picker and follows either the selected root or the
  all-roots scope. The adjacent add button remains a shortcut for choosing a new
  base directory, while the sidebar footer opens directory settings.
- The project table has a selection column for batch cleanup. Cleanable
  worktrees and unlocked leftover registrations are selected by default, clean
  branch-backed unmerged worktrees are selectable but initially unchecked, and
  ineligible rows remain disabled. The selected count and red delete action sit
  together on the leading side of the detail header;
  a visual confirmation sheet precedes deletion, which then reports sequential
  progress and a final removed/skipped summary. Batch results use a sheet with
  bounded, scrollable failure details and a persistent dismissal button. The
  result title distinguishes full success, partial success, and full failure.
- A normal checkbox click records the range anchor. Shift-click applies the
  clicked checkbox's selected state to the inclusive range in the current
  display order, skipping ineligible rows and preserving selections outside the
  range. Reversing a range works the same way. Changing sort preserves selections
  by worktree identity and resets the anchor. The select-all control also resets
  the anchor; sorting and selection are disabled during cleanup.
- Settings: a native tabbed settings window shares the application's single
  `AppState`. Its directory tab adds and removes configured roots and shows each
  root's project count, scan progress, or error. Its update tab binds directly
  to Sparkle's automatic-check and automatic-download preferences.

The sidebar restores its cached repository list, root associations, scope, and
last selection immediately, then reconciles each root with a progressive
background scan. Adding a root scans only that root; removing one drops only its
associations and orphaned cached projects. Worktree snapshots are cached only in
memory so revisiting a project can show its previous state while Git status
refreshes. Disk measurement progress stays in the detail area and is not treated
as a blocking window-level load.

Long-running scans and inspections are asynchronous, cancellable, and never run
on the main actor.

## Localization

- The app supports English and Simplified Chinese (`zh-Hans`) through native
  bundle localization. It follows the user's macOS language order and does not
  maintain a separate in-app language preference.
- English is the Xcode development region and therefore the fallback when the
  preferred system language is not supported.
- User-facing app strings use semantic keys in `Localizable.strings`; count-based
  text uses `Localizable.stringsdict` so each language follows its own plural
  rules.
- `WorktreeCore` owns localized descriptions for its public errors in SwiftPM
  resources. This keeps domain errors localized without coupling the package to
  the application bundle.

## Verification

- `swift test` verifies `WorktreeCore` through its public seam using temporary
  real repositories.
- Tests cover normal repositories, linked worktrees, common-directory deduping,
  detached/dirty/locked states, unusual paths, and cleanup ancestry as those
  behaviors are implemented.
- `xcodebuild` verifies that the native application target compiles for macOS.
- Every behavior change must update tests first; architectural discoveries and
  changed assumptions must update this document or the development log.
