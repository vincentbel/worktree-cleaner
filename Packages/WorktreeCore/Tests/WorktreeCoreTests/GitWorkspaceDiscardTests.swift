import Foundation
import WorktreeCore
import XCTest

final class GitWorkspaceDiscardTests: XCTestCase {
  func testDiscardFileRestoresHEADAndPreservesOtherChanges() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("committed\n".utf8).write(to: directory.appending(path: "file.txt"))
    try runGit(["add", "."], in: directory)
    try runGit(
      ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-qm", "File"],
      in: directory)
    try Data("staged\n".utf8).write(to: directory.appending(path: "file.txt"))
    try runGit(["add", "file.txt"], in: directory)
    try Data("working\n".utf8).write(to: directory.appending(path: "file.txt"))
    try Data("keep\n".utf8).write(to: directory.appending(path: "other.txt"))
    try Data("main\n".utf8).write(to: fixture.repository.appending(path: "file.txt"))
    try commit(in: fixture.repository)
    try configureRemoteDefaultBranch(in: fixture.repository)
    let workspace = GitWorkspace()
    let repository = try await collectRepositories(
      from: workspace.discover(in: fixture.repository))[0]
    let snapshot = try await workspace.snapshot(of: repository)
    let worktree = try XCTUnwrap(snapshot.worktrees.first { !$0.isMain })

    let plan = try await workspace.prepareDiscard(in: worktree, paths: ["file.txt"])
    XCTAssertEqual(plan.restoredFileCount, 1)
    XCTAssertEqual(plan.stagedFileCount, 1)
    XCTAssertEqual(plan.unstagedFileCount, 1)
    let result = try await workspace.discardChanges(plan)

