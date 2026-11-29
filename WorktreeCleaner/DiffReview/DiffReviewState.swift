import Foundation
import Observation
import WorktreeCore

enum DiffReviewMode: String, CaseIterable {
  case comparison, workspace

  var title: String { L10n.string("diff.mode.\(rawValue)") }
  var scopes: [WorktreeDiffScope] {
    self == .comparison ? [.ahead, .behind, .all] : [.uncommitted]
  }
}

struct DiffFileSelection: Hashable {
  let scope: WorktreeDiffScope
  let file: WorktreeFileChange
  var version: WorktreeDiffVersion? = nil
  var id: String { scope.rawValue + ":" + file.path }
  var patchID: String { id + ":" + (version?.rawValue ?? "") }
}

extension WorktreeDiffScope {
  var title: String { L10n.string("diff.scope.\(rawValue)") }
}

@Observable @MainActor
final class DiffReviewState {
  let worktree: GitWorktree
  var mode: DiffReviewMode
  private(set) var comparison: WorktreeComparison?
  private(set) var isLoading = false
  private(set) var error: String?
  private(set) var patch: WorktreeFilePatch?
  private(set) var isLoadingPatch = false
  private(set) var patchError: String?
  var contextError: String?
  var selections: [DiffReviewMode: DiffFileSelection] = [:]
  private var selectedVersions: [String: WorktreeDiffVersion] = [:]
  private var uncommittedByPath: [String: WorktreeUncommittedFile] = [:]
  var expandedIDs: [DiffReviewMode: Set<String>] = [:]
  var showAllContext = false
  var splitDiff = false
  var wrapLines = true
  var refreshID = UUID()
  var pendingDiscard: WorktreeDiscardPlan?
  var discardError: String?
  private(set) var isPreparingDiscard = false
  private(set) var isDiscarding = false
  private(set) var discardSelection: DiffFileSelection?
  @ObservationIgnored var reviewOrder: [DiffFileSelection] = []
  var isBusy: Bool { isLoading || isPreparingDiscard || isDiscarding }
  private(set) var revision = UUID()
  var patchKey: String { (selection?.patchID ?? "") + revision.uuidString }
  private let workspace = GitWorkspace()
  private var loadID = UUID()
  private var patchLoadID = UUID()
  private var patchCache: [String: WorktreeFilePatch] = [:]
  private var cacheOrder: [String] = []

  init(worktree: GitWorktree, mode: DiffReviewMode) {
    self.worktree = worktree
    self.mode = mode
  }

  var selection: DiffFileSelection? { selections[mode].map(resolvedSelection) }
  var fileVersions: WorktreeUncommittedFile? {
    guard let selection, selection.scope == .uncommitted else { return nil }
    return uncommittedByPath[selection.file.path]
  }
  var displayedFile: WorktreeFileChange? {
    guard let selection else { return nil }
    return fileVersions?.change(for: selection.version ?? .current) ?? selection.file
  }
  var alternateDiscardVersion: WorktreeDiffVersion? {
    guard let selection = discardSelection, selection.scope == .uncommitted,
      let versions = uncommittedByPath[selection.file.path],
      versions.availableVersions.count > 1
    else { return nil }
    return versions.availableVersions.first { $0 != selection.version }
  }
  var groups: [WorktreeDiffGroup] {
    mode.scopes.compactMap { scope in comparison?.groups.first { $0.scope == scope } }
  }
  private(set) var uncommittedPaths: Set<String> = []

  static let fileTreeLimit = 2_000
  var isFileTreeLimited: Bool { groups.contains { $0.files.count > Self.fileTreeLimit } }

  func load() async {
    let id = UUID()
    loadID = id
    isLoading = true
    error = nil
    defer { if loadID == id { isLoading = false } }
    do {
      let result = try await workspace.comparison(of: worktree)
      try Task.checkCancellation()
      guard loadID == id else { return }
      comparison = result
      uncommittedByPath = Dictionary(
        uniqueKeysWithValues: result.uncommittedFiles.map { ($0.id, $0) })
      uncommittedPaths = Set(
        result.uncommittedFiles.flatMap { file in
          [file.currentFile, file.stagedVersion].compactMap { $0 }
            .flatMap { [$0.path, $0.previousPath].compactMap { $0 } }
        })
      selectedVersions = selectedVersions.filter { path, version in
        uncommittedByPath[path]?.availableVersions.contains(version) == true
      }
      revision = UUID()
      patchCache = [:]
      cacheOrder = []
      for mode in DiffReviewMode.allCases {
        if let old = selections[mode],
          let file = result.groups.first(where: { $0.scope == old.scope })?.files.prefix(
            Self.fileTreeLimit
          )
          .first(where: { $0.path == old.file.path })
        {
          selections[mode] = DiffFileSelection(scope: old.scope, file: file)
          continue
        }
        let scope: WorktreeDiffScope = mode == .comparison ? .ahead : .uncommitted
        let group =
          result.groups.first { $0.scope == scope && !$0.files.isEmpty }
          ?? result.groups.first { mode.scopes.contains($0.scope) && !$0.files.isEmpty }
        selections[mode] = group?.files.first.map {
          DiffFileSelection(scope: group!.scope, file: $0)
        }
      }
      showAllContext = false
    } catch is CancellationError {
    } catch { if loadID == id { self.error = error.localizedDescription } }
  }

  func select(_ selection: DiffFileSelection) {
    guard selections[mode] != selection else { return }
    selections[mode] = selection
    showAllContext = false
  }

