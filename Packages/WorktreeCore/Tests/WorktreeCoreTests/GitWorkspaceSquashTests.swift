import Foundation
import XCTest

@testable import WorktreeCore

final class GitWorkspaceSquashTests: XCTestCase {
  func testRecognizesHistoricalSquashOfMultipleCommitsAndRechecksRemoval() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try addCommit("Add notes", file: "notes.txt", text: "notes", in: fixture.linkedWorktree)
    try addCommit("Add result", file: "result.txt", text: "result", in: fixture.linkedWorktree)
    try runGit(["merge", "--squash", "agent-task"], in: fixture.repository)
    try commit(
      ["-m", "Publish work (#32)", "-m", "* Add notes\n\n* Add result"], in: fixture.repository)
    try runGit(["branch", "landed"], in: fixture.repository)
    try addCommit(
      "Update result later", file: "result.txt", text: "new result", in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)

    let workspace = GitWorkspace()
    let repository = repository(at: fixture.repository)
    let worktree = try await linkedSnapshot(workspace, in: repository)
    guard case .matchingChanges(target: "origin/main", _) = worktree.mergeEvidence else {
      return XCTFail("Expected the two commits to match the earlier squash")
    }
    XCTAssertEqual(worktree.cleanupRecommendation, .cleanable(target: "origin/main"))

    try runGit(
      ["update-ref", "refs/remotes/origin/main", "landed^"], in: fixture.repository)
    do {
      try await workspace.remove(worktree, from: repository, policy: .cleanableOnly)
      XCTFail("Expected removal to recheck the target")
    } catch let error as GitWorkspaceError {
      XCTAssertEqual(
        error,
        .worktreeNotCleanable(
          worktree.path,
          .needsReview(reason: .notMerged(target: "origin/main", preservingBranch: "agent-task"))))
    }
    try configureRemoteDefaultBranch(in: fixture.repository)
    try await workspace.remove(worktree, from: repository, policy: .cleanableOnly)
    try runGit(
      ["show-ref", "--verify", "--quiet", "refs/heads/agent-task"], in: fixture.repository)
  }

  func testMatchingMessageDoesNotConfirmAPartialMerge() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try addCommit("Add notes", file: "notes.txt", text: "notes", in: fixture.linkedWorktree)
    try addCommit("Add result", file: "result.txt", text: "result", in: fixture.linkedWorktree)
    try addCommit("Add result (#32)", file: "result.txt", text: "result", in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)

    let worktree = try await linkedSnapshot(GitWorkspace(), in: repository(at: fixture.repository))

    XCTAssertNil(worktree.mergeEvidence)
    XCTAssertEqual(
      worktree.cleanupRecommendation,
      .needsReview(reason: .notMerged(target: "origin/main", preservingBranch: "agent-task")))
  }

  func testMatchesStagedAndUntrackedFilesWhileCheckingTheWorkingCopy() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try addCommit("Update result", file: "result.txt", text: "original", in: fixture.linkedWorktree)
    try runGit(["merge", "--squash", "agent-task"], in: fixture.repository)
    try commit(["-m", "Update result (#32)"], in: fixture.repository)
    try addCommit("Change result", file: "result.txt", text: "saved", in: fixture.repository)
    try addCommit("Add notes", file: " notes.txt", text: "notes", in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)

    try Data("saved".utf8).write(to: fixture.linkedWorktree.appending(path: "result.txt"))
    try runGit(["add", "result.txt"], in: fixture.linkedWorktree)
    try Data("local".utf8).write(to: fixture.linkedWorktree.appending(path: "result.txt"))
    try Data("notes".utf8).write(to: fixture.linkedWorktree.appending(path: " notes.txt"))

    let worktree = try await linkedSnapshot(GitWorkspace(), in: repository(at: fixture.repository))

    guard case .matchingChanges(target: "origin/main", _) = worktree.mergeEvidence else {
      return XCTFail("Expected merge evidence even with local changes")
    }
    XCTAssertEqual(worktree.cleanupRecommendation, .blocked(reasons: [.uncommittedChanges]))
    XCTAssertEqual(worktree.localChanges?.matchingFileCount, 1)
    XCTAssertEqual(worktree.localChanges?.differingFileCount, 1)
    XCTAssertEqual(worktree.localChanges?.unverifiedFileCount, 0)
  }

  func testSquashedDetachedHeadRequiresAPreservingBranchAtRemoval() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try addCommit("Add result", file: "result.txt", text: "result", in: fixture.linkedWorktree)
    try runGit(["merge", "--squash", "agent-task"], in: fixture.repository)
    try commit(["-m", "Add result (#32)"], in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try runGit(["switch", "--detach", "--quiet"], in: fixture.linkedWorktree)

    let workspace = GitWorkspace()
    let repository = repository(at: fixture.repository)
    let worktree = try await linkedSnapshot(workspace, in: repository)
    XCTAssertEqual(worktree.cleanupRecommendation, .cleanable(target: "origin/main"))
    try runGit(["branch", "-D", "agent-task"], in: fixture.repository)

    do {
      try await workspace.remove(worktree, from: repository, policy: .cleanableOnly)
      XCTFail("Expected removal to require a branch for the original detached commits")
    } catch let error as GitWorkspaceError {
      XCTAssertEqual(
        error,
        .worktreeNotCleanable(
          worktree.path,
          .needsReview(reason: .detachedHeadWithoutPreservingBranch(target: "origin/main"))))
    }
  }

  private func linkedSnapshot(_ workspace: GitWorkspace, in repository: GitRepository) async throws
    -> GitWorktree
  {
    let snapshot = try await workspace.snapshot(of: repository)
    return try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
  }

  private func repository(at url: URL) -> GitRepository {
    GitRepository(
      workingTreeURL: url, commonGitDirectoryURL: url.appending(path: ".git"),
      linkedWorktreeCount: 1)
  }

  private func addCommit(_ message: String, file: String, text: String, in directory: URL) throws {
    try Data(text.utf8).write(to: directory.appending(path: file))
    try runGit(["add", "--", file], in: directory)
    try commit(["-m", message], in: directory)
  }

  private func commit(_ messages: [String], in directory: URL) throws {
    try runGit(
      [
        "-c", "user.name=Worktree Cleaner Tests",
        "-c", "user.email=tests@example.com",
        "commit", "--quiet",
      ] + messages,
      in: directory)
  }
}
