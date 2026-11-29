import Foundation

public enum WorktreeDiffScope: String, CaseIterable, Codable, Sendable {
  case ahead, behind, all, unstaged, staged, uncommitted
}

public enum WorktreeDiffVersion: String, CaseIterable, Sendable {
  case current, staged
}

public struct WorktreeUncommittedFile: Identifiable, Equatable, Sendable {
  public var id: String { file.path }
  public let currentFile: WorktreeFileChange?
  public let stagedVersion: WorktreeFileChange?
  public var file: WorktreeFileChange { currentFile ?? stagedVersion! }
  public var defaultVersion: WorktreeDiffVersion { currentFile == nil ? .staged : .current }
  public var availableVersions: [WorktreeDiffVersion] {
    (currentFile == nil ? [] : [.current]) + (stagedVersion == nil ? [] : [.staged])
  }

  public func change(for version: WorktreeDiffVersion) -> WorktreeFileChange? {
    version == .current ? currentFile : stagedVersion
  }
}

public struct WorktreeFileChange: Identifiable, Hashable, Sendable {
  public var id: String { path }
  public let path: String
  public let previousPath: String?
  public let status: String
  public let additions: Int
  public let deletions: Int
  public let isBinary: Bool
  public internal(set) var isUntracked = false
}

public struct WorktreeDiffGroup: Identifiable, Equatable, Sendable {
  public var id: WorktreeDiffScope { scope }
  public let scope: WorktreeDiffScope
  public let files: [WorktreeFileChange]
  public let commitCount: Int
  public var additions: Int { files.reduce(0) { $0 + $1.additions } }
  public var deletions: Int { files.reduce(0) { $0 + $1.deletions } }
}

public struct WorktreeComparison: Equatable, Sendable {
  public let worktreePath: URL
  public let head: String
  public let targetName: String?
  public let targetCommit: String?
  public let commonBase: String?
  public let groups: [WorktreeDiffGroup]
  public let uncommittedFiles: [WorktreeUncommittedFile]
}

public struct WorktreeFilePatch: Equatable, Sendable {
  public let text: String
  public let isBinary: Bool
}

public struct WorktreeDiffContents: Codable, Sendable {
  public let oldContents: String?
  public let newContents: String?
}

public enum WorktreeDiffError: Error, LocalizedError, Sendable {
  case targetUnavailable, staleComparison, invalidPath, unsupportedFile, tooLarge, timedOut

  public var errorDescription: String? {
    CoreL10n.format("error.diff.\(self)")
  }
}

extension GitWorkspace {
  public func comparison(of worktree: GitWorktree) async throws -> WorktreeComparison {
    try await DiffReader(path: worktree.path).comparison()
  }

  public func patch(
    for file: WorktreeFileChange, scope: WorktreeDiffScope, in comparison: WorktreeComparison,
    version: WorktreeDiffVersion? = nil
  ) async throws -> WorktreeFilePatch {
    try await DiffReader(path: comparison.worktreePath).patch(
      file, scope: scope, in: comparison, version: version)
  }

  public func contents(
    for file: WorktreeFileChange, scope: WorktreeDiffScope, in comparison: WorktreeComparison,
    version: WorktreeDiffVersion? = nil
  ) async throws -> WorktreeDiffContents {
    try await DiffReader(path: comparison.worktreePath).contents(
      file, scope: scope, in: comparison, version: version)
  }
}

private struct DiffReader {
  let path: URL
  private let runner = GitCommandRunner()

