import Foundation
import Observation
import WorktreeCore

struct BatchRemovalProgress: Equatable {
  let currentCount: Int
  let totalCount: Int
}

struct BatchRemovalFailure: Identifiable {
  var id: URL { path }
  let label: String
  let path: URL
  let message: String
}

struct BatchRemovalResult: Identifiable {
  let id = UUID()
  let removedCount: Int
  let failures: [BatchRemovalFailure]
}

@MainActor
@Observable
final class AppState {
  private static let baseDirectoryPathsKey = "baseDirectoryPaths"

  var workspaceRoots = WorkspaceRoots()
  var selectedRootID: URL?
  var selectedRepositoryID: GitRepository.ID?
  var snapshot: RepositorySnapshot? {
    didSet {
      agentProjectAssociations =
        snapshot.map { agentProjectSnapshot.associations(for: $0) } ?? [:]
    }
  }
  var agentProjectAssociations: [URL: [AgentProject]] = [:]
  var canAutomaticallySelectWorktrees: Bool { agentProjectSnapshot.canAutomaticallySelect }
  var worktreeAllocatedBytes: [URL: Int64] = [:]
  var sharedGitAllocatedBytes: Int64?
  var diskUsageMeasuredAt: Date?
  var isLoadingSnapshot = false
  var isMeasuringDiskUsage = false
  var synchronizingDefaultBranchRepositoryID: GitRepository.ID?
  var defaultBranchSyncError: String?
  var removingWorktreeID: GitWorktree.ID?
  var batchRemovalProgress: BatchRemovalProgress?
  var batchRemovalResult: BatchRemovalResult?
  var errorMessage: String?
  var successMessage: String?
  var transientMessage: String?

  var repositories: [GitRepository] {
    sortedRepositories(repositoryCatalog.repositories)
  }

  var visibleRepositories: [GitRepository] {
    let repositories =
      selectedRootID.map {
        repositoryCatalog.repositories(under: $0)
      } ?? repositoryCatalog.repositories
    return sortedRepositories(repositories)
  }

  var isScanning: Bool {
    !scanningRootIDs.isEmpty
  }

  var isScanningCurrentScope: Bool {
    selectedRootID.map { scanningRootIDs.contains($0) } ?? isScanning
  }

  private let workspace: GitWorkspace
  private let agentProjectCatalog = AgentProjectCatalog()
  private var agentProjectSnapshot = AgentProjectSnapshot(
    projects: [], canAutomaticallySelect: false)
  private let defaults: UserDefaults
  private let cacheStore: WorkspaceCacheStore
  #if DEBUG
    private var demoDirectoryURL: URL?
  #endif
  private let scanLimiter = ScanLimiter(limit: 2)
  private var didRestore = false
  private var repositoryCatalog = RepositoryCatalog()
  private var scanningRootIDs: Set<URL> = []
  private var rootScanErrors: [URL: String] = [:]
  private var activeRootScanIDs: [URL: UUID] = [:]
  private var activeSnapshotLoadID: UUID?
  private var activeDefaultBranchSyncID: UUID?
  private var defaultBranchSyncTask: Task<Void, Never>?
  private var diskUsageTask: Task<Void, Never>?
  private var transientMessageTask: Task<Void, Never>?
  private var snapshotsByRepositoryID: [GitRepository.ID: RepositorySnapshot] = [:]
  private var diskUsageCache: [GitRepository.ID: DiskUsageCacheEntry] = [:]

  init(
    workspace: GitWorkspace = GitWorkspace(),
    defaults: UserDefaults = .standard
  ) {
    self.workspace = workspace
    self.defaults = defaults
    self.cacheStore = WorkspaceCacheStore(defaults: defaults)
  }

  #if DEBUG
    convenience init(
      workspace: GitWorkspace = GitWorkspace(),
      defaults: UserDefaults = .standard,
      demoDirectoryURL: URL?
    ) {
      self.init(workspace: workspace, defaults: defaults)
      self.demoDirectoryURL = demoDirectoryURL.map(WorkspaceRoots.normalize)
    }
  #endif

