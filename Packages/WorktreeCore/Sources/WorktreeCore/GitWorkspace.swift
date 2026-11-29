import Foundation

public enum WorktreeRemovalPolicy: Sendable {
  case cleanableOnly
  case allowUnmerged
}

public struct GitWorkspace: Sendable {
  private let squashMatches = SquashMatchCache()

  public init() {}

  public func discover(
    in baseDirectory: URL
  ) -> AsyncThrowingStream<GitRepository, Error> {
    AsyncThrowingStream { continuation in
      let task = Task.detached {
        do {
          try discoverRepositories(in: baseDirectory) { repository in
            continuation.yield(repository)
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  public func snapshot(
    of repository: GitRepository, inspectChanges: Bool = true
  ) async throws -> RepositorySnapshot {
    let runner = GitCommandRunner()
    let output = try runner.runData(
      ["worktree", "list", "--porcelain", "-z", "--expire", "now"],
      in: repository.workingTreeURL
    )
    let cleanupTarget = try cleanupTarget(in: repository, using: runner)
    let worktrees = try parseWorktrees(
      output,
      repository: repository,
      cleanupTarget: cleanupTarget,
      commitDates: commitDates(in: output, repository: repository),
      inspectChanges: inspectChanges
    )
    let refreshedRepository = GitRepository(
      workingTreeURL: repository.workingTreeURL,
      commonGitDirectoryURL: repository.commonGitDirectoryURL,
      linkedWorktreeCount: max(0, worktrees.count - 1)
    )
    return RepositorySnapshot(
      repository: refreshedRepository,
      worktrees: worktrees
    )
  }

  public func synchronizeDefaultBranch(of repository: GitRepository) async throws -> Bool {
    let runner = GitCommandRunner()
    let directory = repository.workingTreeURL
    let remote = try await remoteDefaultBranch(in: directory, using: runner)
    let trackingRef = "refs/remotes/origin/\(remote.branch)"
    guard trackingRef != "refs/remotes/origin/HEAD",
      try symbolicReference(trackingRef, in: directory, using: runner) == nil
    else {
      throw GitWorkspaceError.invalidRemoteTrackingReference(trackingRef)
    }

    var changed = false
    let localObject = try object(at: trackingRef, in: directory, using: runner)
    if localObject != remote.commit {
      let remoteRef = "refs/heads/\(remote.branch)"
      _ = try await runner.runNetwork(
        [
          "fetch", "--no-tags", "--no-prune", "--no-prune-tags", "--no-auto-maintenance",
          "--no-write-fetch-head", "--refmap=", "origin", remoteRef,
        ],
        in: directory
      )
      let currentRemote = try await remoteDefaultBranch(in: directory, using: runner)
      guard currentRemote.branch == remote.branch, currentRemote.commit == remote.commit else {
        throw GitWorkspaceError.remoteDefaultBranchChanged(directory)
      }
      _ = try runner.runData(["cat-file", "-e", "\(remote.commit)^{commit}"], in: directory)
      try Task.checkCancellation()
      _ = try runner.runData(
        [
          "update-ref", "--no-deref", trackingRef, remote.commit,
          localObject ?? String(repeating: "0", count: remote.commit.count),
        ],
        in: directory
      )
      changed = true
    }

    try Task.checkCancellation()
    if try symbolicReference("refs/remotes/origin/HEAD", in: directory, using: runner)
      != trackingRef
    {
      _ = try runner.runData(
        ["symbolic-ref", "refs/remotes/origin/HEAD", trackingRef],
        in: directory
      )
      changed = true
    }
    return changed
  }

  private func remoteDefaultBranch(
    in directory: URL,
    using runner: GitCommandRunner
  ) async throws -> (branch: String, commit: String) {
    let output = try await runner.runNetwork(
      ["ls-remote", "--symref", "origin", "HEAD"], in: directory)
    let lines = output.split(separator: "\n")
    let prefix = "ref: refs/heads/"
    let suffix = "\tHEAD"
    guard let ref = lines.first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }),
      let object = lines.first(where: { !$0.hasPrefix("ref: ") && $0.hasSuffix(suffix) })
    else {
      throw GitWorkspaceError.remoteDefaultBranchUnavailable(directory)
    }
    let branch = String(ref.dropFirst(prefix.count).dropLast(suffix.count))
    let commit = String(object.dropLast(suffix.count))
    guard commit.count == 40 || commit.count == 64, commit.allSatisfy(\.isHexDigit) else {
      throw GitWorkspaceError.remoteDefaultBranchUnavailable(directory)
    }
    _ = try runner.runData(["check-ref-format", "refs/heads/\(branch)"], in: directory)
    return (branch, commit)
  }

  private func symbolicReference(
    _ ref: String, in directory: URL, using runner: GitCommandRunner
  ) throws -> String? {
    do {
      return try runner.run(["symbolic-ref", "--quiet", ref], in: directory)
    } catch let error as GitCommandError where error.terminationStatus == 1 {
      return nil
    }
  }

  private func object(
    at ref: String, in directory: URL, using runner: GitCommandRunner
  ) throws -> String? {
    do {
      return try runner.run(["rev-parse", "--verify", "--quiet", ref], in: directory)
    } catch let error as GitCommandError where error.terminationStatus == 1 {
      return nil
    }
  }

  public func diskUsage(
    of snapshot: RepositorySnapshot,
    excludingWorktreePaths: Set<URL> = []
  ) -> AsyncThrowingStream<DiskUsageUpdate, Error> {
    AsyncThrowingStream { continuation in
      let task = Task.detached {
        do {
          let measurer = DiskUsageMeasurer()
          for worktree in snapshot.worktrees
          where !worktree.isPrunable && !excludingWorktreePaths.contains(worktree.path) {
            try Task.checkCancellation()
            let allocatedBytes = try measurer.allocatedSize(
              of: worktree.path,
              excludingImmediateGitEntry: true
            )
            continuation.yield(
              .worktree(path: worktree.path, allocatedBytes: allocatedBytes)
            )
          }
          let sharedGitAllocatedBytes = try measurer.allocatedSize(
            of: snapshot.repository.commonGitDirectoryURL
          )
          continuation.yield(.sharedGit(allocatedBytes: sharedGitAllocatedBytes))
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  public func remove(
    _ worktree: GitWorktree,
    from repository: GitRepository,
    policy: WorktreeRemovalPolicy = .allowUnmerged
  ) async throws {
    if worktree.isPrunable {
      try await removeRegistration(worktree, from: repository)
      return
    }

    let runner = GitCommandRunner()
    let output = try runner.runData(
      ["worktree", "list", "--porcelain", "-z", "--expire", "now"],
      in: repository.workingTreeURL
    )
    let worktrees = try parseWorktrees(
      output,
      repository: repository,
      cleanupTarget: try cleanupTarget(in: repository, using: runner),
      worktreeID: worktree.id
    )
    guard let currentWorktree = worktrees.first else {
      throw GitWorkspaceError.worktreeNotRegistered(worktree.path)
    }
    switch (currentWorktree.cleanupRecommendation, policy) {
    case (.cleanable, _), (.needsReview(reason: .notMerged), .allowUnmerged):
      break
    default:
      throw GitWorkspaceError.worktreeNotCleanable(
        currentWorktree.path,
        currentWorktree.cleanupRecommendation
      )
    }

    _ = try GitCommandRunner().runData(
      ["worktree", "remove"]
        + (currentWorktree.status?.isClean == false ? ["--force"] : [])
        + [currentWorktree.path.path],
      in: repository.workingTreeURL
    )
  }

  public func removeRegistration(
    _ worktree: GitWorktree,
    from repository: GitRepository
  ) async throws {
    let output = try GitCommandRunner().runData(
      ["worktree", "list", "--porcelain", "-z", "--expire", "now"],
      in: repository.workingTreeURL
    )
    let registrations = try parseWorktrees(
      output,
      repository: repository,
      cleanupTarget: nil,
      worktreeID: worktree.id,
      includeStatus: false
    )
    guard let currentWorktree = registrations.first else {
      throw GitWorkspaceError.worktreeNotRegistered(worktree.path)
    }
    guard currentWorktree.canCleanUpRegistration else {
      throw GitWorkspaceError.worktreeRegistrationNotPrunable(currentWorktree.path)
    }

    if FileManager.default.fileExists(atPath: currentWorktree.path.path) {
      try removeBrokenRegistration(currentWorktree, from: repository)
    } else {
      _ = try GitCommandRunner().runData(
        ["worktree", "remove", currentWorktree.path.path],
        in: repository.workingTreeURL
      )
    }
  }

  private func removeBrokenRegistration(
    _ worktree: GitWorktree,
    from repository: GitRepository
  ) throws {
    let fileManager = FileManager.default
    let gitFile = worktree.path.appending(path: ".git")
    let registrationsDirectory = repository.commonGitDirectoryURL.appending(path: "worktrees")
    let registrations = try fileManager.contentsOfDirectory(
      at: registrationsDirectory,
      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
    )
    let matches = try registrations.filter { registration in
      let values = try registration.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isDirectory == true, values.isSymbolicLink != true,
        var gitPath = try? String(
          contentsOf: registration.appending(path: "gitdir"), encoding: .utf8)
      else { return false }
      if gitPath.hasSuffix("\n") { gitPath.removeLast() }
      let registeredGitFile = URL(fileURLWithPath: gitPath, relativeTo: registration)
      return canonicalURL(registeredGitFile.deletingLastPathComponent()) == worktree.path
    }
    guard matches.count == 1, let registration = matches.first,
      !fileManager.fileExists(atPath: registration.appending(path: "locked").path),
      !fileManager.fileExists(atPath: gitFile.path)
    else {
      throw GitWorkspaceError.worktreeRegistrationNotPrunable(worktree.path)
    }

    // Git's prune command has no per-record selector. Remove only the matched
    // administrative directory, leaving the surviving working directory intact.
    try fileManager.removeItem(at: registration)
  }

  public func prune(
    _ worktree: GitWorktree,
    from repository: GitRepository
  ) async throws -> RepositorySnapshot {
    let currentSnapshot = try await snapshot(of: repository)
    guard let currentWorktree = currentSnapshot.worktrees.first(where: { $0.id == worktree.id })
    else {
      throw GitWorkspaceError.worktreeNotRegistered(worktree.path)
    }
    guard currentWorktree.isPrunable, !currentWorktree.isLocked else {
      throw GitWorkspaceError.worktreeRegistrationNotPrunable(currentWorktree.path)
    }

    _ = try GitCommandRunner().runData(
      ["worktree", "prune", "--expire", "now"],
      in: repository.workingTreeURL
    )
    return try await snapshot(of: repository)
  }

  private func discoverRepositories(
    in baseDirectory: URL,
    yield: (GitRepository) -> Void
  ) throws {
    let values = try baseDirectory.resourceValues(forKeys: [.isDirectoryKey])
    guard values.isDirectory == true else {
      throw GitWorkspaceError.notDirectory(baseDirectory)
    }

    var scanError: Error?
    guard
      let enumerator = FileManager.default.enumerator(
        at: baseDirectory,
        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
        errorHandler: { _, error in
          scanError = error
          return false
        }
      )
    else {
      throw GitWorkspaceError.cannotEnumerate(baseDirectory)
    }

    var discoveredCommonDirectories: Set<URL> = []
    while let entry = enumerator.nextObject() as? URL {
      try Task.checkCancellation()
      let resourceValues = try entry.resourceValues(
        forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
      )

      if resourceValues.isSymbolicLink == true {
        enumerator.skipDescendants()
        continue
      }

      if resourceValues.isDirectory == true,
        Self.skippedDirectoryNames.contains(entry.lastPathComponent)
      {
        enumerator.skipDescendants()
        continue
      }

      guard entry.lastPathComponent == ".git" else { continue }
      let repository = try repository(at: entry.deletingLastPathComponent())
      if discoveredCommonDirectories.insert(repository.commonGitDirectoryURL).inserted {
        yield(repository)
      }

      if resourceValues.isDirectory == true {
        enumerator.skipDescendants()
      }
    }

    if let scanError {
      throw scanError
    }
  }

  private static let skippedDirectoryNames: Set<String> = [
    ".build",
    ".cache",
    ".gradle",
    ".m2",
    ".next",
    ".nuxt",
    ".pnpm-store",
    ".pytest_cache",
    ".repo",
    ".swiftpm",
    ".terraform",
    ".tox",
    ".venv",
    ".yarn",
    "Carthage",
    "DerivedData",
    "Pods",
    "__pycache__",
    "build",
    "dist",
    "node_modules",
    "target",
    "venv",
    "vendor",
  ]

  private func repository(at candidate: URL) throws -> GitRepository {
    let runner = GitCommandRunner()
    let worktreeList = try runner.runData(
      ["worktree", "list", "--porcelain", "-z", "--expire", "now"],
      in: candidate
    )
    let fields = String(decoding: worktreeList, as: UTF8.self)
      .split(separator: "\0", omittingEmptySubsequences: true)
    guard let firstField = fields.first,
      firstField.hasPrefix("worktree ")
    else {
      throw GitWorkspaceError.invalidWorktreeList(candidate)
    }

    let workingTree = firstField.dropFirst("worktree ".count)
    let commonGitDirectory = try runner.run(
      ["rev-parse", "--path-format=absolute", "--git-common-dir"],
      in: candidate
    )
    let worktreeCount = fields.count { $0.hasPrefix("worktree ") }

    return GitRepository(
      workingTreeURL: canonicalURL(URL(filePath: String(workingTree))),
      commonGitDirectoryURL: canonicalURL(URL(filePath: commonGitDirectory)),
      linkedWorktreeCount: max(0, worktreeCount - 1)
    )
  }

  private func commitDates(in worktreeList: Data, repository: GitRepository) -> [String: Date] {
    let heads = Set(
      String(decoding: worktreeList, as: UTF8.self).components(separatedBy: "\0")
        .filter { $0.hasPrefix("HEAD ") }
        .map { String($0.dropFirst("HEAD ".count)) }
    ).sorted()
    var dates: [String: Date] = [:]
    for start in stride(from: 0, to: heads.count, by: 128) {
      let batch = Array(heads[start..<min(start + 128, heads.count)])
      guard
        let output = try? GitCommandRunner().run(
          ["log", "--no-walk=unsorted", "--ignore-missing", "--format=%H %ct"] + batch,
          in: repository.workingTreeURL
        )
      else { continue }
      for line in output.split(separator: "\n") {
        let fields = line.split(separator: " ")
        guard fields.count == 2, let timestamp = Int64(fields[1]) else { continue }
        dates[String(fields[0])] = Date(timeIntervalSince1970: TimeInterval(timestamp))
      }
    }
    return dates
  }

  private func parseWorktrees(
    _ data: Data,
    repository: GitRepository,
    cleanupTarget: CleanupTarget?,
    worktreeID: GitWorktree.ID? = nil,
    includeStatus: Bool = true,
    commitDates: [String: Date] = [:],
    inspectChanges: Bool = true
  ) throws -> [GitWorktree] {
    var inspection =
      inspectChanges
      ? cleanupTarget.map {
        GitChangeInspection(
          target: $0, directory: repository.workingTreeURL,
          cache: worktreeID == nil ? squashMatches : nil)
      } : nil
    let includeComparisonDetails = inspectChanges && worktreeID == nil && includeStatus
    let fields = String(decoding: data, as: UTF8.self)
      .components(separatedBy: "\0")
    var worktrees: [GitWorktree] = []
    var isFirstWorktree = true
    var path: String?
    var head: String?
    var branch: String?
    var isDetached = false
    var isLocked = false
    var lockReason: String?
    var isPrunable = false
    var prunableReason: String?

    for field in fields {
      if field.isEmpty {
        if let path, let head {
          let worktreeURL = canonicalURL(URL(filePath: path))
          let isMain = isFirstWorktree
          isFirstWorktree = false
          if worktreeID == nil || worktreeURL == worktreeID {
            try Task.checkCancellation()
            let pathExists = FileManager.default.fileExists(atPath: worktreeURL.path)
            let gitFileExists = FileManager.default.fileExists(
              atPath: worktreeURL.appending(path: ".git").path
            )
            isPrunable = isPrunable || !pathExists || !gitFileExists
            let status: WorktreeStatus?
            if isPrunable || !includeStatus {
              status = nil
            } else {
              let statusOutput = try GitCommandRunner().runData(
                ["--no-optional-locks", "status", "--porcelain=v2", "--branch", "-z"],
                in: worktreeURL
              )
              status = parseStatus(statusOutput)
            }
            let localChanges =
              !isMain && !isPrunable && !isLocked && status?.isClean == false
              ? inspection?.compareLocalChanges(in: worktreeURL) : nil
            let eligible =
              !isMain && !isPrunable && !isLocked
              && (status?.isClean == true || localChanges?.isFullySavedOnTarget == true)
            var mergeEvidence: WorktreeMergeEvidence?
            if let cleanupTarget, !isPrunable, eligible || includeComparisonDetails {
              do {
                _ = try GitCommandRunner().runData(
                  ["merge-base", "--is-ancestor", head, cleanupTarget.commit],
                  in: repository.workingTreeURL
                )
                mergeEvidence = .ancestor(target: cleanupTarget.name)
              } catch let error as GitCommandError where error.terminationStatus == 1 {
                if let commit = inspection?.squashMatch(for: head) {
                  mergeEvidence = .matchingChanges(target: cleanupTarget.name, commit: commit)
                }
              } catch  where !eligible {
                // An unavailable commit can still have useful worktree status.
              }
            }
            worktrees.append(
              GitWorktree(
                path: worktreeURL,
                head: head,
                branch: branch,
                isDetached: isDetached,
                isMain: isMain,
                isLocked: isLocked,
                lockReason: lockReason,
                isPrunable: isPrunable,
                prunableReason: prunableReason,
                status: status,
                cleanupRecommendation: try cleanupRecommendation(
                  head: head,
                  isMain: isMain,
                  branch: branch,
                  isLocked: isLocked,
                  lockReason: lockReason,
                  isPrunable: isPrunable,
                  prunableReason: prunableReason,
                  status: status,
                  localChanges: localChanges,
                  target: cleanupTarget?.name,
                  mergeEvidence: mergeEvidence,
                  repository: repository
                ),
                commitDate: commitDates[head],
                mergeEvidence: mergeEvidence,
                localChanges: localChanges
              )
            )
          }
        }
        path = nil
        head = nil
        branch = nil
        isDetached = false
        isLocked = false
        lockReason = nil
        isPrunable = false
        prunableReason = nil
      } else if field.hasPrefix("worktree ") {
        path = String(field.dropFirst("worktree ".count))
      } else if field.hasPrefix("HEAD ") {
        head = String(field.dropFirst("HEAD ".count))
      } else if field.hasPrefix("branch refs/heads/") {
        branch = String(field.dropFirst("branch refs/heads/".count))
      } else if field == "detached" {
        isDetached = true
      } else if field == "locked" {
        isLocked = true
      } else if field.hasPrefix("locked ") {
        isLocked = true
        lockReason = String(field.dropFirst("locked ".count))
      } else if field == "prunable" {
        isPrunable = true
      } else if field.hasPrefix("prunable ") {
        isPrunable = true
        prunableReason = String(field.dropFirst("prunable ".count))
      }
    }

    guard !isFirstWorktree else {
      throw GitWorkspaceError.invalidWorktreeList(repository.workingTreeURL)
    }
    return worktrees
  }

  private func cleanupTarget(
    in repository: GitRepository,
    using runner: GitCommandRunner
  ) throws -> CleanupTarget? {
    do {
      let targetRef = try runner.run(
        ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"],
        in: repository.workingTreeURL
      )
      guard targetRef.hasPrefix("refs/remotes/origin/"),
        targetRef != "refs/remotes/origin/HEAD"
      else { return nil }
      let commit = try runner.run(
        ["rev-parse", "--verify", "--quiet", "\(targetRef)^{commit}"],
        in: repository.workingTreeURL
      )
      return CleanupTarget(name: String(targetRef.dropFirst("refs/remotes/".count)), commit: commit)
    } catch let error as GitCommandError where error.terminationStatus == 1 {
      return nil
    }
  }

  private func cleanupRecommendation(
    head: String,
    isMain: Bool,
    branch: String?,
    isLocked: Bool,
    lockReason: String?,
    isPrunable: Bool,
    prunableReason: String?,
    status: WorktreeStatus?,
    localChanges: LocalChangesComparison?,
    target: String?,
    mergeEvidence: WorktreeMergeEvidence?,
    repository: GitRepository
  ) throws -> CleanupRecommendation {
    if isMain {
      return .protectedMainWorktree
    }

    var blockers: [CleanupBlocker] = []
    if isPrunable {
      blockers.append(.missing(reason: prunableReason))
    }
    if isLocked {
      blockers.append(.locked(reason: lockReason))
    }
    if let status, !status.isClean, localChanges?.isFullySavedOnTarget != true {
      blockers.append(.uncommittedChanges)
    }
    if !blockers.isEmpty {
      return .blocked(reasons: blockers)
    }

    guard let target else {
      return .needsReview(reason: .cleanupTargetUnavailable)
    }

    if case .ancestor = mergeEvidence {
      return .cleanable(target: target)
    }
    let preservingBranch: String
    if let branch {
      preservingBranch = branch
    } else {
      preservingBranch = try GitCommandRunner().run(
        [
          "for-each-ref", "--contains=\(head)", "--format=%(refname:lstrip=2)",
          "--sort=refname", "--count=1", "refs/heads/",
        ],
        in: repository.workingTreeURL
      )
    }
    if case .matchingChanges = mergeEvidence {
      guard !preservingBranch.isEmpty else {
        return .needsReview(reason: .detachedHeadWithoutPreservingBranch(target: target))
      }
      return .cleanable(target: target)
    }
    if preservingBranch.isEmpty {
      return .needsReview(reason: .detachedHeadNotMerged(target: target))
    }
    return .needsReview(reason: .notMerged(target: target, preservingBranch: preservingBranch))
  }

  private func parseStatus(_ data: Data) -> WorktreeStatus {
    var stagedFileCount = 0
    var modifiedFileCount = 0
    var untrackedFileCount = 0
    var conflictedFileCount = 0

    for field in String(decoding: data, as: UTF8.self)
      .components(separatedBy: "\0")
    {
      if field.hasPrefix("? ") {
        untrackedFileCount += 1
      } else if field.hasPrefix("u ") {
        conflictedFileCount += 1
      } else if field.hasPrefix("1 ") || field.hasPrefix("2 ") {
        let parts = field.split(separator: " ", maxSplits: 2)
        guard parts.count > 1 else { continue }
        let state = Array(parts[1].utf8)
        guard state.count == 2 else { continue }
        if state[0] != Character(".").asciiValue {
          stagedFileCount += 1
        }
        if state[1] != Character(".").asciiValue {
          modifiedFileCount += 1
        }
      }
    }

    return WorktreeStatus(
      stagedFileCount: stagedFileCount,
      modifiedFileCount: modifiedFileCount,
      untrackedFileCount: untrackedFileCount,
      conflictedFileCount: conflictedFileCount
    )
  }
}

public enum GitWorkspaceError: Error, Equatable {
  case notDirectory(URL)
  case cannotEnumerate(URL)
  case invalidWorktreeList(URL)
  case cannotMeasureDiskUsage(URL)
  case worktreeNotRegistered(URL)
  case worktreeNotCleanable(URL, CleanupRecommendation)
  case worktreeRegistrationNotPrunable(URL)
  case remoteDefaultBranchUnavailable(URL)
  case remoteDefaultBranchChanged(URL)
  case invalidRemoteTrackingReference(String)
  case remoteSynchronizationTimedOut(URL)
}

extension GitWorkspaceError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .notDirectory(let url):
      CoreL10n.format("error.not_directory", url.path)
    case .cannotEnumerate(let url):
      CoreL10n.format("error.cannot_enumerate", url.path)
    case .invalidWorktreeList(let url):
      CoreL10n.format("error.invalid_worktree_list", url.path)
    case .cannotMeasureDiskUsage(let url):
      CoreL10n.format("error.cannot_measure_disk_usage", url.path)
    case .worktreeNotRegistered(let url):
      CoreL10n.format("error.worktree_not_registered", url.path)
    case .worktreeNotCleanable(let url, _):
      CoreL10n.format("error.worktree_not_cleanable", url.path)
    case .worktreeRegistrationNotPrunable(let url):
      CoreL10n.format("error.worktree_registration_not_prunable", url.path)
    case .remoteDefaultBranchUnavailable(let url):
      CoreL10n.format("error.remote_default_branch_unavailable", url.path)
    case .remoteDefaultBranchChanged(let url):
      CoreL10n.format("error.remote_default_branch_changed", url.path)
    case .invalidRemoteTrackingReference(let ref):
      CoreL10n.format("error.invalid_remote_tracking_reference", ref)
    case .remoteSynchronizationTimedOut(let url):
      CoreL10n.format("error.remote_synchronization_timed_out", url.path)
    }
  }
}

struct GitCommandRunner {
  func runNetwork(_ arguments: [String], in directory: URL) async throws -> String {
    String(decoding: try await execute(arguments, in: directory), as: UTF8.self)
  }

  func readData(
    _ arguments: [String], in directory: URL, acceptedExitCodes: Set<Int32> = [0]
  ) async throws -> Data {
    try await execute(
      arguments, in: directory, maximumOutputBytes: 8_000_000,
      acceptedExitCodes: acceptedExitCodes)
  }

  private func execute(
    _ arguments: [String], in directory: URL, maximumOutputBytes: Int? = nil,
    acceptedExitCodes: Set<Int32> = [0]
  ) async throws -> Data {
    let command = AsyncGitCommand(
      arguments: arguments, directory: directory,
      maximumOutputBytes: maximumOutputBytes, acceptedExitCodes: acceptedExitCodes)
    return try await withTaskCancellationHandler {
      try await Task.detached { try command.run() }.value
    } onCancel: {
      command.cancel()
    }
  }

  func run(_ arguments: [String], in directory: URL) throws -> String {
    let output = try runData(arguments, in: directory)
    return String(decoding: output, as: UTF8.self)
      .trimmingCharacters(in: .newlines)
  }

  func runData(
    _ arguments: [String], in directory: URL, deadline: DispatchTime? = nil
  ) throws -> Data {
    if let deadline, DispatchTime.now() >= deadline {
      throw CocoaError(.userCancelled)
    }
    let process = Process()
    let didExit = DispatchSemaphore(value: 0)
    let outputPipe = Pipe()
    let errorPipe = Pipe()

    process.executableURL = URL(filePath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardOutput = outputPipe
    process.standardError = errorPipe
    process.terminationHandler = { _ in didExit.signal() }
    if deadline != nil {
      process.environment = ProcessInfo.processInfo.environment.merging([
        "GIT_NO_LAZY_FETCH": "1"
      ]) { _, value in value }
    }

    try process.run()
    let timer = deadline.map { deadline in
      let timer = DispatchSource.makeTimerSource()
      timer.schedule(deadline: deadline)
      timer.setEventHandler {
        if process.isRunning { process.terminate() }
      }
      timer.resume()
      return timer
    }
    defer { timer?.cancel() }
    let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
    let error = errorPipe.fileHandleForReading.readDataToEndOfFile()
    didExit.wait()

    guard process.terminationStatus == 0 else {
      throw GitCommandError(
        arguments: arguments,
        directory: directory,
        terminationStatus: process.terminationStatus,
        standardError: String(decoding: error, as: UTF8.self)
      )
    }

    return output
  }
}

struct GitCommandError: LocalizedError {
  let arguments: [String]
  let directory: URL
  let terminationStatus: Int32
  let standardError: String

  var errorDescription: String? {
    let command = (["git"] + arguments).joined(separator: " ")
    let details = standardError.trimmingCharacters(in: .whitespacesAndNewlines)
    return CoreL10n.format(
      "error.git_command_failed",
      command,
      directory.path,
      terminationStatus,
      details
    )
  }
}

private final class AsyncGitCommand: @unchecked Sendable {
  private let arguments: [String]
  private let directory: URL
  private let process = Process()
  private let lock = NSLock()
  private var cancelled = false
  private var timedOut = false
  private var tooLarge = false
  private let maximumOutputBytes: Int?
  private let acceptedExitCodes: Set<Int32>

  init(arguments: [String], directory: URL, maximumOutputBytes: Int?, acceptedExitCodes: Set<Int32>)
  {
    self.arguments = arguments
    self.directory = directory
    self.maximumOutputBytes = maximumOutputBytes
    self.acceptedExitCodes = acceptedExitCodes
  }

  func run() throws -> Data {
    let fileManager = FileManager.default
    let temporaryDirectory = fileManager.temporaryDirectory.appending(path: UUID().uuidString)
    try fileManager.createDirectory(
      at: temporaryDirectory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700]
    )
    defer { try? fileManager.removeItem(at: temporaryDirectory) }
    let outputURL = temporaryDirectory.appending(path: "stdout")
    let errorURL = temporaryDirectory.appending(path: "stderr")
    for url in [outputURL, errorURL] {
      guard
        fileManager.createFile(
          atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]
        )
      else { throw CocoaError(.fileWriteUnknown) }
    }
    let output = try FileHandle(forWritingTo: outputURL)
    defer { try? output.close() }
    let error = try FileHandle(forWritingTo: errorURL)
    defer { try? error.close() }

    process.executableURL = URL(filePath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = error
    process.environment = ProcessInfo.processInfo.environment.merging([
      "GIT_TERMINAL_PROMPT": "0",
      "SSH_ASKPASS_REQUIRE": "never",
    ]) { _, value in value }

    try lock.withLock {
      if cancelled { throw CancellationError() }
      try process.run()
    }
    let timer = DispatchSource.makeTimerSource()
    let deadline = DispatchTime.now() + .seconds(maximumOutputBytes == nil ? 120 : 30)
    timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      if DispatchTime.now() >= deadline { self.stop(timedOut: true) }
      if let limit = self.maximumOutputBytes,
        let size = try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit
      {
        self.lock.withLock {
          self.tooLarge = true
          if self.process.isRunning { self.process.terminate() }
        }
      }
    }
    timer.resume()
    defer { timer.cancel() }
    process.waitUntilExit()

    let state = lock.withLock { (cancelled: cancelled, timedOut: timedOut, tooLarge: tooLarge) }
    if state.cancelled { throw CancellationError() }
    if state.tooLarge { throw WorktreeDiffError.tooLarge }
    if state.timedOut {
      if maximumOutputBytes != nil { throw WorktreeDiffError.timedOut }
      throw GitWorkspaceError.remoteSynchronizationTimedOut(directory)
    }
    guard acceptedExitCodes.contains(process.terminationStatus) else {
      throw GitCommandError(
        arguments: arguments,
        directory: directory,
        terminationStatus: process.terminationStatus,
        standardError: String(decoding: try Data(contentsOf: errorURL), as: UTF8.self)
      )
    }
    if let limit = maximumOutputBytes,
      (try outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > limit
    {
      throw WorktreeDiffError.tooLarge
    }
    return try Data(contentsOf: outputURL)
  }

  func cancel() {
    stop(timedOut: false)
  }

  private func stop(timedOut: Bool) {
    lock.withLock {
      if timedOut {
        guard process.isRunning else { return }
        self.timedOut = true
      } else {
        cancelled = true
      }
      if process.isRunning { process.terminate() }
    }
  }
}

private struct DiskUsageMeasurer {
  private let resourceKeys: Set<URLResourceKey> = [
    .fileAllocatedSizeKey,
    .fileSizeKey,
    .isDirectoryKey,
    .isRegularFileKey,
    .isSymbolicLinkKey,
    .totalFileAllocatedSizeKey,
  ]

  func allocatedSize(
    of directory: URL,
    excludingImmediateGitEntry: Bool = false
  ) throws -> Int64 {
    var scanError: Error?
    guard
      let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: Array(resourceKeys),
        errorHandler: { _, error in
          scanError = error
          return false
        }
      )
    else {
      throw GitWorkspaceError.cannotMeasureDiskUsage(directory)
    }

    let excludedGitPath =
      excludingImmediateGitEntry
      ? directory.appending(path: ".git").standardizedFileURL.path : nil
    var total: Int64 = 0

    while let entry = enumerator.nextObject() as? URL {
      try Task.checkCancellation()
      let values = try entry.resourceValues(forKeys: resourceKeys)

      if entry.standardizedFileURL.path == excludedGitPath {
        if values.isDirectory == true {
          enumerator.skipDescendants()
        }
        continue
      }
      if values.isSymbolicLink == true {
        enumerator.skipDescendants()
        continue
      }
      guard values.isRegularFile == true else { continue }

      let allocatedBytes =
        values.totalFileAllocatedSize
        ?? values.fileAllocatedSize
        ?? values.fileSize
        ?? 0
      total += Int64(allocatedBytes)
    }

    if let scanError {
      throw scanError
    }
    return total
  }
}

private func canonicalURL(_ url: URL) -> URL {
  let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
  return URL(filePath: resolved.path, directoryHint: .isDirectory)
}