  func comparison() async throws -> WorktreeComparison {
    let head = try await text(["rev-parse", "--verify", "HEAD"])
    var targetName: String?
    var targetCommit: String?
    var commonBase: String?
    do {
      let ref = try await text(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"])
      guard ref.hasPrefix("refs/remotes/origin/"), ref != "refs/remotes/origin/HEAD" else {
        throw WorktreeDiffError.targetUnavailable
      }
      targetCommit = try await text(["rev-parse", "--verify", "\(ref)^{commit}"])
      targetName = String(ref.dropFirst("refs/remotes/".count))
      commonBase = try await text(["merge-base", head, targetCommit!])
    } catch is GitCommandError {
      // Working changes remain available without a remote default branch or common history.
    }
    if commonBase == nil {
      targetName = nil
      targetCommit = nil
    }
    let untrackedPaths = try await data(["ls-files", "--others", "--exclude-standard", "-z"])
    var untracked: [WorktreeFileChange] = []
    for entry in untrackedPaths.split(separator: 0) {
      let name = String(decoding: entry, as: UTF8.self)
      try validate(name)
      let contents: String?
      var binary = false
      do { contents = try diskContents(name) } catch WorktreeDiffError.unsupportedFile {
        contents = nil
        binary = true
      } catch { contents = nil }
      let additions =
        contents.map {
          $0.split(separator: "\n", omittingEmptySubsequences: false).count
            - ($0.hasSuffix("\n") || $0.isEmpty ? 1 : 0)
        } ?? 0
      untracked.append(
        WorktreeFileChange(
          path: name, previousPath: nil, status: "?", additions: additions, deletions: 0,
          isBinary: binary, isUntracked: true))
    }
    var groups: [WorktreeDiffGroup] = []
    for scope in WorktreeDiffScope.allCases {
      let options: [String]
      var commits = 0
      switch scope {
      case .unstaged: options = []
      case .staged: options = ["--cached", head]
      case .uncommitted: options = [head]
      case .ahead:
        guard let commonBase, let targetCommit else { continue }
        options = [commonBase]
        commits = Int(try await text(["rev-list", "--count", "\(targetCommit)..\(head)"])) ?? 0
      case .behind:
        guard let commonBase, let targetCommit else { continue }
        options = [commonBase, targetCommit]
        commits = Int(try await text(["rev-list", "--count", "\(head)..\(targetCommit)"])) ?? 0
      case .all:
        guard let targetCommit, commonBase != nil else { continue }
        options = [targetCommit]
      }
      var files = try await changedFiles(options)
      if scope == .unstaged { files += untracked }
      if scope == .ahead || scope == .all || scope == .uncommitted {
        let oldRevision =
          scope == .uncommitted ? head : (scope == .ahead ? commonBase! : targetCommit!)
        for file in untracked {
          files.removeAll { $0.path == file.path }
          let oldData = try await data(["ls-tree", "-z", oldRevision, "--", file.path])
          if oldData.isEmpty {
            files.append(file)
            continue
          }
          let header =
            oldData.split(separator: 9, maxSplits: 1).first.map {
              String(decoding: $0, as: UTF8.self)
            } ?? ""
          let fields = header.split(separator: " ")
          let values = try path.appending(path: file.path).resourceValues(forKeys: [
            .isSymbolicLinkKey, .isExecutableKey,
          ])
          let mode =
            values.isSymbolicLink == true
            ? "120000" : (values.isExecutable == true ? "100755" : "100644")
          let matches: Bool
          if values.isSymbolicLink == true {
            if let old = try? await blob(oldRevision, file.path),
              let new = try? diskContents(file.path)
            {
              matches = old == new
            } else {
              matches = false
            }
          } else {
            let hash = try await text(["hash-object", "--no-filters", "--", file.path])
            matches = fields.count == 3 && fields[2] == hash
          }
          if fields.count == 3, fields[0] == mode, matches { continue }
          var statistics = Data()
          var binary = file.isBinary
          if !binary {
            do {
              statistics = try await untrackedDifference(
                file.path, base: oldRevision, statistics: true)
            } catch WorktreeDiffError.unsupportedFile { binary = true } catch WorktreeDiffError
              .tooLarge
            {}
          }
          let stats = statistics.split(separator: 9, maxSplits: 2)
          files.append(
            WorktreeFileChange(
              path: file.path, previousPath: nil, status: "M",
              additions: Int(String(decoding: stats.first ?? Data.SubSequence(), as: UTF8.self))
                ?? 0,
              deletions: stats.count > 1
                ? (Int(String(decoding: stats[1], as: UTF8.self)) ?? 0) : 0,
              isBinary: binary, isUntracked: true))
        }
      }
      groups.append(WorktreeDiffGroup(scope: scope, files: files, commitCount: commits))
    }
    let current = groups.first { $0.scope == .uncommitted }!.files
    let staged = groups.first { $0.scope == .staged }!.files
    let changedFromIndex = Set(
      groups.first { $0.scope == .unstaged }!.files.flatMap {
        [$0.path, $0.previousPath].compactMap { $0 }
      })
    let workingByPath = Dictionary(uniqueKeysWithValues: current.map { ($0.path, $0) })
    let stagedByPath = Dictionary(uniqueKeysWithValues: staged.map { ($0.path, $0) })
    let uncommitted = Set(workingByPath.keys).union(stagedByPath.keys).sorted().map { name in
      let working = workingByPath[name]
      let saved = stagedByPath[name]
      let distinct =
        working == nil || changedFromIndex.contains(name)
        || saved?.previousPath.map(changedFromIndex.contains) == true
      return WorktreeUncommittedFile(currentFile: working, stagedVersion: distinct ? saved : nil)
    }
    groups.removeAll { $0.scope == .uncommitted }
    groups.append(
      WorktreeDiffGroup(scope: .uncommitted, files: uncommitted.map(\.file), commitCount: 0))
    guard try await text(["rev-parse", "--verify", "HEAD"]) == head else {
      throw WorktreeDiffError.staleComparison
    }
    return WorktreeComparison(
      worktreePath: path, head: head, targetName: targetName, targetCommit: targetCommit,
      commonBase: commonBase, groups: groups, uncommittedFiles: uncommitted)
  }

  func patch(
    _ file: WorktreeFileChange, scope: WorktreeDiffScope, in comparison: WorktreeComparison,
    version: WorktreeDiffVersion? = nil
  )
    async throws -> WorktreeFilePatch
  {
    try validate(file, scope: scope, in: comparison)
    if let staged = try stagedChange(file, scope: scope, version: version, in: comparison) {
      return try await patch(staged, scope: .staged, in: comparison)
    }
    guard try await text(["rev-parse", "--verify", "HEAD"]) == comparison.head else {
      throw WorktreeDiffError.staleComparison
    }
    if file.isBinary { return WorktreeFilePatch(text: "", isBinary: true) }
    if file.status == "U" { throw WorktreeDiffError.unsupportedFile }
    if file.isUntracked, file.status == "M" {
      let base =
        scope == .uncommitted
        ? comparison.head : (scope == .ahead ? comparison.commonBase : comparison.targetCommit)
      guard let base else { throw WorktreeDiffError.targetUnavailable }
      return WorktreeFilePatch(
        text: String(decoding: try await untrackedDifference(file.path, base: base), as: UTF8.self),
        isBinary: false)
    }
    let options = try revisions(scope, in: comparison)
    let paths = [file.previousPath, file.path].compactMap { $0 }
    let patch = try await data(
      ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--unified=3"]
        + (file.isUntracked
          ? ["--no-index", "--", "/dev/null", file.path] : options + ["--"] + paths),
      exitCodes: file.isUntracked ? [0, 1] : [0])
    return WorktreeFilePatch(
      text: String(decoding: patch, as: UTF8.self),
      isBinary: patch.starts(with: Data("Binary files ".utf8))
        || String(decoding: patch, as: UTF8.self).contains("\nBinary files "))
  }

  func contents(
    _ file: WorktreeFileChange, scope: WorktreeDiffScope, in comparison: WorktreeComparison,
    version: WorktreeDiffVersion? = nil
  ) async throws -> WorktreeDiffContents {
    try validate(file, scope: scope, in: comparison)
    if let staged = try stagedChange(file, scope: scope, version: version, in: comparison) {
      return try await contents(staged, scope: .staged, in: comparison)
    }
    guard try await text(["rev-parse", "--verify", "HEAD"]) == comparison.head else {
      throw WorktreeDiffError.staleComparison
    }
    let oldRevision: String?
    let newRevision: String?
    switch scope {
    case .unstaged:
      oldRevision = ""
      newRevision = nil
    case .staged:
      oldRevision = comparison.head
      newRevision = ""
    case .ahead:
      oldRevision = comparison.commonBase
      newRevision = nil
    case .behind:
      oldRevision = comparison.commonBase
      newRevision = comparison.targetCommit
    case .all:
      oldRevision = comparison.targetCommit
      newRevision = nil
    case .uncommitted:
      oldRevision = comparison.head
      newRevision = nil
    }
    let oldContents =
      file.status == "A" || file.status == "?"
      ? nil : try await blob(oldRevision ?? "", file.previousPath ?? file.path)
    let newContents: String?
    if file.status == "D" {
      newContents = nil
    } else if let newRevision {
      newContents = try await blob(newRevision, file.path)
    } else {
      newContents = try diskContents(file.path)
    }
    return WorktreeDiffContents(oldContents: oldContents, newContents: newContents)
  }

  private func changedFiles(_ options: [String]) async throws -> [WorktreeFileChange] {
    let names = try await data(
      ["diff", "--no-ext-diff", "--no-textconv", "--name-status", "-z", "--find-renames"] + options
        + ["--"]
    )
    .split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    let stats = try await data(
      ["diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", "--find-renames"] + options + [
        "--"
      ]
    )
    .split(separator: 0, omittingEmptySubsequences: false)
    var counts: [String: (Int, Int, Bool)] = [:]
    var offset = 0
    while offset < stats.count, !stats[offset].isEmpty {
      let fields = stats[offset].split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
      guard fields.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
      let name: String
      if fields[2].isEmpty {
        guard offset + 2 < stats.count else { throw CocoaError(.fileReadCorruptFile) }
        name = String(decoding: stats[offset + 2], as: UTF8.self)
        offset += 3
      } else {
        name = String(decoding: fields[2], as: UTF8.self)
        offset += 1
      }
      counts[name] = (
        Int(String(decoding: fields[0], as: UTF8.self)) ?? 0,
        Int(String(decoding: fields[1], as: UTF8.self)) ?? 0,
        fields[0] == Data("-".utf8)
      )
    }
    var files: [WorktreeFileChange] = []
    var index = 0
    while index < names.count {
      let status = String(names[index].prefix(1))
      let renamed = status == "R" || status == "C"
      guard index + (renamed ? 2 : 1) < names.count else { throw CocoaError(.fileReadCorruptFile) }
      let previous = renamed ? names[index + 1] : nil
      let name = names[index + (renamed ? 2 : 1)]
      try validate(name)
      let count = counts[name] ?? (0, 0, false)
      files.append(
        WorktreeFileChange(
          path: name, previousPath: previous, status: status, additions: count.0,
          deletions: count.1, isBinary: count.2))
      index += renamed ? 3 : 2
    }
    let conflictedPaths = Set(files.filter { $0.status == "U" }.map(\.path))
    var seen: Set<String> = []
    return files.filter {
      (!conflictedPaths.contains($0.path) || $0.status == "U") && seen.insert($0.path).inserted
    }
  }

  private func untrackedDifference(_ name: String, base: String, statistics: Bool = false)
    async throws -> Data
  {
    let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(
      at: temporary, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: temporary) }
    let old = temporary.appending(path: "before")
    let new = temporary.appending(path: "after")
    try Data(try await blob(base, name).utf8).write(to: old)
    try Data(try diskContents(name).utf8).write(to: new)
    let output = try await data(
      [
        "diff", "--no-index", "--no-color", "--no-ext-diff", "--no-textconv",
        statistics ? "--numstat" : "--unified=3", "--", old.path, new.path,
      ], exitCodes: [0, 1])
    guard !statistics else { return output }
    let patch = String(decoding: output, as: UTF8.self).components(separatedBy: "\n").map { line in
      guard line.hasPrefix("diff --git ") || line.hasPrefix("--- ") || line.hasPrefix("+++ ") else {
        return line
      }
      return line.replacingOccurrences(of: temporary.path, with: "")
    }.joined(separator: "\n")
    return Data(patch.utf8)
  }

