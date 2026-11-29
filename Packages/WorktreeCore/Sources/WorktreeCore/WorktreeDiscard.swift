import CryptoKit
import Darwin
import Foundation

public struct WorktreeDiscardPlan: Identifiable, Sendable {
  public let id = UUID()
  public let worktreePath: URL
  public var head: String { snapshot.head }
  public let paths: [String]
  public let restoredFileCount: Int
  public let trashedFileCount: Int
  public let stagedFileCount: Int
  public let unstagedFileCount: Int
  fileprivate let requestedPaths: Set<String>?
  fileprivate let snapshot: DiscardSnapshot
}

public struct WorktreeDiscardResult: Sendable {
  public let trashedFiles: [URL]
}

public enum WorktreeDiscardError: Error, LocalizedError, Sendable {
  case noChanges, stalePlan, indexLocked
  case unsupportedPath(String)
  case partialFailure(String)

  public var errorDescription: String? {
    switch self {
    case .noChanges: return CoreL10n.format("error.discard.no_changes")
    case .stalePlan: return CoreL10n.format("error.discard.stale_plan")
    case .indexLocked: return CoreL10n.format("error.discard.index_locked")
    case .unsupportedPath(let path): return CoreL10n.format("error.discard.unsupported_path", path)
    case .partialFailure(let reason):
      return CoreL10n.format("error.discard.partial_failure", reason)
    }
  }
}

extension GitWorkspace {
  /// Captures the exact HEAD, index versions and on-disk contents to be confirmed by the user.
  /// A selected rename includes both its original and destination paths.
  public func prepareDiscard(
    in worktree: GitWorktree, paths: Set<String>? = nil
  ) async throws -> WorktreeDiscardPlan {
    try await Task.detached {
      try DiscardReader(path: worktree.path).prepare(paths: paths)
    }.value
  }

  public func discardChanges(_ plan: WorktreeDiscardPlan) async throws -> WorktreeDiscardResult {
    try Task.checkCancellation()
    return try await Task.detached {
      let reader = DiscardReader(path: plan.worktreePath)
      let current: WorktreeDiscardPlan
      do { current = try reader.prepare(paths: plan.requestedPaths) } catch WorktreeDiscardError
        .noChanges
      {
        throw WorktreeDiscardError.stalePlan
      }
      guard current.snapshot == plan.snapshot else { throw WorktreeDiscardError.stalePlan }
      try Task.checkCancellation()
      // Once mutation begins, finish the operation even if the presenting view goes away.
      var trashed: [URL] = []
      var started = false
      do {
        for name in plan.paths where plan.snapshot.headEntries[name] == nil {
          guard plan.snapshot.disk[name] != .missing else { continue }
          guard try reader.diskState(name) == plan.snapshot.disk[name] else {
            throw WorktreeDiscardError.stalePlan
          }
          started = true
          var destination: NSURL?
          try FileManager.default.trashItem(
            at: plan.worktreePath.appending(path: name), resultingItemURL: &destination)
          if let destination { trashed.append(destination as URL) }
        }
        let tracked = plan.paths.filter {
          plan.snapshot.headEntries[$0] != nil || plan.snapshot.indexEntries[$0] != nil
        }
        if !tracked.isEmpty {
          try reader.verifyBeforeRestore(plan)
          let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
          try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
          defer { try? FileManager.default.removeItem(at: directory) }
          let pathspec = directory.appending(path: "paths")
          try Data(tracked.flatMap { Array($0.utf8) + [0] }).write(to: pathspec)
          started = true
          _ = try GitCommandRunner().runData(
            [
              "--literal-pathspecs", "restore", "--source=\(plan.snapshot.head)", "--staged",
              "--worktree", "--pathspec-from-file=\(pathspec.path)", "--pathspec-file-nul",
            ], in: plan.worktreePath)
        }
        return WorktreeDiscardResult(trashedFiles: trashed)
      } catch {
        if started { throw WorktreeDiscardError.partialFailure(error.localizedDescription) }
        throw error
      }
    }.value
  }
}

private struct DiscardSnapshot: Equatable, Sendable {
  let head: String
  let headRef: String?
  let gitDirectory: String
  let rootIdentity: [UInt64]
  let changes: [DiscardChange]
  let headEntries: [String: Data]
  let indexEntries: [String: Data]
  let disk: [String: DiscardDiskState]
}

