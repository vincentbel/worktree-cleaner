import Darwin
import Foundation
import os

struct CleanupTarget {
  let name: String
  let commit: String
}

final class SquashMatchCache: Sendable {
  struct Key: Equatable {
    let directory: URL
    let target: String
  }

  private let storage = OSAllocatedUnfairLock(
    initialState: (key: Key?.none, matches: [String: String]())
  )

  func match(for head: String, at key: Key) -> String? {
    storage.withLock { $0.key == key ? $0.matches[head] : nil }
  }

  func store(_ commit: String, for head: String, at key: Key) {
    storage.withLock {
      if $0.key != key {
        $0 = (key, [:])
      }
      $0.matches[head] = commit
    }
  }
}

struct GitChangeInspection {
  let target: CleanupTarget
  let directory: URL
  let cache: SquashMatchCache?
  private let deadline: DispatchTime = .now() + .seconds(4)
  private var messageIndex: [String: [MainlineCommit]]?

  init(target: CleanupTarget, directory: URL, cache: SquashMatchCache?) {
    self.target = target
    self.directory = directory
    self.cache = cache
  }

  mutating func squashMatch(for head: String) -> String? {
    let key = SquashMatchCache.Key(directory: directory, target: target.commit)
    if let cached = cache?.match(for: head, at: key) {
      return cached
    }
    guard let match = try? findSquashMatch(for: head) else { return nil }
    cache?.store(match, for: head, at: key)
    return match
  }

  private mutating func findSquashMatch(for head: String) throws -> String? {
    let bases = try run(["merge-base", "--all", head, target.commit]).split(separator: "\n")
    guard bases.count == 1, let base = bases.first.map(String.init) else { return nil }
    let subjects = try run(["log", "--format=%s", "\(base)..\(head)"])
      .split(separator: "\n").map { Self.messageKey(String($0)) }
    guard !subjects.isEmpty else { return nil }
    if messageIndex == nil {
      messageIndex = try readMessageIndex()
    }
    let candidates = Set(subjects.flatMap { messageIndex?[$0] ?? [] })
      .sorted { $0.position < $1.position }
    guard !candidates.isEmpty else { return nil }

    let worktreeChanges = try changes(from: base, to: head)
    guard !worktreeChanges.isEmpty else { return nil }
    for candidate in candidates {
      // The same edit might also have appeared before the worktree diverged.
      do {
        _ = try run(["merge-base", "--is-ancestor", base, candidate.parent])
      } catch let error as GitCommandError where error.terminationStatus == 1 {
        continue
      }
      let landed = try changes(from: candidate.parent, to: candidate.commit)
      if worktreeChanges.allSatisfy({ landed[$0.key] == $0.value }) {
        return candidate.commit
      }
    }
    return nil
  }

  private struct MainlineCommit: Hashable {
    let commit: String
    let parent: String
    let position: Int
  }

  private func readMessageIndex() throws -> [String: [MainlineCommit]] {
    let data = try runData(
      [
        "log", "--first-parent", "--max-count=2048", "-z", "--format=%H%x00%P%x00%s%x00%b",
        target.commit,
      ]
    )
    let fields = data.split(separator: 0, omittingEmptySubsequences: false)
    var index: [String: [MainlineCommit]] = [:]
    for offset in stride(from: 0, to: fields.count - 3, by: 4) {
      let parents = String(decoding: fields[offset + 1], as: UTF8.self)
      guard let parent = parents.split(separator: " ").first else { continue }
      let candidate = MainlineCommit(
        commit: String(decoding: fields[offset], as: UTF8.self),
        parent: String(parent),
        position: offset
      )
      let subject = String(decoding: fields[offset + 2], as: UTF8.self)
      let body = String(decoding: fields[offset + 3], as: UTF8.self)
      let keys = Set(([subject] + body.components(separatedBy: .newlines)).map(Self.messageKey))
      for key in keys where !key.isEmpty {
        index[key, default: []].append(candidate)
      }
    }
    return index
  }

  private static func messageKey(_ message: String) -> String {
    var key = message.trimmingCharacters(in: .whitespaces)
    if key.hasPrefix("* ") || key.hasPrefix("- ") {
      key.removeFirst(2)
    }
    if let suffix = key.range(of: #" \(#[0-9]+\)$"#, options: .regularExpression) {
      key.removeSubrange(suffix)
    }
    return key
  }

  private func changes(from old: String, to new: String) throws -> [Data: Data] {
    let data = try runData([
      "diff-tree", "-r", "--raw", "-z", "--no-commit-id", "--no-abbrev", "--no-renames",
      "--ignore-submodules=none", old, new,
    ])
    let fields = data.split(separator: 0, omittingEmptySubsequences: false)
    guard fields.count % 2 == 1, fields.last?.isEmpty == true else {
      throw CocoaError(.fileReadCorruptFile)
    }
    // Each raw record pairs old/new modes and object IDs with the literal path.
    var paths: [Data: Data] = [:]
    for offset in stride(from: 0, to: fields.count - 1, by: 2) {
      guard fields[offset].first == UInt8(ascii: ":"), !fields[offset + 1].isEmpty else {
        throw CocoaError(.fileReadCorruptFile)
      }
      paths[fields[offset + 1]] = fields[offset]
    }
    return paths
  }

