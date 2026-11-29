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
        <img src="docs/images/intro-en/04-cleanup-decision.png" width="100%" alt="Git checks distinguish verified matches on main, unconfirmed merges whose commits stay on a local branch, and protected unique or unverified changes">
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
  <tr>
    <td width="50%">
      <a href="docs/images/intro-en/07-squash-merges.png">
        <img src="docs/images/intro-en/07-squash-merges.png" width="100%" alt="Two original commits land as one squash commit; Worktree Cleaner verifies the file changes and identifies the matching commit on main">
      </a>
    </td>
    <td width="50%">
      <a href="docs/images/intro-en/08-review-changes.png">
        <img src="docs/images/intro-en/08-review-changes.png" width="100%" alt="Review a unified file tree and diff before cleanup, switch between distinct current and staged versions, and discard changes with confirmation">
      </a>
    </td>
  </tr>
</table>

Squash detection, content-based cleanup checks, and diff review are available in
[source builds](docs/development.md#command-line-build).

Cleanup keeps Git branches and rechecks Git state before removal.
[Read the cleanup policy](docs/architecture.md#cleanup-safety-policy) for protected
worktrees, pending contents, and detached HEADs.

## Install

Download the signed and notarized [Worktree Cleaner 0.1.4 DMG][download].
Open it, drag `WorktreeCleaner.app` onto the **Applications** shortcut, then
launch the app from Applications and eject the disk image.

Requires **macOS 14 or later** and Git at `/usr/bin/git`.

## Getting started

1. Add one or more directories containing Git projects.
2. Select a project and review its worktrees and recommendations. Use the diff
   action to inspect changed files.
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
remote-tracking reference when needed. Discarding changes or removing a worktree
requires explicit confirmation.

## Project documentation

- [Development](docs/development.md)
- [Architecture and safety decisions](docs/architecture.md)
- [Release process](docs/releasing.md)
- [Edit and export the introduction images](docs/marketing/intro-en/README.md)

[download]: https://github.com/vincentbel/worktree-cleaner/releases/download/v0.1.4/WorktreeCleaner-0.1.4.dmg