  func restoreSelectedDirectory() async {
    guard !didRestore else { return }
    didRestore = true
    #if DEBUG
      if let demoDirectoryURL {
        do {
          try workspaceRoots.add(demoDirectoryURL)
          await scanRoots([demoDirectoryURL], refreshSelectedRepository: true)
          let repositoryID =
            visibleRepositories.first(where: { $0.linkedWorktreeCount > 0 })?.id
            ?? visibleRepositories.first?.id
          if let repositoryID {
            await selectRepository(repositoryID)
          }
        } catch {
          errorMessage = error.localizedDescription
        }
        return
      }
    #endif
    restoreWorkspaceRoots()
    guard !workspaceRoots.urls.isEmpty else { return }

    let restoredCache = cacheStore.load(configuredRootURLs: workspaceRoots.urls)
    if let restoredCache {
      repositoryCatalog = RepositoryCatalog(
        repositories: restoredCache.repositories,
        associations: restoredCache.associations
      )
      selectedRootID = restoredCache.selectedRootID
      for entry in restoredCache.diskUsageEntries {
        diskUsageCache[entry.repositoryID] = entry
      }
      if let repositoryID = restoredCache.selectedRepositoryID,
        repositoryCatalog.contains(repositoryID: repositoryID, under: selectedRootID)
      {
        selectedRepositoryID = restoredCache.selectedRepositoryID
      } else {
        selectedRepositoryID = visibleRepositories.first?.id
      }
      if selectedRepositoryID != nil {
        Task { await loadSelectedRepository() }
      }
    }
    await scanRoots(
      workspaceRoots.urls,
      refreshSelectedRepository: restoredCache == nil
    )
  }

  func addDirectory(_ url: URL) async {
    let selectedURL = WorkspaceRoots.normalize(url)
    do {
      try workspaceRoots.add(selectedURL)
    } catch let error as WorkspaceRootError {
      errorMessage = workspaceRootErrorMessage(error)
      return
    } catch {
      errorMessage = error.localizedDescription
      return
    }

    persistWorkspaceRoots()
    selectedRootID = selectedURL
    cancelDefaultBranchSync()
    activeSnapshotLoadID = nil
    diskUsageTask?.cancel()
    selectedRepositoryID = nil
    snapshot = nil
    worktreeAllocatedBytes = [:]
    sharedGitAllocatedBytes = nil
    diskUsageMeasuredAt = nil
    isLoadingSnapshot = false
    isMeasuringDiskUsage = false
    persistWorkspaceCache()
    await scanRoots([selectedURL], refreshSelectedRepository: false)
  }

  func removeDirectory(_ url: URL) async {
    let rootID = WorkspaceRoots.normalize(url)
    guard workspaceRoots.urls.contains(rootID) else { return }

    activeRootScanIDs[rootID] = nil
    scanningRootIDs.remove(rootID)
    rootScanErrors[rootID] = nil
    workspaceRoots.remove(rootID)
    persistWorkspaceRoots()

    let removedRepositoryIDs = repositoryCatalog.reconcile(
      root: rootID,
      discoveredRepositoryIDs: []
    )
    removeCachedRepositoryState(for: removedRepositoryIDs)
    if selectedRootID == rootID {
      selectedRootID = nil
    }
    let selectionChanged = ensureValidSelection()
    persistWorkspaceCache()
    if selectionChanged || selectedRepositoryID == nil {
      await loadSelectedRepository()
    }
  }

  func selectRoot(_ rootID: URL?) async {
    guard selectedRootID != rootID else { return }
    selectedRootID = rootID
    let selectionChanged = ensureValidSelection()
    persistWorkspaceCache()
    if selectionChanged {
      await loadSelectedRepository()
    }
  }

  func scanSelectedScope() async {
    let rootURLs = selectedRootID.map { [$0] } ?? workspaceRoots.urls
    await scanRoots(rootURLs, refreshSelectedRepository: false)
  }

  func repositoryCount(under rootID: URL) -> Int {
    repositoryCatalog.repositories(under: rootID).count
  }