  private func revisions(_ scope: WorktreeDiffScope, in comparison: WorktreeComparison) throws
    -> [String]
  {
    switch scope {
    case .unstaged: return []
    case .staged: return ["--cached", comparison.head]
    case .uncommitted: return [comparison.head]
    case .ahead:
      guard let base = comparison.commonBase else { throw WorktreeDiffError.targetUnavailable }
      return [base]
    case .behind:
      guard let base = comparison.commonBase, let target = comparison.targetCommit else {
        throw WorktreeDiffError.targetUnavailable
      }
      return [base, target]
    case .all:
      guard let target = comparison.targetCommit else { throw WorktreeDiffError.targetUnavailable }
      return [target]
    }
  }

  private func stagedChange(
    _ file: WorktreeFileChange, scope: WorktreeDiffScope, version: WorktreeDiffVersion?,
    in comparison: WorktreeComparison
  ) throws -> WorktreeFileChange? {
    guard scope == .uncommitted else {
      guard version == nil else { throw WorktreeDiffError.invalidPath }
      return nil
    }
    guard let versions = comparison.uncommittedFiles.first(where: { $0.id == file.path }),
      let change = versions.change(for: version ?? versions.defaultVersion)
    else { throw WorktreeDiffError.invalidPath }
    return (version ?? versions.defaultVersion) == .staged ? change : nil
  }