  func compareLocalChanges(in worktree: URL) -> LocalChangesComparison? {
    try? compareWorkingTree(in: worktree)
  }

  private func compareWorkingTree(in worktree: URL) throws -> LocalChangesComparison {
    let output = try runData(
      [
        "--no-optional-locks", "status", "--porcelain=v2", "--no-renames", "--untracked-files=all",
        "-z",
      ],
      in: worktree
    )
    var result = LocalChangesComparison(target: target.name)
    var edits: [LocalEdit] = []
    for field in output.split(separator: 0) {
      if let text = String(data: field, encoding: .utf8), let edit = LocalEdit(text) {
        edits.append(edit)
      } else {
        result.unverifiedFileCount += 1
      }
    }
    for start in stride(from: 0, to: edits.count, by: 64) {
      let batch = edits[start..<min(start + 64, edits.count)]
      guard
        let entries = try? targetEntries(for: batch.map(\.path))
      else {
        result.unverifiedFileCount += edits.count - start
        break
      }
      for edit in batch {
        let entry = entries[Data(edit.path.utf8)]
        if edit.staged && edit.indexEntry != entry {
          result.differingFileCount += 1
        } else if edit.onDisk {
          switch diskMatches(entry, path: edit.path, in: worktree) {
          case true?: result.matchingFileCount += 1
          case false?: result.differingFileCount += 1
          case nil: result.unverifiedFileCount += 1
          }
        } else {
          result.matchingFileCount += 1
        }
      }
    }
    if result.isFullySavedOnTarget {
      // A forced worktree removal can also delete submodule working directories.
      let index = try runData(["ls-files", "--stage", "-z"], in: worktree)
      result.unverifiedFileCount += index.split(separator: 0).count {
        $0.starts(with: Data("160000 ".utf8))
      }
    }
    return result
  }

  private struct TreeEntry: Equatable {
    let mode: String
    let id: String
  }

  private struct LocalEdit {
    let path: String
    let staged: Bool
    let indexEntry: TreeEntry?
    let onDisk: Bool

    init?(_ text: String) {
      if text.hasPrefix("? ") {
        path = String(text.dropFirst(2))
        staged = false
        indexEntry = nil
        onDisk = true
        return
      }
      let fields = text.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
      guard fields.count == 9, fields[0] == "1", fields[1].count == 2 else { return nil }
      path = String(fields[8])
      staged = fields[1].first != "."
      indexEntry =
        fields[4] == "000000" ? nil : TreeEntry(mode: String(fields[4]), id: String(fields[7]))
      onDisk = fields[1].last != "."
    }
  }

  private func targetEntries(for paths: [String]) throws -> [Data: TreeEntry] {
    let output = try runData(
      ["--literal-pathspecs", "ls-tree", "-r", "-z", "--full-tree", target.commit, "--"] + paths
    )
    var entries: [Data: TreeEntry] = [:]
    for record in output.split(separator: 0) {
      let fields = record.split(
        separator: UInt8(ascii: "\t"), maxSplits: 1, omittingEmptySubsequences: false)
      guard fields.count == 2 else { throw CocoaError(.fileReadCorruptFile) }
      let metadata = String(decoding: fields[0], as: UTF8.self).split(separator: " ")
      guard metadata.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
      entries[fields[1]] = TreeEntry(mode: String(metadata[0]), id: String(metadata[2]))
    }
    return entries
  }

  private func diskMatches(_ expected: TreeEntry?, path: String, in worktree: URL) -> Bool? {
    let url = worktree.appending(path: path)
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      return errno == ENOENT || errno == ENOTDIR ? expected == nil : nil
    }
    guard let expected else { return false }
    switch info.st_mode & S_IFMT {
    case S_IFREG:
      let mode = info.st_mode & S_IXUSR == 0 ? "100644" : "100755"
      guard mode == expected.mode else { return false }
      return (try? run(["hash-object", "--no-filters", "--", path], in: worktree))
        .map { $0 == expected.id }
    case S_IFLNK:
      guard expected.mode == "120000" else { return false }
      guard
        let link = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path),
        let contents = try? runData(["cat-file", "blob", expected.id])
      else { return nil }
      return Data(link.utf8) == contents
    default:
      return nil
    }
  }

  private func run(_ arguments: [String], in directory: URL? = nil) throws -> String {
    String(decoding: try runData(arguments, in: directory), as: UTF8.self)
      .trimmingCharacters(in: .newlines)
  }

  private func runData(_ arguments: [String], in directory: URL? = nil) throws -> Data {
    try Task.checkCancellation()
    return try GitCommandRunner().runData(
      arguments, in: directory ?? self.directory, deadline: deadline
    )
  }
}