  func isScanning(_ rootID: URL) -> Bool {
    scanningRootIDs.contains(rootID)
  }

  func scanError(for rootID: URL) -> String? {
    rootScanErrors[rootID]
  }

  func measuredTotalAllocatedBytes(
    for repositoryID: GitRepository.ID
  ) -> Int64? {
    diskUsageCache[repositoryID]?.totalAllocatedBytes
  }

  private func scanRoot(_ rootID: URL) async -> Bool {
    let scanID = UUID()
    activeRootScanIDs[rootID] = scanID
    scanningRootIDs.insert(rootID)
    rootScanErrors[rootID] = nil
    defer {
      if activeRootScanIDs[rootID] == scanID {
        activeRootScanIDs[rootID] = nil
        scanningRootIDs.remove(rootID)
      }
    }

    do {
      var discoveredRepositoryIDs: Set<GitRepository.ID> = []
      var startedInitialLoad = false
      for try await repository in workspace.discover(in: rootID) {
        guard activeRootScanIDs[rootID] == scanID else { return false }
        discoveredRepositoryIDs.insert(repository.id)
        repositoryCatalog.register(repository, foundUnder: rootID)

        if selectedRepositoryID == nil,
          selectedRootID == nil || selectedRootID == rootID
        {
          selectedRepositoryID = repository.id
          startedInitialLoad = true
          Task { await loadSelectedRepository() }
        }
      }

      guard activeRootScanIDs[rootID] == scanID else { return false }
      let removedRepositoryIDs = repositoryCatalog.reconcile(
        root: rootID,
        discoveredRepositoryIDs: discoveredRepositoryIDs
      )
      removeCachedRepositoryState(for: removedRepositoryIDs)
      persistWorkspaceCache()
      return startedInitialLoad
    } catch {
      guard activeRootScanIDs[rootID] == scanID else { return false }
      rootScanErrors[rootID] = error.localizedDescription
      return false
    }
  }

  private func scanRoots(
    _ rootURLs: [URL],
    refreshSelectedRepository: Bool
  ) async {
    let configuredRootIDs = Set(workspaceRoots.urls)
    let rootURLs = rootURLs.filter { configuredRootIDs.contains($0) }
    guard !rootURLs.isEmpty else { return }

    var startedInitialLoad = false
    await withTaskGroup(of: Bool.self) { group in
      for rootURL in rootURLs {
        group.addTask {
          await self.scanLimiter.acquire()
          let didStartInitialLoad = await self.scanRoot(rootURL)
          await self.scanLimiter.release()
          return didStartInitialLoad
        }
      }
      while let didStartInitialLoad = await group.next() {
        startedInitialLoad = startedInitialLoad || didStartInitialLoad
      }
    }

    let selectionChanged = ensureValidSelection()
    persistWorkspaceCache()
    if selectionChanged || refreshSelectedRepository && !startedInitialLoad {
      await loadSelectedRepository()
    }
  }

  private func restoreWorkspaceRoots() {
    let paths = defaults.stringArray(forKey: Self.baseDirectoryPathsKey) ?? []

    var restoredRoots = WorkspaceRoots()
    for path in paths {
      do {
        try restoredRoots.add(URL(filePath: path, directoryHint: .isDirectory))
      } catch let error as WorkspaceRootError {
        errorMessage = workspaceRootErrorMessage(error)
      } catch {
        errorMessage = error.localizedDescription
      }
    }
    workspaceRoots = restoredRoots
    persistWorkspaceRoots()
  }

  private func persistWorkspaceRoots() {
    #if DEBUG
      guard demoDirectoryURL == nil else { return }
    #endif
    defaults.set(
      workspaceRoots.urls.map(\.path),
      forKey: Self.baseDirectoryPathsKey
    )
  }

  private func ensureValidSelection() -> Bool {
    if let selectedRepositoryID,
      repositoryCatalog.contains(repositoryID: selectedRepositoryID, under: selectedRootID)
    {
      return false
    }
    let previousRepositoryID = selectedRepositoryID
    selectedRepositoryID = visibleRepositories.first?.id
    return selectedRepositoryID != previousRepositoryID
  }

