import Foundation
import Observation
import WorktreeCore

enum DiffReviewMode: String, CaseIterable {
  case comparison, workspace

  var title: String { L10n.string("diff.mode.\(rawValue)") }
  var scopes: [WorktreeDiffScope] {
    self == .comparison ? [.ahead, .behind, .all] : [.unstaged, .staged]
  }
}

struct DiffFileSelection: Hashable {
  let scope: WorktreeDiffScope
  let file: WorktreeFileChange
  var id: String { scope.rawValue + ":" + file.path }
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
  var expandedIDs: [DiffReviewMode: Set<String>] = [:]
  var showAllContext = false
  var splitDiff = false
  var wrapLines = true
  var refreshID = UUID()
  private(set) var revision = UUID()
  var patchKey: String { (selection?.id ?? "") + revision.uuidString }
  private let workspace = GitWorkspace()
  private var loadID = UUID()
  private var patchLoadID = UUID()
  private var patchCache: [String: WorktreeFilePatch] = [:]
  private var cacheOrder: [String] = []

  init(worktree: GitWorktree, mode: DiffReviewMode) {
    self.worktree = worktree
    self.mode = mode
  }

  var selection: DiffFileSelection? { selections[mode] }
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
      uncommittedPaths = Set(
        result.groups.filter { $0.scope == .staged || $0.scope == .unstaged }
          .flatMap(\.files).map(\.path))
      revision = UUID()
      patchCache = [:]
      cacheOrder = []
      for mode in DiffReviewMode.allCases {
        if let old = selections[mode],
          result.groups.first(where: { $0.scope == old.scope })?.files.prefix(Self.fileTreeLimit)
            .contains(old.file) == true
        {
          continue
        }
        let scope: WorktreeDiffScope = mode == .comparison ? .ahead : .unstaged
        let group =
          result.groups.first { $0.scope == scope }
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

  func loadPatch() async {
    patch = nil
    patchError = nil
    contextError = nil
    guard let comparison, let selection else { return }
    let id = UUID()
    patchLoadID = id
    let key = selection.id
    if let cached = patchCache[key] {
      patch = cached
      isLoadingPatch = false
      return
    }
    isLoadingPatch = true
    defer { if patchLoadID == id { isLoadingPatch = false } }
    do {
      let result = try await workspace.patch(
        for: selection.file, scope: selection.scope, in: comparison)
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
      for: selection.file, scope: selection.scope, in: comparison)
    guard currentPatch == patch else { throw WorktreeDiffError.staleComparison }
    return try await workspace.contents(for: selection.file, scope: selection.scope, in: comparison)
  }

  func endpoints(for scope: WorktreeDiffScope) -> String {
    let target = comparison?.targetName ?? "—"
    switch scope {
    case .unstaged: return L10n.string("diff.endpoints.unstaged")
    case .staged: return L10n.string("diff.endpoints.staged")
    case .ahead: return L10n.string("diff.endpoints.ahead")
    case .behind: return L10n.format("diff.endpoints.behind", target)
    case .all: return L10n.format("diff.endpoints.all", target)
    }
  }
}