private struct DiscardChange: Equatable, Sendable {
  let paths: Set<String>
  let staged: Bool
  let unstaged: Bool
}

private enum DiscardDiskState: Equatable, Sendable {
  case missing
  case file(mode: UInt16, digest: Data)
  case symlink(String)
}

private struct DiscardReader {
  let path: URL
  private let deadline: DispatchTime = .now() + .seconds(30)

  func prepare(paths requested: Set<String>?) throws -> WorktreeDiscardPlan {
    let root = try text(["rev-parse", "--show-toplevel"])
    guard URL(filePath: root).resolvingSymlinksInPath().path == path.resolvingSymlinksInPath().path
    else {
      throw WorktreeDiscardError.stalePlan
    }
    var rootInfo = stat()
    guard stat(path.path, &rootInfo) == 0 else { throw WorktreeDiscardError.stalePlan }
    let gitDirectory = try text(["rev-parse", "--absolute-git-dir"])
    guard !FileManager.default.fileExists(atPath: gitDirectory + "/index.lock") else {
      throw WorktreeDiscardError.indexLocked
    }
    let head = try text(["rev-parse", "--verify", "HEAD"])
    let headRef = try currentHeadRef()
    let all = try changes()
    if let requested {
      for name in requested { try validate(name) }
      guard !requested.isEmpty else { throw WorktreeDiscardError.noChanges }
      guard requested.isSubset(of: Set(all.flatMap(\.paths))) else {
        throw WorktreeDiscardError.stalePlan
      }
    }
    var selected = requested ?? Set(all.flatMap(\.paths))
    // A path can occur in both a staged rename and a separate working-directory edit.
    var edits: [DiscardChange] = []
    repeat {
      let count = selected.count
      edits = all.filter { !$0.paths.isDisjoint(with: selected) }
      selected.formUnion(edits.flatMap(\.paths))
      if count == selected.count { break }
    } while true
    guard !edits.isEmpty else { throw WorktreeDiscardError.noChanges }
    let paths = selected.sorted()
    let headEntries = try entries(["ls-tree", "-r", "-z", head, "--"], paths: paths)
    let indexEntries = try entries(["ls-files", "--stage", "-z", "--"], paths: paths)
    var disk: [String: DiscardDiskState] = [:]
    for name in paths {
      for entry in [headEntries[name], indexEntries[name]].compactMap({ $0 }) {
        guard !entry.starts(with: Data("160000 ".utf8)) else {
          throw WorktreeDiscardError.unsupportedPath(name)
        }
      }
      disk[name] = try diskState(name)
    }
    guard try text(["rev-parse", "HEAD"]) == head, try currentHeadRef() == headRef,
      try changes() == all,
      try entries(["ls-files", "--stage", "-z", "--"], paths: paths) == indexEntries
    else {
      throw WorktreeDiscardError.stalePlan
    }
    return WorktreeDiscardPlan(
      worktreePath: path, paths: paths,
      restoredFileCount: paths.count { headEntries[$0] != nil },
      trashedFileCount: paths.count { headEntries[$0] == nil && disk[$0] != .missing },
      stagedFileCount: edits.count(where: \.staged),
      unstagedFileCount: edits.count(where: \.unstaged),
      requestedPaths: requested,
      snapshot: DiscardSnapshot(
        head: head, headRef: headRef, gitDirectory: gitDirectory,
        rootIdentity: [UInt64(rootInfo.st_dev), UInt64(rootInfo.st_ino)], changes: edits,
        headEntries: headEntries, indexEntries: indexEntries, disk: disk))
  }

  func verifyBeforeRestore(_ plan: WorktreeDiscardPlan) throws {
    guard try text(["rev-parse", "HEAD"]) == plan.snapshot.head,
      try currentHeadRef() == plan.snapshot.headRef,
      try entries(["ls-files", "--stage", "-z", "--"], paths: plan.paths)
        == plan.snapshot.indexEntries
    else { throw WorktreeDiscardError.stalePlan }
    for name in plan.paths {
      let expected = plan.snapshot.headEntries[name] == nil ? .missing : plan.snapshot.disk[name]!
      guard try diskState(name) == expected else { throw WorktreeDiscardError.stalePlan }
    }
  }

