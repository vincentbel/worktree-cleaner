import Foundation
import WorktreeCore
import XCTest

final class GitWorkspaceDiffTests: XCTestCase {
  func testScopesUseCorrectEndpointsAndIncludeWorkingFiles() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try write("base\n", to: "shared.txt", in: fixture.repository)
    try commit(in: fixture.repository)
    try runGit(["merge", "--quiet", "main"], in: fixture.linkedWorktree)
    try write("committed\n", to: "shared.txt", in: fixture.linkedWorktree)
    try commit(in: fixture.linkedWorktree)
    try write("main\n", to: "shared.txt", in: fixture.repository)
    try write("main only\n", to: "main-only.txt", in: fixture.repository)
    try commit(in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try write("staged\n", to: "shared.txt", in: fixture.linkedWorktree)
    try runGit(["add", "shared.txt"], in: fixture.linkedWorktree)
    try write("disk\n", to: "shared.txt", in: fixture.linkedWorktree)
    let untracked = "new\tfile\n.md"
    try write("notes\n", to: untracked, in: fixture.linkedWorktree)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
    let comparison = try await workspace.comparison(of: worktree)
    XCTAssertEqual(comparison.targetName, "origin/main")
    XCTAssertEqual(comparison.groups.first { $0.scope == .ahead }?.commitCount, 1)
    XCTAssertEqual(comparison.groups.first { $0.scope == .behind }?.commitCount, 1)
    let endpoints: [(WorktreeDiffScope, String, String)] = [
      (.unstaged, "staged", "disk"), (.staged, "base", "staged"),
      (.ahead, "base", "disk"), (.behind, "base", "main"), (.all, "main", "disk"),
    ]
    // HEAD's committed version is the staged comparison's original side.
    for (scope, old, new) in endpoints {
      let group = try XCTUnwrap(comparison.groups.first { $0.scope == scope })
      let file = try XCTUnwrap(group.files.first { $0.path == "shared.txt" })
      let patch = try await workspace.patch(for: file, scope: scope, in: comparison)
      XCTAssertTrue(patch.text.contains("-\(scope == .staged ? "committed" : old)\n"), patch.text)
      XCTAssertTrue(patch.text.contains("+\(new)\n"), patch.text)
      let contents = try await workspace.contents(for: file, scope: scope, in: comparison)
      XCTAssertEqual(contents.newContents, "\(new)\n")
    }
    for scope in [WorktreeDiffScope.unstaged, .ahead, .all] {
      let group = try XCTUnwrap(comparison.groups.first { $0.scope == scope })
      let file = try XCTUnwrap(group.files.first { $0.path == untracked })
      let patch = try await workspace.patch(for: file, scope: scope, in: comparison)
      XCTAssertTrue(patch.text.contains("+notes\n"))
    }
  }

  func testWorkingChangesRemainAvailableWithoutRemoteTarget() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try write("notes\n", to: "notes.txt", in: fixture.linkedWorktree)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
    let comparison = try await workspace.comparison(of: worktree)
    XCTAssertNil(comparison.targetCommit)
    XCTAssertEqual(Set(comparison.groups.map(\.scope)), [.unstaged, .staged, .uncommitted])
    XCTAssertEqual(
      comparison.groups.first { $0.scope == .unstaged }?.files.first?.path, "notes.txt")
  }

  func testUntrackedContentsAlreadyOnMainHaveNoCumulativeDifference() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try write("saved\n", to: "notes.txt", in: fixture.repository)
    try commit(in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try write("saved\n", to: "notes.txt", in: fixture.linkedWorktree)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })
    let comparison = try await workspace.comparison(of: worktree)
    XCTAssertTrue(try XCTUnwrap(comparison.groups.first { $0.scope == .all }).files.isEmpty)
    XCTAssertEqual(comparison.groups.first { $0.scope == .unstaged }?.files.count, 1)
  }

  func testUntrackedFileDifferentFromMainShowsBothVersions() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try write("saved\n", to: "notes.txt", in: fixture.repository)
    try commit(in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try write("local\n", to: "notes.txt", in: fixture.linkedWorktree)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let comparison = try await workspace.comparison(
      of: XCTUnwrap(snapshot.worktrees.first { !$0.isMain }))
    let file = try XCTUnwrap(comparison.groups.first { $0.scope == .all }?.files.first)
    XCTAssertEqual(file.additions, 1)
    XCTAssertEqual(file.deletions, 1)
    let patch = try await workspace.patch(for: file, scope: .all, in: comparison)
    XCTAssertTrue(patch.text.contains("-saved\n"))
    XCTAssertTrue(patch.text.contains("+local\n"))
    let repeatedPatch = try await workspace.patch(for: file, scope: .all, in: comparison)
    XCTAssertEqual(patch, repeatedPatch)
  }

  func testRenameReportsOnlyChangedLines() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try write("saved\n", to: "old.txt", in: fixture.repository)
    try commit(in: fixture.repository)
    try runGit(["merge", "--quiet", "main"], in: fixture.linkedWorktree)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try runGit(["mv", "old.txt", "new.txt"], in: fixture.linkedWorktree)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let comparison = try await workspace.comparison(
      of: XCTUnwrap(snapshot.worktrees.first { !$0.isMain }))
    let file = try XCTUnwrap(comparison.groups.first { $0.scope == .staged }?.files.first)
    XCTAssertEqual(file.previousPath, "old.txt")
    XCTAssertEqual(file.status, "R")
    XCTAssertEqual(file.additions, 0)
    XCTAssertEqual(file.deletions, 0)
    let contents = try await workspace.contents(for: file, scope: .staged, in: comparison)
    XCTAssertEqual(contents.oldContents, contents.newContents)
  }

  func testBinaryUntrackedFileDoesNotPreventReviewingTheRepository() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try Data([0, 1, 2]).write(to: fixture.repository.appending(path: "image.bin"))
    try commit(in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try Data([0, 3, 4]).write(to: fixture.linkedWorktree.appending(path: "image.bin"))
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let comparison = try await workspace.comparison(
      of: XCTUnwrap(snapshot.worktrees.first { !$0.isMain }))
    let file = try XCTUnwrap(comparison.groups.first { $0.scope == .all }?.files.first)
    XCTAssertTrue(file.isBinary)
    let patch = try await workspace.patch(for: file, scope: .all, in: comparison)
    XCTAssertTrue(patch.isBinary)
  }

  private func write(_ text: String, to name: String, in directory: URL) throws {
    try Data(text.utf8).write(to: directory.appending(path: name))
  }

  private func commit(in directory: URL) throws {
    try runGit(["add", "."], in: directory)
    try runGit(
      [
        "-c", "user.name=Tests", "-c", "user.email=tests@example.com", "commit", "--quiet", "-m",
        UUID().uuidString,
      ], in: directory)
  }
}