  private func removeCachedRepositoryState(
    for repositoryIDs: Set<GitRepository.ID>
  ) {
    for repositoryID in repositoryIDs {
      snapshotsByRepositoryID[repositoryID] = nil
      diskUsageCache[repositoryID] = nil
    }
  }

  private func sortedRepositories(_ repositories: [GitRepository]) -> [GitRepository] {
    repositories.sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }

  private func workspaceRootErrorMessage(_ error: WorkspaceRootError) -> String {
    switch error {
    case .duplicate(let existingURL):
      L10n.format("error.directory_duplicate", existingURL.path)
    case .overlaps(let existingURL):
      L10n.format("error.directory_overlap", existingURL.path)
    }
  }

  func selectRepository(_ repositoryID: GitRepository.ID?) async {
    guard selectedRepositoryID != repositoryID else { return }
    selectedRepositoryID = repositoryID
    persistWorkspaceCache()
    await loadSelectedRepository()
  }

  func loadSelectedRepository(synchronizeRemote: Bool = true) async {
    if synchronizeRemote {
      cancelDefaultBranchSync()
    }
    guard
      let selectedRepositoryID,
      let repository = repositoryCatalog.repositories.first(where: {
        $0.id == selectedRepositoryID
      })
    else {
      activeSnapshotLoadID = nil
      snapshot = nil
      diskUsageTask?.cancel()
      worktreeAllocatedBytes = [:]
      sharedGitAllocatedBytes = nil
      diskUsageMeasuredAt = nil
      isLoadingSnapshot = false
      isMeasuringDiskUsage = false
      return
    }

    let loadID = UUID()
    activeSnapshotLoadID = loadID
    diskUsageTask?.cancel()
    snapshot = snapshotsByRepositoryID[selectedRepositoryID]
    applyCachedDiskUsage(for: selectedRepositoryID)
    isMeasuringDiskUsage = false
    isLoadingSnapshot = true
    defer {
      if activeSnapshotLoadID == loadID {
        isLoadingSnapshot = false
      }
    }

    do {
      async let projects = agentProjectCatalog.snapshot()
      var loadedSnapshot = try await workspace.snapshot(
        of: repository, inspectChanges: !synchronizeRemote)
      let loadedProjects = await projects
      guard activeSnapshotLoadID == loadID,
        selectedRepositoryID == repository.id
      else { return }
      updateRepository(loadedSnapshot.repository)
      snapshotsByRepositoryID[repository.id] = loadedSnapshot
      agentProjectSnapshot = loadedProjects
      snapshot = loadedSnapshot
      applyCachedDiskUsage(for: repository.id)
      if synchronizeRemote, loadedSnapshot.repository.linkedWorktreeCount > 0 {
        loadedSnapshot = try await workspace.snapshot(of: loadedSnapshot.repository)
        guard activeSnapshotLoadID == loadID, selectedRepositoryID == repository.id else { return }
        updateRepository(loadedSnapshot.repository)
        snapshotsByRepositoryID[repository.id] = loadedSnapshot
        snapshot = loadedSnapshot
      }
      persistWorkspaceCache()
      if diskUsageCache[repository.id]?.isReusable(for: loadedSnapshot) != true {
        startMeasuringDiskUsage(for: loadedSnapshot, loadID: loadID)
      }
      if synchronizeRemote, loadedSnapshot.repository.linkedWorktreeCount > 0 {
        #if DEBUG
          if demoDirectoryURL != nil { return }
        #endif
        startDefaultBranchSync(for: loadedSnapshot.repository)
      }
    } catch {
      guard activeSnapshotLoadID == loadID else { return }
      errorMessage = error.localizedDescription
    }
  }

  func recalculateDiskUsage() {
    guard let snapshot,
      snapshot.repository.id == selectedRepositoryID,
      !isLoadingSnapshot,
      !isMeasuringDiskUsage
    else {
      return
    }

    let loadID = UUID()
    activeSnapshotLoadID = loadID
    diskUsageTask?.cancel()
    startMeasuringDiskUsage(for: snapshot, loadID: loadID)
  }

