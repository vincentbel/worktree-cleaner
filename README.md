<p align="center">
  <img src="WorktreeCleaner/Assets.xcassets/AppIcon.appiconset/AppIcon-128@2x.png"
       width="128" height="128" alt="Worktree Cleaner app icon">
</p>

# Worktree Cleaner

Worktree Cleaner is a free, open-source, lightweight native macOS app for safely
cleaning up Git worktrees across projects.

See what is safe to remove, reclaim disk space, and keep branches and uncommitted
work protected.

<p align="center">
  <strong><a href="https://github.com/vincentbel/worktree-cleaner/releases/download/v0.1.4/WorktreeCleaner-0.1.4.dmg">Download Worktree Cleaner 0.1.4</a></strong>
</p>

<p align="center">
  <img src="docs/images/worktree-cleaner.png"
       alt="Worktree Cleaner showing cleanup recommendations for multiple Git worktrees">
</p>

## Features

<table>
  <tr>
    <td width="50%">
      <a href="docs/images/intro-en/01-repositories.png">
        <img src="docs/images/intro-en/01-repositories.png" width="100%" alt="Add a parent folder to recursively discover multiple Git repositories in one scan">
      </a>
    </td>
    <td width="50%">
      <a href="docs/images/intro-en/02-locations.png">
        <img src="docs/images/intro-en/02-locations.png" width="100%" alt="Registered worktrees from a sibling folder, a temporary directory, and an agent directory grouped under one repository">
      </a>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <a href="docs/images/intro-en/03-disk-usage.png">
        <img src="docs/images/intro-en/03-disk-usage.png" width="100%" alt="Compare worktree disk usage, including a build worktree using 402.7 MB and a preview worktree using 134.2 MB">
      </a>
    </td>
    <td width="50%">
      <a href="docs/images/intro-en/04-cleanup-decision.png">
        <img src="docs/images/intro-en/04-cleanup-decision.png" width="100%" alt="Git cleanup recommendations distinguish merged worktrees, unmerged branches needing review, and protected uncommitted work">
      </a>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <a href="docs/images/intro-en/05-batch-cleanup.png">
        <img src="docs/images/intro-en/05-batch-cleanup.png" width="100%" alt="Select two worktrees in one repository and review the batch cleanup confirmation while preserving their Git branches">
      </a>
    </td>
    <td width="50%">
      <a href="docs/images/intro-en/06-agent-projects.png">
        <img src="docs/images/intro-en/06-agent-projects.png" width="100%" alt="Worktrees linked to Codex or Claude Code projects show application icons and stay unchecked by default; they can still be selected manually for cleanup">
      </a>
    </td>
  </tr>
</table>

### Squash merge detection

Worktree Cleaner can recognize a squash merge even when it gives the changes a
new commit ID. For example, if a fix and its test were committed separately and
squashed into one commit, the app checks their combined change against that one
commit on the default branch. It uses commit messages to find candidates in local
Git history and verifies the file versions before and after the change.

The **Recommendation** column shows **Merged** with the matching commit ID. If
the history check is inconclusive, the row shows **Merge into … unconfirmed**.
This feature is available in [source builds](docs/development.md#command-line-build).

A merged worktree can still have local changes. The app compares staged,
working-directory and untracked contents with the default branch. When every
pending version is already saved there, cleanup is allowed.

Click the document-diff action to compare with the main branch, or click the pending
change count to review uncommitted changes, with each file listed once. Review
the current file and any distinct staged version against the latest commit.
The drawer shows a native file tree and a selected-file diff, with expandable
context and side-by-side viewing.

## Safety guarantees

- **State is rechecked immediately before removal.**
- **Branches are never deleted. Main and locked worktrees are protected.**
- Uncommitted changes block cleanup unless every disk and staged version is
  verified as already saved on the main branch. Cleanup repeats this check
  immediately before removal. Conflicts and unverified contents remain protected.
- A worktree with no unique uncommitted contents and an unconfirmed merge can be
  removed when a local branch keeps its commits reachable. The app shows the preserving branch and rechecks
  it before removal. A detached HEAD also needs a preserving local branch when
  the app confirms the merge by matching changes.

## Install

Download the signed and notarized [Worktree Cleaner 0.1.4 DMG][download].
Open it, drag `WorktreeCleaner.app` onto the **Applications** shortcut, then
launch the app from Applications and eject the disk image.

Requires **macOS 14 or later** and Git at `/usr/bin/git`.

## Getting started

1. Add one or more directories containing Git projects.
2. Select a project and review its worktrees and recommendations.
3. Click **Last Commit**, **Disk Usage**, **Branch**, or **Path** to sort; click
   again to reverse the order. The default is oldest commit first.
4. Select eligible worktrees with the checkboxes. Hold **Shift** while clicking
   another checkbox to select or deselect the range, then clean up individually
   or in a batch.

**Last Commit** shows the current HEAD commit's committer time in your local time
zone. Uncommitted file edits do not change this time. The main worktree stays
first when sorting, and unknown dates or disk sizes stay last.

Repository discovery is read-only. When you open or refresh a project with linked
worktrees, the app checks the default branch on `origin` and updates its local
remote-tracking reference when needed. Worktree files change only after you
explicitly confirm cleanup.

## Project documentation

- [Development](docs/development.md)
- [Architecture and safety decisions](docs/architecture.md)
- [Release process](docs/releasing.md)
- [Edit and export the introduction images](docs/marketing/intro-en/README.md)

[download]: https://github.com/vincentbel/worktree-cleaner/releases/download/v0.1.4/WorktreeCleaner-0.1.4.dmg
