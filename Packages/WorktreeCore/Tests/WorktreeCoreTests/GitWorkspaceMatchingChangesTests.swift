import Foundation
import WorktreeCore
import XCTest

final class GitWorkspaceMatchingChangesTests: XCTestCase {
  func testRemovesUncommittedContentsAlreadySavedOnMainAndPreservesBranch() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try saveOnMain(in: fixture.repository)
    try Data("saved\n".utf8).write(to: fixture.linkedWorktree.appending(path: "README.md"))
    try runGit(["add", "README.md"], in: fixture.linkedWorktree)
    try Data("notes\n".utf8).write(to: fixture.linkedWorktree.appending(path: "notes.txt"))
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })

    XCTAssertEqual(worktree.cleanupRecommendation, .cleanable(target: "origin/main"))
    XCTAssertEqual(worktree.localChanges?.matchingFileCount, 2)
    try await workspace.remove(worktree, from: repository, policy: .cleanableOnly)
    XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path.path))
    try runGit(["show-ref", "--verify", "refs/heads/agent-task"], in: fixture.repository)
  }

  func testMatchingDiskDoesNotDiscardDifferentStagedContents() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try saveOnMain(in: fixture.repository)
    let file = fixture.linkedWorktree.appending(path: "README.md")
    try Data("only staged\n".utf8).write(to: file)
    try runGit(["add", "README.md"], in: fixture.linkedWorktree)
    try Data("saved\n".utf8).write(to: file)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
    XCTAssertEqual(worktree.cleanupRecommendation, .blocked(reasons: [.uncommittedChanges]))
    do {
      try await workspace.remove(worktree, from: repository)
      XCTFail("Staged contents must be preserved")
    } catch is GitWorkspaceError {}
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    XCTAssertThrowsError(try runGit(["diff", "--cached", "--quiet"], in: fixture.linkedWorktree))
  }

  func testRemovalRechecksMatchingFilesAfterPreview() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try saveOnMain(in: fixture.repository)
    let file = fixture.linkedWorktree.appending(path: "README.md")
    try Data("saved\n".utf8).write(to: file)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
    XCTAssertEqual(worktree.cleanupRecommendation, .cleanable(target: "origin/main"))
    try Data("new local work\n".utf8).write(to: file)
    do {
      try await workspace.remove(worktree, from: repository)
      XCTFail("Removal must repeat content checks")
    } catch let error as GitWorkspaceError {
      XCTAssertEqual(
        error, .worktreeNotCleanable(worktree.path, .blocked(reasons: [.uncommittedChanges])))
    }
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new local work\n")
  }

  func testRemovalRechecksTheMainBranchAndFileModes() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try saveOnMain(in: fixture.repository)
    let file = fixture.linkedWorktree.appending(path: "README.md")
    try Data("saved\n".utf8).write(to: file)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
    XCTAssertEqual(worktree.cleanupRecommendation, .cleanable(target: "origin/main"))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    do {
      try await workspace.remove(worktree, from: repository)
      XCTFail("A different executable mode must block removal")
    } catch is GitWorkspaceError {}
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    try runGit(["update-ref", "refs/remotes/origin/main", "main^"], in: fixture.repository)
    do {
      try await workspace.remove(worktree, from: repository)
      XCTFail("An outdated target must not authorize deleting matching contents")
    } catch is GitWorkspaceError {}
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
  }

  func testMatchingChangesDoNotBypassSubmoduleProtection() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try saveOnMain(in: fixture.repository)
    try runGit(
      [
        "update-index", "--add", "--cacheinfo",
        "160000,aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa,dependency",
      ], in: fixture.repository)
    try runGit(
      [
        "-c", "user.name=Tests", "-c", "user.email=tests@example.com", "commit", "--quiet", "-m",
        "Record dependency",
      ], in: fixture.repository)
    try runGit(["merge", "--quiet", "main"], in: fixture.linkedWorktree)
    try Data("saved again\n".utf8).write(to: fixture.repository.appending(path: "README.md"))
    try runGit(["add", "README.md"], in: fixture.repository)
    try runGit(
      [
        "-c", "user.name=Tests", "-c", "user.email=tests@example.com", "commit", "--quiet", "-m",
        "Update saved contents",
      ], in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try Data("saved again\n".utf8).write(to: fixture.linkedWorktree.appending(path: "README.md"))
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
    XCTAssertEqual(worktree.cleanupRecommendation, .blocked(reasons: [.uncommittedChanges]))
    XCTAssertEqual(worktree.localChanges?.unverifiedFileCount, 1)
    do {
      try await workspace.remove(worktree, from: repository)
      XCTFail("Submodule working directories require their own inspection")
    } catch is GitWorkspaceError {}
  }

  private func saveOnMain(in directory: URL) throws {
    try Data("saved\n".utf8).write(to: directory.appending(path: "README.md"))
    try Data("notes\n".utf8).write(to: directory.appending(path: "notes.txt"))
    try runGit(["add", "."], in: directory)
    try runGit(
      [
        "-c", "user.name=Tests", "-c", "user.email=tests@example.com",
        "commit", "--quiet", "-m", "Save matching contents",
      ], in: directory)
    try configureRemoteDefaultBranch(in: directory)
  }
}