  private func startDefaultBranchSync(for repository: GitRepository) {
    let syncID = UUID()
    activeDefaultBranchSyncID = syncID
    synchronizingDefaultBranchRepositoryID = repository.id
    defaultBranchSyncError = nil
    defaultBranchSyncTask = Task {
      var shouldReload = false
      var failure: String?
      do {
        shouldReload = try await workspace.synchronizeDefaultBranch(of: repository)
      } catch is CancellationError {
        return
      } catch {
        shouldReload = true
        failure = error.localizedDescription
      }

      guard activeDefaultBranchSyncID == syncID, selectedRepositoryID == repository.id else {
        return
      }
      if shouldReload {
        snapshotsByRepositoryID[repository.id] = nil
        await loadSelectedRepository(synchronizeRemote: false)
      }
      guard activeDefaultBranchSyncID == syncID, selectedRepositoryID == repository.id else {
        return
      }
      defaultBranchSyncError = failure
      synchronizingDefaultBranchRepositoryID = nil
      activeDefaultBranchSyncID = nil
      defaultBranchSyncTask = nil
    }
  }

  private func cancelDefaultBranchSync() {
    defaultBranchSyncTask?.cancel()
    defaultBranchSyncTask = nil
    activeDefaultBranchSyncID = nil
    synchronizingDefaultBranchRepositoryID = nil
    defaultBranchSyncError = nil
  }

  func remove(_ worktree: GitWorktree) async {
    guard let repository = snapshot?.repository,
      synchronizingDefaultBranchRepositoryID != repository.id,
      removingWorktreeID == nil,
      batchRemovalProgress == nil
    else { return }

    let loadID = UUID()
    activeSnapshotLoadID = loadID
    diskUsageTask?.cancel()
    isMeasuringDiskUsage = false
    isLoadingSnapshot = true
    removingWorktreeID = worktree.id
    errorMessage = nil
    successMessage = nil
    defer {
      if activeSnapshotLoadID == loadID {
        isLoadingSnapshot = false
      }
      if removingWorktreeID == worktree.id {
        removingWorktreeID = nil
      }
    }

    do {
      try await removeWorktree(worktree, from: repository)
      let loadedSnapshot = try await workspace.snapshot(of: repository)
      guard activeSnapshotLoadID == loadID,
        selectedRepositoryID == repository.id
      else { return }
      updateRepository(loadedSnapshot.repository)
      snapshotsByRepositoryID[repository.id] = loadedSnapshot
      snapshot = loadedSnapshot
      refreshDiskUsageAfterCleanup(for: loadedSnapshot, loadID: loadID)
      if let branch = worktree.branch {
        successMessage = L10n.format(
          "success.removed_branch",
          worktree.path.lastPathComponent,
          branch
        )
      } else {
        successMessage = L10n.format(
          "success.removed_detached",
          worktree.path.lastPathComponent
        )
      }
    } catch {
      guard activeSnapshotLoadID == loadID else { return }
      errorMessage = error.localizedDescription
    }
  }

