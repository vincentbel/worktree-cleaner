import Foundation

public struct RepositorySnapshot: Equatable, Sendable {
  public let repository: GitRepository
  public let worktrees: [GitWorktree]
}

public enum DiskUsageUpdate: Equatable, Sendable {
  case worktree(path: URL, allocatedBytes: Int64)
  case sharedGit(allocatedBytes: Int64)
}

public struct GitWorktree: Identifiable, Equatable, Sendable {
  public var id: URL { path }

  public var canCleanUpRegistration: Bool {
    isPrunable && !isMain && !isLocked
  }

  public let path: URL
  public let head: String
  public let commitDate: Date?
  public let branch: String?
  public let isDetached: Bool
  public let isMain: Bool
  public let isLocked: Bool
  public let lockReason: String?
  public let isPrunable: Bool
  public let prunableReason: String?
  public let status: WorktreeStatus?
  public let cleanupRecommendation: CleanupRecommendation
  public let mergeEvidence: WorktreeMergeEvidence?
  public let localChanges: LocalChangesComparison?

  init(
    path: URL,
    head: String,
    branch: String?,
    isDetached: Bool,
    isMain: Bool,
    isLocked: Bool,
    lockReason: String?,
    isPrunable: Bool,
    prunableReason: String?,
    status: WorktreeStatus?,
    cleanupRecommendation: CleanupRecommendation,
    commitDate: Date? = nil,
    mergeEvidence: WorktreeMergeEvidence? = nil,
    localChanges: LocalChangesComparison? = nil
  ) {
    self.path = path
    self.head = head
    self.commitDate = commitDate
    self.branch = branch
    self.isDetached = isDetached
    self.isMain = isMain
    self.isLocked = isLocked
    self.lockReason = lockReason
    self.isPrunable = isPrunable
    self.prunableReason = prunableReason
    self.status = status
    self.cleanupRecommendation = cleanupRecommendation
    self.mergeEvidence = mergeEvidence
    self.localChanges = localChanges
  }
}

public enum WorktreeMergeEvidence: Equatable, Sendable {
  case ancestor(target: String)
  case matchingChanges(target: String, commit: String)

  public var target: String {
    switch self {
    case .ancestor(let target), .matchingChanges(let target, _): target
    }
  }
}

public struct LocalChangesComparison: Equatable, Sendable {
  public let target: String
  public internal(set) var matchingFileCount = 0
  public internal(set) var differingFileCount = 0
  public internal(set) var unverifiedFileCount = 0

  public var isFullySavedOnTarget: Bool {
    matchingFileCount > 0 && differingFileCount == 0 && unverifiedFileCount == 0
  }
}

public enum CleanupRecommendation: Equatable, Sendable {
  case protectedMainWorktree
  case blocked(reasons: [CleanupBlocker])
  case needsReview(reason: CleanupReviewReason)
  case cleanable(target: String)
}

public enum CleanupBlocker: Equatable, Sendable {
  case locked(reason: String?)
  case missing(reason: String?)
  case uncommittedChanges
}

public enum CleanupReviewReason: Equatable, Sendable {
  case cleanupTargetUnavailable
  case notMerged(target: String, preservingBranch: String)
  case detachedHeadNotMerged(target: String)
  case detachedHeadWithoutPreservingBranch(target: String)
}

public struct WorktreeStatus: Equatable, Sendable {
  public var isClean: Bool {
    stagedFileCount == 0
      && modifiedFileCount == 0
      && untrackedFileCount == 0
      && conflictedFileCount == 0
  }

  public let stagedFileCount: Int
  public let modifiedFileCount: Int
  public let untrackedFileCount: Int
  public let conflictedFileCount: Int

  init(
    stagedFileCount: Int,
    modifiedFileCount: Int,
    untrackedFileCount: Int,
    conflictedFileCount: Int
  ) {
    self.stagedFileCount = stagedFileCount
    self.modifiedFileCount = modifiedFileCount
    self.untrackedFileCount = untrackedFileCount
    self.conflictedFileCount = conflictedFileCount
  }
}