  private func resolvedSelection(_ selection: DiffFileSelection) -> DiffFileSelection {
    guard selection.scope == .uncommitted,
      let versions = uncommittedByPath[selection.file.path]
    else { return selection }
    var result = selection
    result.version = selectedVersions[selection.file.path] ?? versions.defaultVersion
    return result
  }

  func selectVersion(_ version: WorktreeDiffVersion) {
    guard let selection, let versions = fileVersions,
      versions.availableVersions.contains(version), selection.version != version
    else { return }
    selectedVersions[selection.file.path] = version
    showAllContext = false
    patch = nil
    isLoadingPatch = true
  }

  func loadPatch() async {
    patch = nil
    patchError = nil
    contextError = nil
    let id = UUID()
    patchLoadID = id
    guard let comparison, let selection else {
      isLoadingPatch = false
      return
    }
    let key = selection.patchID
    if let cached = patchCache[key] {
      patch = cached
      isLoadingPatch = false
      return
    }
    isLoadingPatch = true
    defer { if patchLoadID == id { isLoadingPatch = false } }
    do {
      let result = try await workspace.patch(
        for: selection.file, scope: selection.scope, in: comparison, version: selection.version)
      try Task.checkCancellation()
      guard patchLoadID == id else { return }
      patch = result
      patchCache[key] = result
      cacheOrder.append(key)
      if cacheOrder.count > 8 { patchCache.removeValue(forKey: cacheOrder.removeFirst()) }
    } catch is CancellationError {
    } catch { if patchLoadID == id { patchError = error.localizedDescription } }
  }

  func contents(for selection: DiffFileSelection) async throws -> WorktreeDiffContents {
    guard let comparison, self.selection == selection else { throw CancellationError() }
    let currentPatch = try await workspace.patch(
      for: selection.file, scope: selection.scope, in: comparison, version: selection.version)
    guard currentPatch == patch else { throw WorktreeDiffError.staleComparison }
    return try await workspace.contents(
      for: selection.file, scope: selection.scope, in: comparison, version: selection.version)
  }

  func hasUncommittedChanges(_ file: WorktreeFileChange) -> Bool {
    uncommittedPaths.contains(file.path)
  }

  func canDiscard(_ selection: DiffFileSelection) -> Bool {
    selection.scope != .behind && hasUncommittedChanges(selection.file)
  }

  func reviewUncommitted(_ file: WorktreeFileChange, version: WorktreeDiffVersion? = nil) {
    guard let comparison else { return }
    if let change = comparison.uncommittedFiles.first(where: {
      $0.id == file.path || $0.file.previousPath == file.path
    }) {
      mode = .workspace
      select(DiffFileSelection(scope: .uncommitted, file: change.file))
      if let version { selectVersion(version) }
    }
  }

  func prepareDiscard(for requested: DiffFileSelection? = nil) async {
    let selection = requested.map(resolvedSelection)
    guard !isBusy, selection.map(canDiscard) != false else { return }
    isPreparingDiscard = true
    discardError = nil
    discardSelection = selection
    let displayedPatch = self.selection == selection ? patch : nil
    defer { isPreparingDiscard = false }
    do {
      let plan = try await workspace.prepareDiscard(
        in: worktree, paths: selection.map { [$0.file.path] })
      guard plan.head == comparison?.head else { throw WorktreeDiscardError.stalePlan }
      if let selection, let displayedPatch, let comparison {
        let current = try await workspace.patch(
          for: selection.file, scope: selection.scope, in: comparison, version: selection.version)
        guard current == displayedPatch else { throw WorktreeDiscardError.stalePlan }
      }
      pendingDiscard = plan
    } catch {
      await load()
      discardError = error.localizedDescription
    }
  }

  func discard(_ plan: WorktreeDiscardPlan, onChanges: () async -> Void) async {
    guard !isBusy else { return }
    pendingDiscard = nil
    isDiscarding = true
    defer { isDiscarding = false }
    let order = reviewOrder
    let index = discardSelection.flatMap { discarded in order.firstIndex { $0.id == discarded.id } }
    let next =
      index.map { Array(order.dropFirst($0 + 1)) + Array(order.prefix($0).reversed()) } ?? []
    var failure: String?
    do { _ = try await workspace.discardChanges(plan) } catch {
      failure = error.localizedDescription
    }
    await load()
    if failure == nil, let discarded = discardSelection {
      for candidate in next where mode == .workspace || candidate.scope == discarded.scope {
        if let file = comparison?.groups.first(where: { $0.scope == candidate.scope })?.files
          .prefix(Self.fileTreeLimit).first(where: { $0.path == candidate.file.path }),
          hasUncommittedChanges(file)
        {
          selections[mode] = DiffFileSelection(scope: candidate.scope, file: file)
          break
        }
      }
    }
    await onChanges()
    discardError = failure
  }

  func endpoints(for scope: WorktreeDiffScope) -> String {
    let target = comparison?.targetName ?? "—"
    switch scope {
    case .unstaged: return L10n.string("diff.endpoints.unstaged")
    case .staged: return L10n.string("diff.endpoints.staged")
    case .ahead: return L10n.string("diff.endpoints.ahead")
    case .behind: return L10n.format("diff.endpoints.behind", target)
    case .all: return L10n.format("diff.endpoints.all", target)
    case .uncommitted:
      return L10n.string(
        selection?.version == .staged ? "diff.endpoints.staged" : "diff.endpoints.uncommitted")
    }
  }
}