  func removeAll(_ worktrees: [GitWorktree]) async {
    guard let currentSnapshot = snapshot,
      synchronizingDefaultBranchRepositoryID != currentSnapshot.repository.id,
      removingWorktreeID == nil,
      batchRemovalProgress == nil
    else { return }

    let registeredIDs = Set(currentSnapshot.worktrees.map(\.id))
    let candidates = worktrees.filter { worktree in
      guard registeredIDs.contains(worktree.id) else { return false }
      if worktree.canCleanUpRegistration {
        return true
      }
      switch worktree.cleanupRecommendation {
      case .cleanable, .needsReview(reason: .notMerged):
        return true
      default:
        return false
      }
    }
    guard !candidates.isEmpty else { return }

    let repository = currentSnapshot.repository
    let loadID = UUID()
    activeSnapshotLoadID = loadID
    diskUsageTask?.cancel()
    isMeasuringDiskUsage = false
    isLoadingSnapshot = true
    batchRemovalProgress = BatchRemovalProgress(
      currentCount: 1,
      totalCount: candidates.count
    )
    errorMessage = nil
    successMessage = nil
    defer {
      if activeSnapshotLoadID == loadID {
        isLoadingSnapshot = false
      }
      removingWorktreeID = nil
      batchRemovalProgress = nil
    }

    var removedCount = 0
    var failures: [BatchRemovalFailure] = []

    for (index, worktree) in candidates.enumerated() {
      batchRemovalProgress = BatchRemovalProgress(
        currentCount: index + 1,
        totalCount: candidates.count
      )
      removingWorktreeID = worktree.id
      do {
        try await removeWorktree(worktree, from: repository)
        removedCount += 1
      } catch {
        let label = worktree.branch ?? worktree.path.lastPathComponent
        failures.append(
          BatchRemovalFailure(
            label: label, path: worktree.path, message: error.localizedDescription)
        )
      }
    }

    do {
      let loadedSnapshot = try await workspace.snapshot(of: repository)
      guard activeSnapshotLoadID == loadID,
        selectedRepositoryID == repository.id
      else { return }
      updateRepository(loadedSnapshot.repository)
      snapshotsByRepositoryID[repository.id] = loadedSnapshot
      snapshot = loadedSnapshot
      refreshDiskUsageAfterCleanup(for: loadedSnapshot, loadID: loadID)

      batchRemovalResult = BatchRemovalResult(removedCount: removedCount, failures: failures)
    } catch {
      guard activeSnapshotLoadID == loadID else { return }
      errorMessage = error.localizedDescription
    }
  }

  private func removeWorktree(_ worktree: GitWorktree, from repository: GitRepository) async throws
  {
    let policy: WorktreeRemovalPolicy
    if case .needsReview(reason: .notMerged) = worktree.cleanupRecommendation {
      policy = .allowUnmerged
    } else {
      policy = .cleanableOnly
    }
    try await workspace.remove(worktree, from: repository, policy: policy)
  }

  func prune(_ worktree: GitWorktree) async {
    guard let repository = snapshot?.repository,
      synchronizingDefaultBranchRepositoryID != repository.id,
      removingWorktreeID == nil,
      batchRemovalProgress == nil
    else { return }

    let loadID = UUID()
    activeSnapshotLoadID = loadID
    diskUsageTask?.cancel()
    isMeasuringDiskUsage = false
    isLoadingSnapshot = true
    removingWorktreeID = worktree.id
    errorMessage = nil
    successMessage = nil
    defer {
      if activeSnapshotLoadID == loadID {
        isLoadingSnapshot = false
      }
      if removingWorktreeID == worktree.id {
        removingWorktreeID = nil
      }
    }

    do {
      let loadedSnapshot = try await workspace.prune(worktree, from: repository)
      guard activeSnapshotLoadID == loadID,
        selectedRepositoryID == repository.id
      else { return }
      updateRepository(loadedSnapshot.repository)
      snapshotsByRepositoryID[repository.id] = loadedSnapshot
      snapshot = loadedSnapshot
      refreshDiskUsageAfterCleanup(for: loadedSnapshot, loadID: loadID)
      successMessage = L10n.string("success.pruned_registrations")
    } catch {
      guard activeSnapshotLoadID == loadID else { return }
      errorMessage = error.localizedDescription
    }
  }

  func showTransientMessage(_ message: String) {
    transientMessageTask?.cancel()
    transientMessage = message
    transientMessageTask = Task {
      do {
        try await Task.sleep(for: .seconds(1.5))
      } catch {
        return
      }
      guard transientMessage == message else { return }
      transientMessage = nil
    }
  }

  private func updateRepository(_ repository: GitRepository) {
    repositoryCatalog.update(repository)
  }

  private func applyCachedDiskUsage(for repositoryID: GitRepository.ID) {
    guard let cache = diskUsageCache[repositoryID] else {
      worktreeAllocatedBytes = [:]
      sharedGitAllocatedBytes = nil
      diskUsageMeasuredAt = nil
      return
    }
    worktreeAllocatedBytes = cache.worktreeAllocatedBytes
    sharedGitAllocatedBytes = cache.sharedGitAllocatedBytes
    diskUsageMeasuredAt = cache.measuredAt
  }

