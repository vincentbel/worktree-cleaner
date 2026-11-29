import Foundation
import WorktreeCore
import XCTest

final class GitWorkspaceUncommittedTests: XCTestCase {
  func testRestoredWorkingFileStillShowsItsStagedChange() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    let file = directory.appending(path: "config.json")
    try Data("30\n".utf8).write(to: file)
    try commit(in: directory)
    try Data("60\n".utf8).write(to: file)
    try runGit(["add", "config.json"], in: directory)
    try Data("30\n".utf8).write(to: file)
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let comparison = try await workspace.comparison(of: worktree)
    let group = try XCTUnwrap(comparison.groups.first { $0.scope == .uncommitted })
    XCTAssertEqual(group.files.map(\.path), ["config.json"])
    let versions = try XCTUnwrap(comparison.uncommittedFiles.first)
    XCTAssertEqual(versions.availableVersions, [.staged])
    XCTAssertEqual(versions.defaultVersion, .staged)
    let contents = try await workspace.contents(
      for: group.files[0], scope: .uncommitted, in: comparison)
    XCTAssertEqual(contents.oldContents, "30\n")
    XCTAssertEqual(contents.newContents, "60\n")
  }

  func testBothVersionsCompareWithHEADAndDiscardTogether() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    let url = directory.appending(path: "config.json")
    try Data("30\n".utf8).write(to: url)
    try commit(in: directory)
    try Data("60\n".utf8).write(to: url)
    try runGit(["add", "config.json"], in: directory)
    try Data("90\n".utf8).write(to: url)
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let comparison = try await workspace.comparison(of: worktree)
    let group = try XCTUnwrap(comparison.groups.first { $0.scope == .uncommitted })
    XCTAssertEqual(group.files.count, 1)
    let versions = try XCTUnwrap(comparison.uncommittedFiles.first)
    XCTAssertEqual(versions.availableVersions, [.current, .staged])
    XCTAssertEqual(versions.defaultVersion, .current)
    for (version, text) in [(WorktreeDiffVersion.current, "90\n"), (.staged, "60\n")] {
      let contents = try await workspace.contents(
        for: group.files[0], scope: .uncommitted, in: comparison, version: version)
      XCTAssertEqual(contents.oldContents, "30\n")
      XCTAssertEqual(contents.newContents, text)
      let patch = try await workspace.patch(
        for: group.files[0], scope: .uncommitted, in: comparison, version: version)
      XCTAssertTrue(patch.text.contains("-30\n"), patch.text)
      XCTAssertTrue(patch.text.contains("+\(text)"), patch.text)
    }
    let plan = try await workspace.prepareDiscard(in: worktree, paths: [versions.id])
    _ = try await workspace.discardChanges(plan)
    let refreshed = try await workspace.comparison(of: worktree)
    XCTAssertTrue(refreshed.uncommittedFiles.isEmpty)
    XCTAssertEqual(refreshed.head, comparison.head)
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "30\n")
  }

  func testCurrentFileIsTheOnlyVersionForUnstagedOrFullyStagedEdits() async throws {
    for stage in [false, true] {
      let fixture = try makeRepositoryWithLinkedWorktree()
      defer { try? FileManager.default.removeItem(at: fixture.base) }
      let directory = fixture.linkedWorktree
      let url = directory.appending(path: "file")
      try Data("30\n".utf8).write(to: url)
      try commit(in: directory)
      try Data("60\n".utf8).write(to: url)
      if stage { try runGit(["add", "file"], in: directory) }
      let workspace = GitWorkspace()
      let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
      let comparison = try await workspace.comparison(of: worktree)
      let versions = try XCTUnwrap(comparison.uncommittedFiles.first)
      XCTAssertEqual(comparison.uncommittedFiles.count, 1)
      XCTAssertEqual(versions.availableVersions, [.current])
      let contents = try await workspace.contents(
        for: versions.file, scope: .uncommitted, in: comparison)
      XCTAssertEqual(contents.oldContents, "30\n")
      XCTAssertEqual(contents.newContents, "60\n")
    }
  }

  func testNewDeletedAndRecreatedFilesKeepTheirIndependentVersions() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("saved\n".utf8).write(to: directory.appending(path: "removed.txt"))
    try commit(in: directory)
    try runGit(["rm", "--quiet", "removed.txt"], in: directory)
    try Data("recreated\n".utf8).write(to: directory.appending(path: "removed.txt"))
    try Data("staged addition\n".utf8).write(to: directory.appending(path: "added.txt"))
    try runGit(["add", "added.txt"], in: directory)
    try FileManager.default.removeItem(at: directory.appending(path: "added.txt"))
    try Data("untracked\n".utf8).write(to: directory.appending(path: "notes.txt"))
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let comparison = try await workspace.comparison(of: worktree)
    XCTAssertEqual(
      Set(comparison.uncommittedFiles.map(\.id)), ["removed.txt", "added.txt", "notes.txt"])
    let removed = try XCTUnwrap(comparison.uncommittedFiles.first { $0.id == "removed.txt" })
    XCTAssertEqual(removed.availableVersions, [.current, .staged])
    let current = try await workspace.contents(
      for: removed.file, scope: .uncommitted, in: comparison, version: .current)
    let staged = try await workspace.contents(
      for: removed.file, scope: .uncommitted, in: comparison, version: .staged)
    XCTAssertEqual(current.oldContents, "saved\n")
    XCTAssertEqual(current.newContents, "recreated\n")
    XCTAssertEqual(staged.oldContents, "saved\n")
    XCTAssertNil(staged.newContents)
    let added = try XCTUnwrap(comparison.uncommittedFiles.first { $0.id == "added.txt" })
    XCTAssertEqual(added.availableVersions, [.staged])
    let addition = try await workspace.contents(
      for: added.file, scope: .uncommitted, in: comparison)
    XCTAssertNil(addition.oldContents)
    XCTAssertEqual(addition.newContents, "staged addition\n")
    let notes = try XCTUnwrap(comparison.uncommittedFiles.first { $0.id == "notes.txt" })
    XCTAssertEqual(notes.availableVersions, [.current])
    let patch = try await workspace.patch(for: notes.file, scope: .uncommitted, in: comparison)
    XCTAssertTrue(patch.text.contains("+untracked\n"))
  }

  func testStagedRenameRemainsVisibleWhenDiskReturnsToHEAD() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("saved\n".utf8).write(to: directory.appending(path: "old.txt"))
    try commit(in: directory)
    try runGit(["mv", "old.txt", "new.txt"], in: directory)
    try FileManager.default.removeItem(at: directory.appending(path: "new.txt"))
    try Data("saved\n".utf8).write(to: directory.appending(path: "old.txt"))
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let comparison = try await workspace.comparison(of: worktree)
    XCTAssertEqual(comparison.uncommittedFiles.count, 1)
    let versions = try XCTUnwrap(comparison.uncommittedFiles.first)
    XCTAssertEqual(versions.file.path, "new.txt")
    XCTAssertEqual(versions.file.previousPath, "old.txt")
    XCTAssertEqual(versions.availableVersions, [.staged])
    let patch = try await workspace.patch(for: versions.file, scope: .uncommitted, in: comparison)
    XCTAssertTrue(patch.text.contains("rename from old.txt"), patch.text)
    let plan = try await workspace.prepareDiscard(in: worktree, paths: [versions.id])
    _ = try await workspace.discardChanges(plan)
    let refreshed = try await workspace.comparison(of: worktree)
    XCTAssertTrue(refreshed.uncommittedFiles.isEmpty)
    XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appending(path: "old.txt").path))
  }

  func testStagedModeChangeRemainsVisibleWithoutTextChanges() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("saved\n".utf8).write(to: directory.appending(path: "script"))
    try commit(in: directory)
    try runGit(["update-index", "--chmod=+x", "script"], in: directory)
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let comparison = try await workspace.comparison(of: worktree)
    let versions = try XCTUnwrap(comparison.uncommittedFiles.first)
    XCTAssertEqual(versions.availableVersions, [.staged])
    let patch = try await workspace.patch(for: versions.file, scope: .uncommitted, in: comparison)
    XCTAssertTrue(patch.text.contains("old mode 100644"), patch.text)
    XCTAssertTrue(patch.text.contains("new mode 100755"), patch.text)
  }

  func testBinaryVersionsAndUnavailableVersionRequests() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    let file = directory.appending(path: "image.bin")
    try Data([0, 1]).write(to: file)
    try commit(in: directory)
    try Data([0, 2]).write(to: file)
    try runGit(["add", "image.bin"], in: directory)
    try Data([0, 3]).write(to: file)
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let comparison = try await workspace.comparison(of: worktree)
    let versions = try XCTUnwrap(comparison.uncommittedFiles.first)
    XCTAssertEqual(versions.availableVersions, [.current, .staged])
    for version in versions.availableVersions {
      let patch = try await workspace.patch(
        for: versions.file, scope: .uncommitted, in: comparison, version: version)
      XCTAssertTrue(patch.isBinary)
    }
    try runGit(["restore", "--worktree", "image.bin"], in: directory)
    let refreshed = try await workspace.comparison(of: worktree)
    let same = try XCTUnwrap(refreshed.uncommittedFiles.first)
    XCTAssertEqual(same.availableVersions, [.current])
    do {
      _ = try await workspace.patch(
        for: same.file, scope: .uncommitted, in: refreshed, version: .staged)
      XCTFail("Accepted an unavailable staged version")
    } catch WorktreeDiffError.invalidPath {}
  }

  private func linkedWorktree(in directory: URL, workspace: GitWorkspace) async throws
    -> GitWorktree
  {
    let repository = try await collectRepositories(from: workspace.discover(in: directory))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    return try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
  }

  private func commit(in directory: URL) throws {
    try runGit(["add", "."], in: directory)
    try runGit(
      ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "Save"],
      in: directory)
  }
}