  private func validate(
    _ file: WorktreeFileChange, scope: WorktreeDiffScope, in comparison: WorktreeComparison
  ) throws {
    guard comparison.worktreePath == path,
      comparison.groups.first(where: { $0.scope == scope })?.files.contains(file) == true
    else { throw WorktreeDiffError.invalidPath }
    try validate(file.path)
    if let previous = file.previousPath { try validate(previous) }
  }

  private func validate(_ name: String) throws {
    guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\0"),
      !name.split(separator: "/").contains("..")
    else { throw WorktreeDiffError.invalidPath }
  }

  private func blob(_ revision: String, _ name: String) async throws -> String {
    let bytes = try await data(["show", "\(revision):\(name)"])
    guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
      throw WorktreeDiffError.unsupportedFile
    }
    return text
  }

  private func diskContents(_ name: String) throws -> String {
    let url = path.appending(path: name)
    let resolved = url.deletingLastPathComponent().resolvingSymlinksInPath().path
    let root = path.resolvingSymlinksInPath().path
    guard resolved == root || resolved.hasPrefix(root + "/") else {
      throw WorktreeDiffError.invalidPath
    }
    let values = try url.resourceValues(forKeys: [
      .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
    ])
    if values.isSymbolicLink == true {
      return try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }
    guard values.isRegularFile == true else { throw WorktreeDiffError.unsupportedFile }
    guard (values.fileSize ?? 0) <= 8_000_000 else { throw WorktreeDiffError.tooLarge }
    let bytes = try Data(contentsOf: url)
    guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
      throw WorktreeDiffError.unsupportedFile
    }
    return text
  }

  private func text(_ arguments: [String]) async throws -> String {
    String(decoding: try await data(arguments), as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  private func data(_ arguments: [String], exitCodes: Set<Int32> = [0]) async throws -> Data {
    try await runner.readData(
      [
        "--no-optional-locks", "--literal-pathspecs", "-c", "diff.external=", "-c",
        "diff.ignoreSubmodules=none",
      ] + arguments,
      in: path, acceptedExitCodes: exitCodes)
  }
}