  private func refreshDiskUsageAfterCleanup(
    for snapshot: RepositorySnapshot,
    loadID: UUID
  ) {
    let currentPaths = Set(snapshot.worktrees.filter { !$0.isPrunable }.map(\.path))
    worktreeAllocatedBytes = worktreeAllocatedBytes.filter { currentPaths.contains($0.key) }
    if let sharedGitAllocatedBytes {
      let cache = DiskUsageCacheEntry(
        repositoryID: snapshot.repository.id,
        measuredAt: diskUsageMeasuredAt ?? Date(),
        worktreeAllocatedBytes: worktreeAllocatedBytes,
        sharedGitAllocatedBytes: sharedGitAllocatedBytes
      )
      diskUsageCache[snapshot.repository.id] = cache
      diskUsageMeasuredAt = cache.measuredAt
    }
    persistWorkspaceCache()

    if sharedGitAllocatedBytes == nil
      || !currentPaths.isSubset(of: Set(worktreeAllocatedBytes.keys))
    {
      startMeasuringDiskUsage(
        for: snapshot,
        loadID: loadID,
        retaining: worktreeAllocatedBytes,
        measuredAt: worktreeAllocatedBytes.isEmpty ? nil : diskUsageMeasuredAt
      )
    }
  }

  private func persistWorkspaceCache() {
    #if DEBUG
      guard demoDirectoryURL == nil else { return }
    #endif
    cacheStore.save(
      WorkspaceCache(
        repositories: repositoryCatalog.repositories,
        associations: repositoryCatalog.associations,
        selectedRootID: selectedRootID,
        selectedRepositoryID: selectedRepositoryID,
        diskUsageEntries: Array(diskUsageCache.values)
      )
    )
  }

  private func startMeasuringDiskUsage(
    for snapshot: RepositorySnapshot,
    loadID: UUID,
    retaining worktreeMeasurements: [URL: Int64] = [:],
    measuredAt: Date? = nil
  ) {
    diskUsageTask = Task {
      isMeasuringDiskUsage = true
      defer {
        if activeSnapshotLoadID == loadID {
          isMeasuringDiskUsage = false
        }
      }

      do {
        var measuredWorktrees = worktreeMeasurements
        var measuredSharedGit: Int64?
        for try await update in workspace.diskUsage(
          of: snapshot,
          excludingWorktreePaths: Set(worktreeMeasurements.keys)
        ) {
          guard activeSnapshotLoadID == loadID else { return }
          switch update {
          case .worktree(let path, let allocatedBytes):
            measuredWorktrees[path] = allocatedBytes
            worktreeAllocatedBytes[path] = allocatedBytes
          case .sharedGit(let allocatedBytes):
            measuredSharedGit = allocatedBytes
            sharedGitAllocatedBytes = allocatedBytes
          }
        }
        guard activeSnapshotLoadID == loadID,
          let measuredSharedGit
        else {
          return
        }
        let cache = DiskUsageCacheEntry(
          repositoryID: snapshot.repository.id,
          measuredAt: measuredAt ?? Date(),
          worktreeAllocatedBytes: measuredWorktrees,
          sharedGitAllocatedBytes: measuredSharedGit
        )
        diskUsageCache[snapshot.repository.id] = cache
        worktreeAllocatedBytes = measuredWorktrees
        sharedGitAllocatedBytes = measuredSharedGit
        diskUsageMeasuredAt = cache.measuredAt
        persistWorkspaceCache()
      } catch is CancellationError {
        return
      } catch {
        guard activeSnapshotLoadID == loadID else { return }
        errorMessage = error.localizedDescription
      }
    }
  }
}

private actor ScanLimiter {
  private var availablePermits: Int
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(limit: Int) {
    availablePermits = limit
  }

  func acquire() async {
    if availablePermits > 0 {
      availablePermits -= 1
      return
    }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func release() {
    if waiters.isEmpty {
      availablePermits += 1
    } else {
      waiters.removeFirst().resume()
    }
  }
}