    XCTAssertTrue(result.trashedFiles.isEmpty)
    XCTAssertEqual(
      try String(contentsOf: directory.appending(path: "file.txt"), encoding: .utf8), "committed\n")
    XCTAssertEqual(
      try String(contentsOf: directory.appending(path: "other.txt"), encoding: .utf8), "keep\n")
    let refreshed = try await workspace.snapshot(of: repository)
    let current = try XCTUnwrap(refreshed.worktrees.first { !$0.isMain })
    XCTAssertEqual(current.head, worktree.head)
    XCTAssertEqual(current.status?.stagedFileCount, 0)
    XCTAssertEqual(current.status?.modifiedFileCount, 0)
    XCTAssertEqual(current.status?.untrackedFileCount, 1)
  }

  func testDiscardAllTrashesNewFilesAndLeavesIgnoredContents() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    let names = ["-new\nfile.txt", ":(glob)*.txt"]
    try Data("cache/\n".utf8).write(to: directory.appending(path: ".gitignore"))
    try commit(in: directory)
    try FileManager.default.createDirectory(
      at: directory.appending(path: "cache"), withIntermediateDirectories: false)
    try Data("ignored".utf8).write(to: directory.appending(path: "cache/data"))
    for name in names { try Data(name.utf8).write(to: directory.appending(path: name)) }
    try runGit(["--literal-pathspecs", "add", "--", names[0]], in: directory)
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let plan = try await workspace.prepareDiscard(in: worktree)
    XCTAssertEqual(plan.trashedFileCount, 2)
    let result = try await workspace.discardChanges(plan)
    defer { for url in result.trashedFiles { try? FileManager.default.removeItem(at: url) } }
    XCTAssertEqual(result.trashedFiles.count, 2)
    XCTAssertEqual(
      try Set(result.trashedFiles.map { try String(contentsOf: $0, encoding: .utf8) }), Set(names))
    for name in names {
      XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: name).path))
    }
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: directory.appending(path: "cache/data").path))
    let current = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    XCTAssertEqual(current.status?.isClean, true)
  }

  func testRenameDiscardsBothPathsAsOneFileAction() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("saved".utf8).write(to: directory.appending(path: "old.txt"))
    try commit(in: directory)
    try runGit(["mv", "old.txt", "new.txt"], in: directory)
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let plan = try await workspace.prepareDiscard(in: worktree, paths: ["new.txt"])
    XCTAssertEqual(Set(plan.paths), ["old.txt", "new.txt"])
    let result = try await workspace.discardChanges(plan)
    defer { for url in result.trashedFiles { try? FileManager.default.removeItem(at: url) } }
    XCTAssertEqual(
      try String(contentsOf: directory.appending(path: "old.txt"), encoding: .utf8), "saved")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: directory.appending(path: "new.txt").path))
    let current = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    XCTAssertEqual(current.status?.isClean, true)
  }

  func testConfirmationBecomesStaleWhenDiskIndexHEADOrMembershipChanges() async throws {
    for mutation in ["disk", "index", "head", "branch", "clean", "new-file"] {
      let fixture = try makeRepositoryWithLinkedWorktree()
      defer { try? FileManager.default.removeItem(at: fixture.base) }
      let directory = fixture.linkedWorktree
      let file = directory.appending(path: "file.txt")
      try Data("committed".utf8).write(to: file)
      try commit(in: directory)
      try Data("staged".utf8).write(to: file)
      try runGit(["add", "."], in: directory)
      try Data("working".utf8).write(to: file)
      let workspace = GitWorkspace()
      let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
      let plan = try await workspace.prepareDiscard(in: worktree)
      switch mutation {
      case "disk": try Data("later".utf8).write(to: file)
      case "index": try runGit(["add", "."], in: directory)
      case "head": try commit(in: directory)
      case "branch": try runGit(["checkout", "-qb", "another-branch"], in: directory)
      case "clean":
        try runGit(["restore", "--source=HEAD", "--staged", "--worktree", "."], in: directory)
      default: try Data("new".utf8).write(to: directory.appending(path: "later.txt"))
      }
      let before = try Data(contentsOf: file)
      do {
        _ = try await workspace.discardChanges(plan)
        XCTFail("Accepted stale confirmation after \(mutation)")
      } catch WorktreeDiscardError.stalePlan {}
      XCTAssertEqual(try Data(contentsOf: file), before)
    }
  }

  func testSingleFileDiscardDoesNotDependOnUnrelatedNewFiles() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("committed".utf8).write(to: directory.appending(path: "file.txt"))
    try commit(in: directory)
    try Data("working".utf8).write(to: directory.appending(path: "file.txt"))
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let plan = try await workspace.prepareDiscard(in: worktree, paths: ["file.txt"])
    try Data("new".utf8).write(to: directory.appending(path: "later.txt"))
    _ = try await workspace.discardChanges(plan)
    XCTAssertEqual(
      try String(contentsOf: directory.appending(path: "later.txt"), encoding: .utf8), "new")
  }

  func testRestoresDeletedBinaryExecutableAndSymlinkWithoutFollowingTarget() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    let bytes = Data([0, 1, 2, 255])
    let file = directory.appending(path: "file")
    try bytes.write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    try FileManager.default.createSymbolicLink(
      atPath: directory.appending(path: "link").path, withDestinationPath: "file")
    try commit(in: directory)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.removeItem(at: directory.appending(path: "link"))
    let outside = fixture.base.appending(path: "outside")
    try Data("outside".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(
      atPath: directory.appending(path: "link").path, withDestinationPath: outside.path)
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let plan = try await workspace.prepareDiscard(in: worktree)
    _ = try await workspace.discardChanges(plan)
    XCTAssertEqual(try Data(contentsOf: file), bytes)
    XCTAssertTrue(FileManager.default.isExecutableFile(atPath: file.path))
    XCTAssertEqual(
      try FileManager.default.destinationOfSymbolicLink(
        atPath: directory.appending(path: "link").path), "file")
    XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
  }

  func testDiscardRefreshMakesMergedWorktreeCleanableWithoutRemovingIt() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    try Data("committed".utf8).write(to: fixture.repository.appending(path: "file"))
    try commit(in: fixture.repository)
    try runGit(["merge", "--quiet", "main"], in: fixture.linkedWorktree)
    try configureRemoteDefaultBranch(in: fixture.repository)
    try Data("working".utf8).write(to: fixture.linkedWorktree.appending(path: "file"))
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    XCTAssertEqual(worktree.cleanupRecommendation, .blocked(reasons: [.uncommittedChanges]))
    let plan = try await workspace.prepareDiscard(in: worktree)
    _ = try await workspace.discardChanges(plan)
    let current = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    XCTAssertEqual(current.cleanupRecommendation, .cleanable(target: "origin/main"))
    XCTAssertTrue(FileManager.default.fileExists(atPath: current.path.path))
  }

  func testRejectsDirectoryReplacementBeforeDiscardingAnyFiles() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("saved".utf8).write(to: directory.appending(path: "file"))
    try commit(in: directory)
    try FileManager.default.removeItem(at: directory.appending(path: "file"))
    try FileManager.default.createDirectory(
      at: directory.appending(path: "file"), withIntermediateDirectories: false)
    try Data("keep".utf8).write(to: directory.appending(path: "file/new"))
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    do {
      _ = try await workspace.prepareDiscard(in: worktree)
      XCTFail("Accepted a directory replacement")
    } catch WorktreeDiscardError.unsupportedPath {}
    XCTAssertEqual(
      try String(contentsOf: directory.appending(path: "file/new"), encoding: .utf8), "keep")
  }

  func testIndexLockPreventsTrashingNewFiles() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    try Data("keep".utf8).write(to: directory.appending(path: "new.txt"))
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let plan = try await workspace.prepareDiscard(in: worktree)
    let gitFile = try String(contentsOf: directory.appending(path: ".git"), encoding: .utf8)
    let gitDirectory = String(gitFile.dropFirst("gitdir: ".count)).trimmingCharacters(in: .newlines)
    try Data().write(to: URL(filePath: gitDirectory).appending(path: "index.lock"))
    do {
      _ = try await workspace.discardChanges(plan)
      XCTFail("Discarded while another Git operation owns the index")
    } catch WorktreeDiscardError.indexLocked {}
    XCTAssertEqual(
      try String(contentsOf: directory.appending(path: "new.txt"), encoding: .utf8), "keep")
  }

  func testRejectsSymbolicLinkParentAndPreservesOutsideFiles() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let directory = fixture.linkedWorktree
    let parent = directory.appending(path: "folder")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
    try Data("saved".utf8).write(to: parent.appending(path: "file"))
    try commit(in: directory)
    try Data("working".utf8).write(to: parent.appending(path: "file"))
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    let plan = try await workspace.prepareDiscard(in: worktree, paths: ["folder/file"])
    try FileManager.default.moveItem(at: parent, to: directory.appending(path: "backup"))
    let outside = fixture.base.appending(path: "outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    try Data("outside".utf8).write(to: outside.appending(path: "file"))
    try FileManager.default.createSymbolicLink(
      atPath: parent.path, withDestinationPath: outside.path)
    do {
      _ = try await workspace.discardChanges(plan)
      XCTFail("Followed a symbolic-link parent")
    } catch WorktreeDiscardError.unsupportedPath {}
    XCTAssertEqual(
      try String(contentsOf: outside.appending(path: "file"), encoding: .utf8), "outside")
    XCTAssertEqual(
      try String(contentsOf: directory.appending(path: "backup/file"), encoding: .utf8), "working")
  }

  func testSubmoduleEntryCannotBeDiscardedAsAnOrdinaryFile() async throws {
    let fixture = try makeRepositoryWithLinkedWorktree()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let workspace = GitWorkspace()
    let worktree = try await linkedWorktree(in: fixture.repository, workspace: workspace)
    try runGit(
      ["update-index", "--add", "--cacheinfo", "160000,\(worktree.head),module"],
      in: fixture.linkedWorktree)
    do {
      _ = try await workspace.prepareDiscard(in: worktree)
      XCTFail("Accepted a submodule entry")
    } catch WorktreeDiscardError.unsupportedPath {}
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