  private func currentHeadRef() throws -> String? {
    do { return try text(["symbolic-ref", "--quiet", "HEAD"]) } catch let error as GitCommandError
      where error.terminationStatus == 1
    { return nil }
  }

  func diskState(_ name: String) throws -> DiscardDiskState {
    try validate(name)
    var parent = path
    for component in name.split(separator: "/").dropLast() {
      parent.append(path: String(component))
      var info = stat()
      if lstat(parent.path, &info) != 0 {
        if errno == ENOENT { break }
        throw WorktreeDiscardError.unsupportedPath(name)
      }
      guard info.st_mode & S_IFMT == S_IFDIR else {
        throw WorktreeDiscardError.unsupportedPath(name)
      }
      if FileManager.default.fileExists(atPath: parent.appending(path: ".git").path) {
        throw WorktreeDiscardError.unsupportedPath(name)
      }
    }
    let url = path.appending(path: name)
    var info = stat()
    if lstat(url.path, &info) != 0 {
      if errno == ENOENT { return .missing }
      throw WorktreeDiscardError.unsupportedPath(name)
    }
    switch info.st_mode & S_IFMT {
    case S_IFLNK:
      return .symlink(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
    case S_IFREG:
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      var hash = SHA256()
      while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
        guard DispatchTime.now() < deadline else { throw WorktreeDiffError.timedOut }
        hash.update(data: chunk)
      }
      var after = stat()
      guard lstat(url.path, &after) == 0, info.st_ino == after.st_ino,
        info.st_mode == after.st_mode, info.st_size == after.st_size,
        info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
        info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
        info.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
        info.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
      else { throw WorktreeDiscardError.stalePlan }
      return .file(mode: info.st_mode, digest: Data(hash.finalize()))
    default: throw WorktreeDiscardError.unsupportedPath(name)
    }
  }

  private func changes() throws -> [DiscardChange] {
    let fields = try data([
      "status", "--porcelain=v1", "-z", "--untracked-files=all", "--renames",
      "--ignore-submodules=none",
    ]).split(separator: 0)
    var edits: [DiscardChange] = []
    var offset = 0
    while offset < fields.count {
      let field = fields[offset]
      guard field.count > 3, let name = String(data: field.dropFirst(3), encoding: .utf8) else {
        throw WorktreeDiscardError.unsupportedPath("—")
      }
      let code = String(decoding: field.prefix(2), as: UTF8.self)
      guard !code.contains("U"), code != "AA", code != "DD" else {
        throw WorktreeDiscardError.unsupportedPath(name)
      }
      var paths: Set<String> = [name]
      if code.contains("R") || code.contains("C") {
        offset += 1
        guard offset < fields.count, let previous = String(data: fields[offset], encoding: .utf8)
        else {
          throw WorktreeDiscardError.unsupportedPath(name)
        }
        paths.insert(previous)
      }
      edits.append(
        DiscardChange(
          paths: paths, staged: code != "??" && code.first != " ",
          unstaged: code == "??" || code.last != " "))
      offset += 1
    }
    return edits
  }

  private func entries(_ arguments: [String], paths: [String]) throws -> [String: Data] {
    var result: [String: Data] = [:]
    let selected = Set(paths)
    for start in stride(from: 0, to: paths.count, by: 64) {
      let batch = paths[start..<min(start + 64, paths.count)]
      for record in try data(arguments + batch).split(separator: 0) {
        let fields = record.split(separator: 9, maxSplits: 1)
        guard fields.count == 2, let name = String(data: fields[1], encoding: .utf8),
          selected.contains(name), result[name] == nil
        else { throw WorktreeDiscardError.unsupportedPath(String(decoding: record, as: UTF8.self)) }
        result[name] = Data(fields[0])
      }
    }
    return result
  }

  private func validate(_ name: String) throws {
    let components = name.split(separator: "/", omittingEmptySubsequences: false)
    guard !name.isEmpty, !name.contains("\0"),
      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" })
    else { throw WorktreeDiscardError.unsupportedPath(name) }
  }

  private func text(_ arguments: [String]) throws -> String {
    String(decoding: try data(arguments), as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  private func data(_ arguments: [String]) throws -> Data {
    try GitCommandRunner().runData(
      ["--no-optional-locks", "--literal-pathspecs"] + arguments, in: path, deadline: deadline)
  }
}
