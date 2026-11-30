import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorktreeCore

struct ContentView: View {
  let model: AppState

  @Environment(\.openSettings) private var openSettings
  @State private var isChoosingDirectory = false
  @State private var pendingRemoval: GitWorktree?
  @State private var pendingBatchRemoval: BatchRemovalRequest?
  @State private var pendingPrune: GitWorktree?
  @State private var diffReview: DiffReviewPresentation?
  #if DEBUG
    @State private var didOpenReviewDemo = false
  #endif

  var body: some View {
    ZStack(alignment: .trailing) {
      workspace
      if let diffReview {
        DiffReviewOverlay(
          presentation: diffReview,
          onChanges: {
            await model.loadSelectedRepository(synchronizeRemote: false)
          }
        ) {
          withAnimation(.easeInOut(duration: 0.2)) { self.diffReview = nil }
        }
        .id(diffReview.id)
        .ignoresSafeArea(.container, edges: .top)
      }
    }
    .toolbar(isReviewPresented ? .hidden : .automatic, for: .windowToolbar)
    #if DEBUG
      .onChange(of: model.snapshot?.worktrees, initial: true) { _, worktrees in
        guard ProcessInfo.processInfo.arguments.contains("--demo-review"), !didOpenReviewDemo,
          let worktree = worktrees?.first(where: { !$0.isMain && $0.status?.isClean == false })
        else { return }
        didOpenReviewDemo = true
        diffReview = DiffReviewPresentation(worktree: worktree, mode: .comparison)
      }
    #endif
    .fileImporter(
      isPresented: $isChoosingDirectory,
      allowedContentTypes: [.folder],
      allowsMultipleSelection: false
    ) { result in
      guard case .success(let urls) = result, let url = urls.first else {
        if case .failure(let error) = result {
          model.errorMessage = error.localizedDescription
        }
        return
      }
      Task { await model.addDirectory(url) }
    }
    .sheet(item: $pendingBatchRemoval) { request in
      BatchRemovalConfirmationSheet(request: request) {
        pendingBatchRemoval = nil
        Task { await model.removeAll(request.worktrees) }
      }
    }
    .sheet(
      item: Binding(
        get: { model.batchRemovalResult },
        set: { model.batchRemovalResult = $0 }
      )
    ) { result in
      BatchRemovalResultSheet(result: result)
    }
    .alert(
      L10n.string("alert.operation_failed"),
      isPresented: Binding(
        get: { model.errorMessage != nil },
        set: { if !$0 { model.errorMessage = nil } }
      )
    ) {
      Button(L10n.string("common.ok"), role: .cancel) {}
    } message: {
      Text(model.errorMessage ?? L10n.string("error.unknown"))
    }
    .alert(
      L10n.string("alert.operation_completed"),
      isPresented: Binding(
        get: { model.successMessage != nil },
        set: { if !$0 { model.successMessage = nil } }
      )
    ) {
      Button(L10n.string("common.ok"), role: .cancel) {}
    } message: {
      Text(model.successMessage ?? L10n.string("success.operation_completed"))
    }
    .alert(
      removalTitle,
      isPresented: Binding(
        get: { pendingRemoval != nil },
        set: { if !$0 { pendingRemoval = nil } }
      ),
      presenting: pendingRemoval
    ) { worktree in
      Button(removalButtonTitle(for: worktree), role: .destructive) {
        pendingRemoval = nil
        Task { await model.remove(worktree) }
      }
      Button(L10n.string("common.cancel"), role: .cancel) {
        pendingRemoval = nil
      }
    } message: { worktree in
      Text(removalMessage(for: worktree))
    }
    .alert(
      L10n.string("prune.confirm.title"),
      isPresented: Binding(
        get: { pendingPrune != nil },
        set: { if !$0 { pendingPrune = nil } }
      ),
      presenting: pendingPrune
    ) { worktree in
      Button(L10n.string("prune.confirm.button")) {
        pendingPrune = nil
        Task { await model.prune(worktree) }
      }
      Button(L10n.string("common.cancel"), role: .cancel) {
        pendingPrune = nil
      }
    } message: { worktree in
      Text(L10n.format("prune.confirm.message", worktree.path.path))
    }
    .task {
      await model.restoreSelectedDirectory()
    }
    .overlay(alignment: .bottom) {
      if let transientMessage = model.transientMessage {
        Label(transientMessage, systemImage: "checkmark.circle.fill")
          .font(.callout)
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
          .background(.regularMaterial, in: Capsule())
          .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
          .padding(.bottom, 18)
          .allowsHitTesting(false)
          .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.easeOut(duration: 0.18), value: model.transientMessage)
  }

  private var workspace: some View {
    NavigationSplitView {
      VStack(spacing: 0) {
        HStack(spacing: 8) {
          Picker(L10n.string("sidebar.scope.label"), selection: rootSelection) {
            Text(
              L10n.plural(
                "sidebar.scope.all",
                count: model.workspaceRoots.urls.count
              )
            )
            .tag(URL?.none)

            ForEach(model.workspaceRoots.urls, id: \.self) { rootURL in
              Text(rootURL.lastPathComponent)
                .tag(Optional(rootURL))
            }
          }
          .labelsHidden()
          .pickerStyle(.menu)
          .frame(maxWidth: .infinity, alignment: .leading)
          .disabled(model.workspaceRoots.urls.isEmpty)

          Button {
            Task { await model.scanSelectedScope() }
          } label: {
            ZStack {
              Image(systemName: "arrow.clockwise")
                .opacity(model.isScanningCurrentScope ? 0 : 1)
              if model.isScanningCurrentScope {
                ProgressView()
                  .controlSize(.small)
              }
            }
            .frame(width: 16, height: 16)
          }
          .buttonStyle(.borderless)
          .disabled(model.workspaceRoots.urls.isEmpty || model.isScanningCurrentScope)
          .help(L10n.string("sidebar.rescan_help"))
          .accessibilityLabel(
            L10n.string(model.isScanningCurrentScope ? "sidebar.scanning" : "sidebar.rescan")
          )

          Button(L10n.string("toolbar.add_directory"), systemImage: "plus") {
            isChoosingDirectory = true
          }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .help(L10n.string("toolbar.add_directory"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)

        Divider()

        List(selection: repositorySelection) {
          if !repositoriesWithLinkedWorktrees.isEmpty {
            Section {
              ForEach(repositoriesWithLinkedWorktrees) { repository in
                RepositoryRow(
                  repository: repository,
                  measuredTotalAllocatedBytes: model.measuredTotalAllocatedBytes(
                    for: repository.id
                  )
                )
                .tag(repository.id)
              }
            } header: {
              Text(
                L10n.plural(
                  "sidebar.section.with_linked",
                  count: repositoriesWithLinkedWorktrees.count
                )
              )
            }
          }

          if !repositoriesWithoutLinkedWorktrees.isEmpty {
            Section {
              ForEach(repositoriesWithoutLinkedWorktrees) { repository in
                RepositoryRow(
                  repository: repository,
                  measuredTotalAllocatedBytes: model.measuredTotalAllocatedBytes(
                    for: repository.id
                  )
                )
                .tag(repository.id)
              }
            } header: {
              Text(
                L10n.plural(
                  "sidebar.section.main_only",
                  count: repositoriesWithoutLinkedWorktrees.count
                )
              )
            }
          }
        }
        .contentMargins(.top, 8, for: .scrollContent)
        .overlay {
          if model.visibleRepositories.isEmpty, model.isScanningCurrentScope {
            ProgressView(L10n.string("sidebar.scanning"))
          } else if model.visibleRepositories.isEmpty,
            !model.workspaceRoots.urls.isEmpty
          {
            ContentUnavailableView(
              L10n.string("sidebar.empty.title"),
              systemImage: "folder.badge.questionmark",
              description: Text(L10n.string("sidebar.empty.description"))
            )
          }
        }

        if !model.workspaceRoots.urls.isEmpty {
          Divider()
          Button {
            openSettings()
          } label: {
            HStack {
              Text(
                L10n.plural(
                  "sidebar.base_directory_count",
                  count: model.workspaceRoots.urls.count
                )
              )
              Spacer()
              Text(L10n.string("sidebar.manage_directories"))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .padding(10)
          .background(.bar)
        }
      }
      .allowsHitTesting(!isReviewPresented)
      .accessibilityHidden(isReviewPresented)
      .navigationTitle(L10n.string("sidebar.title"))
      .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
    } detail: {
      detail
        .allowsHitTesting(!isReviewPresented)
        .accessibilityHidden(isReviewPresented)
    }
    .toolbar {
      ToolbarItemGroup {
        Button {
          Task { await model.loadSelectedRepository() }
        } label: {
          ZStack {
            Image(systemName: "arrow.clockwise")
              .opacity(model.isLoadingSnapshot ? 0 : 1)
            if model.isLoadingSnapshot {
              ProgressView()
                .controlSize(.small)
            }
          }
          .frame(width: 20, height: 20)
        }
        .disabled(model.selectedRepositoryID == nil || model.isLoadingSnapshot || isReviewPresented)
        .help(L10n.string("toolbar.refresh_selected_project"))
        .accessibilityLabel(
          L10n.string(model.isLoadingSnapshot ? "detail.loading_git_status" : "toolbar.refresh")
        )
      }
    }
  }

  private var repositoriesWithLinkedWorktrees: [GitRepository] {
    model.visibleRepositories.filter { $0.linkedWorktreeCount > 0 }
  }

  private var repositoriesWithoutLinkedWorktrees: [GitRepository] {
    model.visibleRepositories.filter { $0.linkedWorktreeCount == 0 }
  }

  private var rootSelection: Binding<URL?> {
    Binding(
      get: { model.selectedRootID },
      set: { rootID in
        guard model.selectedRootID != rootID else { return }
        Task { await model.selectRoot(rootID) }
      }
    )
  }

  private var repositorySelection: Binding<GitRepository.ID?> {
    Binding(
      get: { model.selectedRepositoryID },
      set: { repositoryID in
        guard model.selectedRepositoryID != repositoryID else { return }
        Task { await model.selectRepository(repositoryID) }
      }
    )
  }

  @ViewBuilder
  private var detail: some View {
    if model.workspaceRoots.urls.isEmpty {
      ContentUnavailableView {
        Label(L10n.string("empty.choose_base_directory"), systemImage: "folder.badge.plus")
      } description: {
        Text(L10n.string("empty.choose_base_description"))
      } actions: {
        Button(L10n.string("empty.add_directory")) {
          isChoosingDirectory = true
        }
        .buttonStyle(.borderedProminent)
      }
    } else if let snapshot = model.snapshot,
      snapshot.repository.id == model.selectedRepositoryID
    {
      WorktreeTable(
        snapshot: snapshot,
        agentProjectAssociations: model.agentProjectAssociations,
        canAutomaticallySelectWorktrees: model.canAutomaticallySelectWorktrees,
        worktreeAllocatedBytes: model.worktreeAllocatedBytes,
        sharedGitAllocatedBytes: model.sharedGitAllocatedBytes,
        diskUsageMeasuredAt: model.diskUsageMeasuredAt,
        isMeasuringDiskUsage: model.isMeasuringDiskUsage,
        isDiskUsageRefreshDisabled: model.isLoadingSnapshot || model.isMeasuringDiskUsage,
        isLoadingSnapshot: model.isLoadingSnapshot,
        isSynchronizingDefaultBranch: model.synchronizingDefaultBranchRepositoryID
          == snapshot.repository.id,
        defaultBranchSyncError: model.defaultBranchSyncError,
        removingWorktreeID: model.removingWorktreeID,
        batchRemovalProgress: model.batchRemovalProgress,
        onRecalculateDiskUsage: { model.recalculateDiskUsage() },
        onMessage: { model.showTransientMessage($0) },
        onError: { model.errorMessage = $0 },
        onRemove: { pendingRemoval = $0 },
        onBatchRemove: { worktrees in
          pendingBatchRemoval = BatchRemovalRequest(
            worktrees: worktrees,
            projectWorktreeCount: worktrees.count {
              !$0.canCleanUpRegistration
                && model.agentProjectAssociations[$0.id]?.isEmpty == false
            })
        },
        onPrune: { pendingPrune = $0 },
        onReview: reviewWorktree
      )
    } else if model.isScanning || model.isLoadingSnapshot {
      ProgressView(L10n.string("detail.loading_git_status"))
    } else {
      ContentUnavailableView(
        L10n.string("detail.select_project"),
        systemImage: "point.3.connected.trianglepath.dotted"
      )
    }
  }

  private var isReviewPresented: Bool { diffReview != nil }

  private func reviewWorktree(_ worktree: GitWorktree, mode: DiffReviewMode) {
    withAnimation(.easeInOut(duration: 0.2)) {
      diffReview = DiffReviewPresentation(worktree: worktree, mode: mode)
    }
  }

  private var removalTitle: String {
    guard let pendingRemoval else { return L10n.string("removal.confirm.title") }
    switch pendingRemoval.cleanupRecommendation.removalKind {
    case .unmerged(let target, _):
      return L10n.format("removal.unmerged.title", target)
    default:
      return L10n.string("removal.confirm.title")
    }
  }

  private func removalButtonTitle(for worktree: GitWorktree) -> String {
    switch worktree.cleanupRecommendation.removalKind {
    case .unmerged:
      L10n.string("removal.unmerged.button")
    default:
      L10n.string("removal.permanent.button")
    }
  }

  private func removalMessage(for worktree: GitWorktree) -> String {
    let message: String
    switch worktree.cleanupRecommendation.removalKind {
    case .unmerged(_, let preservingBranch):
      message = L10n.format("removal.unmerged.message", preservingBranch, worktree.path.path)
    default:
      message = L10n.format("removal.confirm.message", worktree.path.path)
    }
    guard model.agentProjectAssociations[worktree.id]?.isEmpty == false else { return message }
    return message + "\n\n" + L10n.string("removal.project.message")
  }

}

private struct BatchRemovalRequest: Identifiable {
  let id = UUID()
  let worktrees: [GitWorktree]
  let projectWorktreeCount: Int

  var unmergedCount: Int {
    worktrees.count { worktree in
      if case .unmerged = worktree.cleanupRecommendation.removalKind {
        return true
      }
      return false
    }
  }

  var mergedCount: Int {
    worktrees.count - unmergedCount - registrationCount
  }

  var registrationCount: Int {
    worktrees.count { $0.canCleanUpRegistration }
  }
}

private struct BatchRemovalResultSheet: View {
  let result: BatchRemovalResult

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label(L10n.string(titleKey), systemImage: systemImage)
        .font(.title2.weight(.semibold))
        .foregroundStyle(result.failures.isEmpty ? Color.green : Color.orange)

      Text(L10n.plural("batch.result.removed", count: result.removedCount))
      if !result.failures.isEmpty {
        Text(L10n.plural("batch.result.skipped", count: result.failures.count))
          .foregroundStyle(.secondary)

        ScrollView {
          LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(result.failures) { failure in
              VStack(alignment: .leading, spacing: 5) {
                Text(failure.label)
                  .fontWeight(.medium)
                Text(failure.path.path)
                  .font(.caption.monospaced())
                  .foregroundStyle(.secondary)
                Text(failure.message)
                  .foregroundStyle(.secondary)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
            }
          }
          .padding(12)
        }
        .frame(height: 280)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
      }

      Text(L10n.string("batch.result.branches_kept"))
        .font(.callout)
        .foregroundStyle(.secondary)

      Divider()
      HStack {
        Spacer()
        Button(L10n.string("common.ok")) { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(24)
    .frame(width: 600)
    .onExitCommand { dismiss() }
  }

  private var titleKey: String {
    if result.failures.isEmpty {
      "alert.operation_completed"
    } else if result.removedCount == 0 {
      "alert.operation_failed"
    } else {
      "batch.result.partial_title"
    }
  }

  private var systemImage: String {
    result.failures.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
  }
}

private struct BatchRemovalConfirmationSheet: View {
  let request: BatchRemovalRequest
  let onConfirm: () -> Void

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      HStack(alignment: .top, spacing: 14) {
        Image(systemName: headerSystemImage)
          .font(.system(size: 32, weight: .semibold))
          .foregroundStyle(headerColor)
          .frame(width: 40, height: 40)

        VStack(alignment: .leading, spacing: 5) {
          Text(L10n.plural("batch.confirm.title", count: request.worktrees.count))
            .font(.title2.weight(.semibold))
          Text(L10n.string("batch.confirm.subtitle"))
            .foregroundStyle(.secondary)
        }
      }

      selectionBreakdown

      if request.projectWorktreeCount > 0 {
        Text(L10n.format("batch.confirm.projects", request.projectWorktreeCount))
          .font(.callout)
          .foregroundStyle(.secondary)
      }

      Divider()

      HStack {
        Spacer()
        Button(L10n.string("common.cancel")) {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)

        Button(role: .destructive) {
          dismiss()
          onConfirm()
        } label: {
          Text(L10n.plural("batch.confirm_button", count: request.worktrees.count))
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(24)
    .frame(width: 540)
  }

  @ViewBuilder
  private var selectionBreakdown: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(L10n.string("batch.confirm.breakdown.title"))
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.bottom, 4)

      if request.mergedCount > 0 {
        BatchRemovalBreakdownRow(
          count: request.mergedCount,
          title: L10n.string("batch.confirm.breakdown.merged"),
          detail: L10n.string("batch.confirm.breakdown.merged.detail"),
          systemImage: "checkmark.circle.fill",
          tint: .green
        )
      }

      if request.mergedCount > 0, request.unmergedCount > 0 {
        Divider()
          .padding(.leading, 34)
      }

      if request.unmergedCount > 0 {
        BatchRemovalBreakdownRow(
          count: request.unmergedCount,
          title: L10n.string("batch.confirm.breakdown.unmerged"),
          detail: L10n.string("batch.confirm.breakdown.unmerged.detail"),
          systemImage: "exclamationmark.triangle.fill",
          tint: .orange
        )
      }

      if request.registrationCount > 0 {
        if request.mergedCount > 0 || request.unmergedCount > 0 {
          Divider()
            .padding(.leading, 34)
        }

        BatchRemovalBreakdownRow(
          count: request.registrationCount,
          title: L10n.string("batch.confirm.breakdown.registrations"),
          detail: L10n.string("batch.confirm.breakdown.registrations.detail"),
          systemImage: "eraser.fill",
          tint: .green
        )
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    .overlay {
      RoundedRectangle(cornerRadius: 10)
        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
    }
  }

  private var headerSystemImage: String {
    request.unmergedCount > 0 ? "exclamationmark.triangle.fill" : "trash.circle.fill"
  }

  private var headerColor: Color {
    request.unmergedCount > 0 ? .orange : .red
  }
}

private struct BatchRemovalBreakdownRow: View {
  let count: Int
  let title: String
  let detail: String
  let systemImage: String
  let tint: Color

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: systemImage)
        .foregroundStyle(tint)
        .frame(width: 20)

      VStack(alignment: .leading, spacing: 1) {
        Text(title)
          .font(.callout.weight(.medium))
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer(minLength: 12)

      Text(count.formatted())
        .font(.title3.weight(.semibold).monospacedDigit())
    }
    .padding(.vertical, 9)
  }
}

private struct RepositoryRow: View {
  let repository: GitRepository
  let measuredTotalAllocatedBytes: Int64?

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      VStack(alignment: .leading, spacing: 3) {
        Text(repository.name)
          .fontWeight(.medium)
        Text(repository.workingTreeURL.path)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 4)

      VStack(alignment: .trailing, spacing: 3) {
        if repository.linkedWorktreeCount > 0 {
          RepositoryMetricLabel(
            value: "\(repository.linkedWorktreeCount)",
            systemImage: "square.stack.3d.up.fill"
          )
          .help(
            L10n.plural(
              "sidebar.linked_count_help",
              count: repository.linkedWorktreeCount
            )
          )
        }

        if let measuredTotalAllocatedBytes {
          let size = formattedBytes(measuredTotalAllocatedBytes)
          RepositoryMetricLabel(value: size, systemImage: "internaldrive")
            .help(L10n.format("sidebar.total_size_help", size))
        }
      }
      .font(.caption.monospacedDigit())
      .foregroundStyle(.secondary)
      .lineLimit(1)
    }
    .padding(.vertical, 3)
    .opacity(repository.linkedWorktreeCount == 0 ? 0.58 : 1)
  }
}

private struct RepositoryMetricLabel: View {
  let value: String
  let systemImage: String

  var body: some View {
    HStack(spacing: 2) {
      Image(systemName: systemImage)
      Text(value)
    }
  }
}

private struct WorktreeTable: View {
  let snapshot: RepositorySnapshot
  let agentProjectAssociations: [URL: [AgentProject]]
  let canAutomaticallySelectWorktrees: Bool
  let worktreeAllocatedBytes: [URL: Int64]
  let sharedGitAllocatedBytes: Int64?
  let diskUsageMeasuredAt: Date?
  let isMeasuringDiskUsage: Bool
  let isDiskUsageRefreshDisabled: Bool
  let isLoadingSnapshot: Bool
  let isSynchronizingDefaultBranch: Bool
  let defaultBranchSyncError: String?
  let removingWorktreeID: GitWorktree.ID?
  let batchRemovalProgress: BatchRemovalProgress?
  let onRecalculateDiskUsage: () -> Void
  let onMessage: (String) -> Void
  let onError: (String) -> Void
  let onRemove: (GitWorktree) -> Void
  let onBatchRemove: ([GitWorktree]) -> Void
  let onPrune: (GitWorktree) -> Void
  let onReview: (GitWorktree, DiffReviewMode) -> Void

  @State private var batchSelectionState = WorktreeBatchSelection()
  @State private var sortOrder = WorktreeSortOrder()
  @State private var columnWidths = WorktreeGridColumnWidths()
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text(
          L10n.plural(
            "table.linked_worktree_count",
            count: snapshot.repository.linkedWorktreeCount
          )
        )
        Text(
          L10n.format(
            "batch.selected_count",
            selectedBatchRemovalWorktrees.count
          )
        )
        .foregroundStyle(.secondary)

        Button {
          onBatchRemove(selectedBatchRemovalWorktrees)
        } label: {
          Label(batchRemovalButtonTitle, systemImage: "trash")
            .foregroundStyle(.red)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(.red)
        .disabled(
          selectedBatchRemovalWorktrees.isEmpty
            || isWorktreeActionDisabled
        )
        .help(L10n.string("action.batch_cleanup.help"))

        if let batchRemovalProgress {
          Label(
            L10n.format(
              "batch.progress",
              batchRemovalProgress.currentCount,
              batchRemovalProgress.totalCount
            ),
            systemImage: "trash"
          )
          .foregroundStyle(.secondary)
          .lineLimit(1)
        }

        Spacer()
        if let sharedGitAllocatedBytes {
          Label(
            L10n.format("table.shared_git_data", formattedBytes(sharedGitAllocatedBytes)),
            systemImage: "externaldrive"
          )
          .foregroundStyle(.secondary)
        } else {
          Label(L10n.string("table.calculating_shared_git"), systemImage: "externaldrive")
            .foregroundStyle(.secondary)
        }
        if isMeasuringDiskUsage {
          ProgressView()
            .controlSize(.small)
            .accessibilityLabel(L10n.string("table.calculating_disk_usage"))
        }
        if let diskUsageMeasuredAt {
          Text(
            L10n.format(
              "table.disk_usage_measured_at",
              formattedMeasurementDate(diskUsageMeasuredAt)
            )
          )
          .font(.caption)
          .foregroundStyle(.tertiary)
          .lineLimit(1)
        }
        Button(action: onRecalculateDiskUsage) {
          Label(
            L10n.string("action.recalculate_disk_usage.short"),
            systemImage: "arrow.clockwise"
          )
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isDiskUsageRefreshDisabled)
        .help(L10n.string("action.recalculate_disk_usage"))
      }
      .font(.callout)
      .padding(.horizontal)
      .padding(.vertical, 10)

      Divider()

      DefaultBranchSyncStatus(
        isSynchronizing: isSynchronizingDefaultBranch,
        error: defaultBranchSyncError
      )

      GeometryReader { geometry in
        ScrollView(.vertical) {
          HStack(alignment: .top, spacing: 0) {
            ScrollView(.horizontal) {
              VStack(spacing: 0) {
                WorktreeGridHeader(
                  columnWidths: $columnWidths,
                  selections: batchRemovalSelectableWorktrees.map {
                    headerSelection(for: $0)
                  },
                  isSelectionDisabled: isWorktreeActionDisabled
                    || batchRemovalSelectableIDs.isEmpty,
                  sortOrder: sortOrder,
                  isSortingDisabled: isRemovalInProgress,
                  onSort: { column in
                    sortOrder.toggle(column)
                    batchSelectionState.resetAnchor()
                  }
                )
                ForEach(Array(displayedWorktrees.enumerated()), id: \.element.id) {
                  index, worktree in
                  WorktreeGridRow(
                    columnWidths: columnWidths,
                    worktree: worktree,
                    agentProjects: agentProjectAssociations[worktree.id] ?? [],
                    allocatedBytes: worktreeAllocatedBytes[worktree.id],
                    isMeasuringDiskUsage: isMeasuringDiskUsage,
                    isSelectedForBatchRemoval: batchSelection(for: worktree),
                    isBatchSelectionEnabled: isBatchRemovable(worktree)
                      && !isWorktreeActionDisabled,
                    onReviewChanges: { onReview(worktree, .workspace) }
                  )
                  .background(rowBackground(at: index))
                  .overlay(alignment: .bottom) { Divider() }
                }
              }
              .frame(width: columnWidths.contentWidth, alignment: .leading)
            }
            .frame(
              width: max(0, geometry.size.width - actionWidth - 1),
              alignment: .leading
            )

            Divider()

            VStack(spacing: 0) {
              GridCell(width: actionWidth) {
                Text(L10n.string("column.actions"))
              }
              .font(.caption)
              .fontWeight(.medium)
              .foregroundStyle(.secondary)
              .frame(height: WorktreeGridMetrics.headerHeight)
              .background(.bar)

              ForEach(Array(displayedWorktrees.enumerated()), id: \.element.id) {
                index, worktree in
                actionRow(for: worktree)
                  .background(rowBackground(at: index))
                  .overlay(alignment: .bottom) { Divider() }
              }
            }
            .frame(width: actionWidth)
            .background(.background)
            .shadow(color: .black.opacity(0.08), radius: 3, x: -2)
          }
        }
      }
    }
    .navigationTitle(snapshot.repository.name)
    .onAppear {
      batchSelectionState.reset(defaultIDs: defaultBatchRemovalIDs)
    }
    .onChange(of: snapshot.repository.id) {
      batchSelectionState.reset(defaultIDs: defaultBatchRemovalIDs)
    }
    .onChange(of: batchRemovalSelectableIDs) { _, currentIDs in
      batchSelectionState.retain(currentIDs)
    }
    .onChange(of: defaultBatchRemovalIDs) { _, currentIDs in
      batchSelectionState.updateDefaults(currentIDs)
    }
  }

  private var actionWidth: CGFloat { WorktreeGridMetrics.actionWidth }

  private func actionRow(for worktree: GitWorktree) -> some View {
    WorktreeActionRow(
      worktree: worktree,
      isRemoving: removingWorktreeID == worktree.id,
      isRemovalInProgress: isWorktreeActionDisabled,
      onReview: { onReview(worktree, .comparison) },
      onMessage: onMessage,
      onError: onError,
      onRemove: onRemove,
      onPrune: onPrune
    )
  }

  private var displayedWorktrees: [GitWorktree] {
    sortOrder.sorted(snapshot.worktrees, allocatedBytes: worktreeAllocatedBytes)
  }

  private var defaultBatchRemovalWorktrees: [GitWorktree] {
    guard canAutomaticallySelectWorktrees else { return [] }
    return snapshot.worktrees.filter {
      isCleanable($0) && agentProjectAssociations[$0.id]?.isEmpty != false
    }
  }

  private var defaultBatchRemovalIDs: Set<GitWorktree.ID> {
    Set(defaultBatchRemovalWorktrees.map(\.id))
  }

  private var batchRemovalSelectableWorktrees: [GitWorktree] {
    displayedWorktrees.filter(isBatchRemovable)
  }

  private var batchRemovalSelectableIDs: Set<GitWorktree.ID> {
    Set(batchRemovalSelectableWorktrees.map(\.id))
  }

  private var selectedBatchRemovalWorktrees: [GitWorktree] {
    batchRemovalSelectableWorktrees.filter { batchSelectionState.selectedIDs.contains($0.id) }
  }

  private var batchRemovalButtonTitle: String {
    guard !selectedBatchRemovalWorktrees.isEmpty else {
      return L10n.string("action.batch_cleanup")
    }
    return L10n.plural(
      "batch.delete_button",
      count: selectedBatchRemovalWorktrees.count
    )
  }

  private var isRemovalInProgress: Bool {
    removingWorktreeID != nil || batchRemovalProgress != nil
  }

  private var isWorktreeActionDisabled: Bool {
    isRemovalInProgress || isLoadingSnapshot || isSynchronizingDefaultBranch
  }

  private func batchSelection(for worktree: GitWorktree) -> Binding<Bool> {
    Binding(
      get: { batchSelectionState.selectedIDs.contains(worktree.id) },
      set: { isSelected in
        batchSelectionState.set(
          worktree.id,
          selected: isSelected,
          extendingRange: (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(
            .shift),
          orderedSelectableIDs: batchRemovalSelectableWorktrees.map(\.id)
        )
      }
    )
  }

  private func headerSelection(for worktree: GitWorktree) -> Binding<Bool> {
    Binding(
      get: { batchSelectionState.selectedIDs.contains(worktree.id) },
      set: { batchSelectionState.setAll($0, selectableIDs: [worktree.id]) }
    )
  }

  private func isCleanable(_ worktree: GitWorktree) -> Bool {
    if worktree.canCleanUpRegistration {
      return true
    }
    if case .cleanable = worktree.cleanupRecommendation {
      return true
    }
    return false
  }

  private func isBatchRemovable(_ worktree: GitWorktree) -> Bool {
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

  private func rowBackground(at index: Int) -> Color {
    index.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.035)
  }
}

private struct DefaultBranchSyncStatus: View {
  let isSynchronizing: Bool
  let error: String?

  @ViewBuilder
  var body: some View {
    if isSynchronizing {
      HStack(spacing: 8) {
        ProgressView()
          .controlSize(.small)
        Text(L10n.string("default_branch.syncing"))
        Spacer()
      }
      .font(.callout)
      .foregroundStyle(.secondary)
      .padding(.horizontal)
      .padding(.vertical, 8)
      Divider()
    } else if let error {
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
        VStack(alignment: .leading, spacing: 2) {
          Text(L10n.string("default_branch.sync_failed"))
          Text(error)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(4)
            .textSelection(.enabled)
            .help(error)
        }
        Spacer()
      }
      .font(.callout)
      .padding(.horizontal)
      .padding(.vertical, 8)
      Divider()
    }
  }
}

private enum WorktreeGridMetrics {
  static let headerHeight: CGFloat = 30
  static let rowHeight: CGFloat = 56
  static let selectionWidth: CGFloat = 44
  static let actionWidth: CGFloat = 120
}

private struct WorktreeGridColumnWidths {
  var worktree: CGFloat = 260
  var status: CGFloat = 180
  var disk: CGFloat = 110
  var commitDate: CGFloat = 160
  var recommendation: CGFloat = 330
  var path: CGFloat = 420

  var contentWidth: CGFloat {
    WorktreeGridMetrics.selectionWidth + worktree + status + disk + commitDate
      + recommendation + path
  }
}

private struct WorktreeGridHeader: View {
  @Binding var columnWidths: WorktreeGridColumnWidths
  let selections: [Binding<Bool>]
  let isSelectionDisabled: Bool
  let sortOrder: WorktreeSortOrder
  let isSortingDisabled: Bool
  let onSort: (WorktreeSortColumn) -> Void

  var body: some View {
    HStack(spacing: 0) {
      GridCell(width: WorktreeGridMetrics.selectionWidth) {
        Toggle("", sources: selections, isOn: \.self)
          .labelsHidden()
          .clearDisabledCheckboxStyle()
          .disabled(isSelectionDisabled)
          .help(L10n.string("batch.select_all.help"))
          .accessibilityLabel(L10n.string("batch.select_all.label"))
      }
      columnHeader($columnWidths.worktree, minimumWidth: 140, titleKey: "column.branch") {
        sortButton(.branch)
      }
      columnHeader($columnWidths.status, minimumWidth: 120, titleKey: "column.status") {
        Text(L10n.string("column.status"))
      }
      columnHeader($columnWidths.disk, minimumWidth: 90, titleKey: "column.disk_usage") {
        sortButton(.diskUsage)
      }
      columnHeader($columnWidths.commitDate, minimumWidth: 120, titleKey: "column.last_commit") {
        sortButton(.commitDate)
      }
      columnHeader(
        $columnWidths.recommendation, minimumWidth: 180, titleKey: "column.recommendation"
      ) {
        Text(L10n.string("column.recommendation"))
      }
      columnHeader($columnWidths.path, minimumWidth: 160, titleKey: "column.path") {
        sortButton(.path)
      }
    }
    .font(.caption)
    .fontWeight(.medium)
    .foregroundStyle(.secondary)
    .frame(height: WorktreeGridMetrics.headerHeight)
    .background(.bar)
  }

  private func columnHeader<Content: View>(
    _ width: Binding<CGFloat>, minimumWidth: CGFloat, titleKey: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    GridCell(width: width.wrappedValue, content: content)
      .frame(height: WorktreeGridMetrics.headerHeight)
      .overlay(alignment: .trailing) {
        WorktreeColumnResizeHandle(
          width: width, minimumWidth: minimumWidth, titleKey: titleKey
        )
      }
  }

  private func sortButton(_ column: WorktreeSortColumn) -> some View {
    Button {
      onSort(column)
    } label: {
      HStack(spacing: 4) {
        Text(L10n.string(column.titleKey))
        if sortOrder.column == column {
          Image(systemName: sortOrder.ascending ? "chevron.up" : "chevron.down")
            .font(.system(size: 8, weight: .semibold))
            .accessibilityHidden(true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(isSortingDisabled)
    .help(L10n.format("sort.column.help", L10n.string(column.titleKey)))
    .accessibilityLabel(L10n.string(column.titleKey))
    .accessibilityValue(
      sortOrder.column == column
        ? L10n.string(sortOrder.ascending ? "sort.ascending" : "sort.descending") : ""
    )
    .accessibilityIdentifier("sort.\(column.rawValue)")
  }
}

private struct WorktreeColumnResizeHandle: View {
  @Binding var width: CGFloat
  let minimumWidth: CGFloat
  let titleKey: String

  @State private var dragStartWidth: CGFloat?

  var body: some View {
    Rectangle()
      .fill(Color(nsColor: .separatorColor))
      .frame(width: 1, height: 14)
      .frame(width: 8, height: WorktreeGridMetrics.headerHeight, alignment: .trailing)
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
          .onChanged { value in
            let startWidth = dragStartWidth ?? width
            dragStartWidth = startWidth
            width = max(minimumWidth, startWidth + value.translation.width)
          }
          .onEnded { _ in dragStartWidth = nil }
      )
      .onContinuousHover { phase in
        switch phase {
        case .active: NSCursor.resizeLeftRight.set()
        case .ended: NSCursor.arrow.set()
        }
      }
      .help(L10n.format("column.resize", L10n.string(titleKey)))
      .accessibilityElement()
      .accessibilityLabel(L10n.format("column.resize", L10n.string(titleKey)))
      .accessibilityValue("\(Int(width))")
      .accessibilityAdjustableAction { direction in
        switch direction {
        case .increment: width += 20
        case .decrement: width = max(minimumWidth, width - 20)
        @unknown default: break
        }
      }
  }
}

private struct WorktreeGridRow: View {
  let columnWidths: WorktreeGridColumnWidths
  let worktree: GitWorktree
  let agentProjects: [AgentProject]
  let allocatedBytes: Int64?
  let isMeasuringDiskUsage: Bool
  @Binding var isSelectedForBatchRemoval: Bool
  let isBatchSelectionEnabled: Bool
  let onReviewChanges: () -> Void

  var body: some View {
    HStack(spacing: 0) {
      GridCell(width: WorktreeGridMetrics.selectionWidth) {
        Toggle("", isOn: $isSelectedForBatchRemoval)
          .labelsHidden()
          .clearDisabledCheckboxStyle()
          .disabled(!isBatchSelectionEnabled)
          .accessibilityLabel(
            L10n.format(
              "batch.select_worktree.label",
              worktree.branch ?? "Detached HEAD"
            )
          )
      }
      GridCell(width: columnWidths.worktree) {
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 5) {
            Text(worktree.branch ?? "Detached HEAD")
              .fontWeight(.medium)
              .lineLimit(1)
            ForEach(AgentApplication.allCases, id: \.self) { application in
              let projects = agentProjects.filter { $0.application == application }
              if !projects.isEmpty {
                AgentProjectIcon(application: application, projects: projects)
              }
            }
          }
          if worktree.isMain {
            Text(L10n.string("worktree.main"))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }

      GridCell(width: columnWidths.status) {
        if worktree.status?.isClean == false, !worktree.isPrunable {
          Button(action: onReviewChanges) {
            HStack(spacing: 6) {
              statusLabel.lineLimit(1)
              Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
          }
          .buttonStyle(.borderless)
          .help(statusReviewHelp)
        } else {
          statusLabel
        }
      }

      GridCell(width: columnWidths.disk) {
        DiskUsageLabel(
          allocatedBytes: allocatedBytes,
          isMeasuring: isMeasuringDiskUsage
        )
      }

      GridCell(width: columnWidths.commitDate) {
        if let date = worktree.commitDate {
          Text(date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute()))
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .help(
              L10n.string("table.last_commit.help") + "\n"
                + date.formatted(date: .complete, time: .complete)
            )
        } else {
          Text("—")
            .foregroundStyle(.tertiary)
        }
      }

      GridCell(width: columnWidths.recommendation) {
        RecommendationLabel(worktree: worktree)
      }

      GridCell(width: columnWidths.path) {
        Text(worktree.path.path)
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .textSelection(.enabled)
          .help(worktree.path.path)
      }
    }
    .frame(height: WorktreeGridMetrics.rowHeight)
  }

  private var statusReviewHelp: String {
    let action = L10n.string("diff.review_workspace")
    guard let local = worktree.localChanges else { return action }
    return action + "\n"
      + L10n.format(
        "status.compared_to_target", local.target,
        local.matchingFileCount, local.differingFileCount, local.unverifiedFileCount)
  }

  private var statusLabel: some View {
    StatusLabel(
      status: worktree.status, isLocked: worktree.isLocked,
      isPrunable: worktree.isPrunable, localChanges: worktree.localChanges)
  }

}

private struct GridCell<Content: View>: View {
  let width: CGFloat
  @ViewBuilder let content: Content

  var body: some View {
    content
      .lineLimit(1)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 10)
      .frame(width: width, alignment: .leading)
      .clipped()
  }
}

private struct WorktreeActionRow: View {
  let worktree: GitWorktree
  let isRemoving: Bool
  let isRemovalInProgress: Bool
  let onReview: () -> Void
  let onMessage: (String) -> Void
  let onError: (String) -> Void
  let onRemove: (GitWorktree) -> Void
  let onPrune: (GitWorktree) -> Void

  var body: some View {
    HStack(spacing: 12) {
      Button(action: onReview) {
        DiffFileIcon().foregroundStyle(.primary).frame(width: 24, height: 24)
      }
      .buttonStyle(.plain)
      .help(L10n.string("diff.review"))
      .accessibilityLabel(L10n.format("diff.review_worktree", worktree.branch ?? "Detached HEAD"))
      .disabled(worktree.isPrunable || isRemovalInProgress)

      PathActionMenu(
        path: worktree.path,
        onMessage: onMessage,
        onError: onError
      )
      .frame(width: 24, height: 24)

      if isRemoving {
        ProgressView()
          .controlSize(.small)
          .frame(width: 24, height: 24)
      } else if worktree.isPrunable, !worktree.isLocked {
        Button {
          onPrune(worktree)
        } label: {
          WorktreeActionIcon(systemName: "eraser", pointSize: 14)
            .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .disabled(isRemovalInProgress)
        .help(L10n.string("action.prune_registration.help"))
        .accessibilityLabel(L10n.string("action.prune_registration"))
      } else if worktree.cleanupRecommendation.removalKind != nil {
        Button {
          onRemove(worktree)
        } label: {
          WorktreeActionIcon(systemName: "trash", pointSize: 13)
            .foregroundStyle(removalNeedsReview ? .secondary : .primary)
        }
        .buttonStyle(.plain)
        .disabled(isRemovalInProgress)
        .help(removalHelp)
        .accessibilityLabel(L10n.string("action.delete"))
      } else {
        Color.clear.frame(width: 24, height: 24)
      }
    }
    .frame(
      width: WorktreeGridMetrics.actionWidth,
      height: WorktreeGridMetrics.rowHeight
    )
  }

  private var removalHelp: String {
    if case .unmerged = worktree.cleanupRecommendation.removalKind {
      L10n.string("action.delete.unmerged_help")
    } else {
      L10n.string("action.delete.help")
    }
  }

  private var removalNeedsReview: Bool {
    if case .unmerged = worktree.cleanupRecommendation.removalKind {
      true
    } else {
      false
    }
  }
}

private struct PathActionMenu: View {
  let path: URL
  let onMessage: (String) -> Void
  let onError: (String) -> Void

  private let service = OpenTargetService()

  var body: some View {
    Menu {
      Button {
        service.copyPath(path)
        onMessage(L10n.string("action.path_copied"))
      } label: {
        Label(L10n.string("action.copy_path"), systemImage: "doc.on.doc")
      }

      Divider()

      ForEach(service.availableTargets()) { target in
        Button {
          Task {
            do {
              try await service.open(path, with: target)
            } catch {
              onError(error.localizedDescription)
            }
          }
        } label: {
          Label {
            Text(L10n.format("action.open_with", target.label))
          } icon: {
            Image(nsImage: target.icon)
          }
        }
      }
    } label: {
      WorktreeActionIcon(systemName: "ellipsis.circle", pointSize: 17)
        .foregroundStyle(.primary)
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help(L10n.string("action.path_menu.help"))
    .accessibilityLabel(L10n.string("action.path_menu.label"))
  }
}

private struct WorktreeActionIcon: View {
  let systemName: String
  var pointSize: CGFloat = 15

  var body: some View {
    Image(systemName: systemName)
      .font(.system(size: pointSize, weight: .regular))
      .symbolRenderingMode(.monochrome)
      .frame(width: 24, height: 24)
  }
}

private struct DiskUsageLabel: View {
  private static let largeWorktreeThreshold: Int64 = 5_000_000_000

  let allocatedBytes: Int64?
  let isMeasuring: Bool

  var body: some View {
    if let allocatedBytes {
      HStack(spacing: 6) {
        Text(formattedBytes(allocatedBytes))
          .foregroundStyle(
            allocatedBytes >= Self.largeWorktreeThreshold ? Color.orange : Color.secondary
          )
          .help(
            allocatedBytes >= Self.largeWorktreeThreshold ? L10n.string("disk.large_help") : ""
          )
        if isMeasuring {
          ProgressView()
            .controlSize(.small)
            .accessibilityLabel(L10n.string("table.calculating_disk_usage"))
        }
      }
    } else if isMeasuring {
      ProgressView()
        .controlSize(.small)
        .accessibilityLabel(L10n.string("table.calculating_disk_usage"))
    } else {
      Text("—")
        .foregroundStyle(.tertiary)
    }
  }
}

private func formattedMeasurementDate(_ date: Date) -> String {
  date.formatted(
    .dateTime
      .month(.abbreviated)
      .day()
      .hour()
      .minute()
  )
}

private struct StatusLabel: View {
  let status: WorktreeStatus?
  let isLocked: Bool
  let isPrunable: Bool
  let localChanges: LocalChangesComparison?

  var body: some View {
    if isPrunable {
      Label(L10n.string("status.stale_registration"), systemImage: "questionmark.folder.fill")
        .foregroundStyle(.red)
    } else if isLocked {
      Label(L10n.string("status.locked"), systemImage: "lock.fill")
        .foregroundStyle(.orange)
    } else if status?.isClean == true {
      Label(L10n.string("status.clean"), systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green)
    } else if status != nil {
      Label(summary, systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .help(comparisonHelp)
    }
  }

  private var summary: String {
    guard let status else { return L10n.string("status.unavailable") }
    let count =
      status.stagedFileCount
      + status.modifiedFileCount
      + status.untrackedFileCount
      + status.conflictedFileCount
    return L10n.plural("status.change_count", count: count)
  }

  private var comparisonHelp: String {
    guard let localChanges else { return summary }
    return L10n.format(
      "status.compared_to_target", localChanges.target, localChanges.matchingFileCount,
      localChanges.differingFileCount, localChanges.unverifiedFileCount)
  }
}

private struct RecommendationLabel: View {
  let worktree: GitWorktree

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Label(presentation.title, systemImage: presentation.systemImage)
        .font(.callout.weight(.medium))
        .foregroundStyle(presentation.tint)
        .lineLimit(1)

      if let detail = presentation.detail {
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .padding(.leading, 21)
      }
    }
    .help(presentation.help)
  }

  private var presentation: RecommendationPresentation {
    switch worktree.cleanupRecommendation {
    case .protectedMainWorktree:
      RecommendationPresentation(
        title: L10n.string("recommendation.keep_main"),
        detail: nil,
        systemImage: "shield.fill",
        tint: .secondary
      )
    case .blocked(let reasons):
      blockedPresentation(reasons)
    case .needsReview(let reason):
      reviewPresentation(reason)
    case .cleanable(let target):
      RecommendationPresentation(
        title: L10n.format("recommendation.cleanable", target),
        detail: mergeDetail,
        systemImage: "trash.circle.fill",
        tint: .green
      )
    }
  }

  private var mergeDetail: String {
    if let local = worktree.localChanges, local.isFullySavedOnTarget {
      return L10n.format("diff.saved_on_target", local.target)
    }
    if case .matchingChanges(_, let commit) = worktree.mergeEvidence {
      return L10n.format("recommendation.matching_changes.detail", String(commit.prefix(8)))
    }
    return L10n.string("recommendation.cleanable.detail")
  }

  private func blockedPresentation(_ reasons: [CleanupBlocker]) -> RecommendationPresentation {
    if reasons.contains(where: {
      if case .missing = $0 { true } else { false }
    }) {
      if reasons.contains(where: {
        if case .locked = $0 { true } else { false }
      }) {
        return RecommendationPresentation(
          title: L10n.string("recommendation.missing_path_locked"),
          detail: L10n.string("recommendation.missing_path_locked.detail"),
          systemImage: "lock.fill",
          tint: .orange
        )
      }
      return RecommendationPresentation(
        title: L10n.string("recommendation.missing_path"),
        detail: L10n.string("recommendation.missing_path.detail"),
        systemImage: "eraser.fill",
        tint: .green
      )
    }
    if reasons.contains(.uncommittedChanges) {
      return RecommendationPresentation(
        title: worktree.mergeEvidence.map {
          L10n.format("recommendation.merged_with_changes", $0.target)
        } ?? L10n.string("recommendation.uncommitted"),
        detail: L10n.string("recommendation.uncommitted.detail"),
        systemImage: "xmark.octagon.fill",
        tint: .red
      )
    }
    if case .locked(let reason) = reasons.first {
      return RecommendationPresentation(
        title: L10n.string("recommendation.locked"),
        detail: reason.map { L10n.format("recommendation.locked_reason", $0) }
          ?? L10n.string("recommendation.locked.detail"),
        systemImage: "lock.fill",
        tint: .orange
      )
    }
    return RecommendationPresentation(
      title: L10n.string("recommendation.blocked"),
      detail: nil,
      systemImage: "xmark.octagon.fill",
      tint: .red
    )
  }

  private func reviewPresentation(_ reason: CleanupReviewReason) -> RecommendationPresentation {
    switch reason {
    case .cleanupTargetUnavailable:
      RecommendationPresentation(
        title: L10n.string("recommendation.cleanup_target_unavailable"),
        detail: L10n.string("recommendation.cleanup_target_unavailable.detail"),
        systemImage: "questionmark.circle.fill",
        tint: .orange
      )
    case .notMerged(let target, let preservingBranch):
      RecommendationPresentation(
        title: L10n.format("recommendation.not_merged", target),
        detail: L10n.format("recommendation.not_merged.detail", preservingBranch),
        systemImage: "exclamationmark.triangle.fill",
        tint: .orange
      )
    case .detachedHeadNotMerged(let target):
      RecommendationPresentation(
        title: L10n.format("recommendation.detached_not_merged", target),
        detail: L10n.string("recommendation.detached_not_merged.detail"),
        systemImage: "xmark.octagon.fill",
        tint: .red
      )
    case .detachedHeadWithoutPreservingBranch(let target):
      RecommendationPresentation(
        title: L10n.format("recommendation.merged_detached", target),
        detail: L10n.string("recommendation.detached_not_merged.detail"),
        systemImage: "xmark.octagon.fill",
        tint: .red
      )
    }
  }
}

private struct RecommendationPresentation {
  let title: String
  let detail: String?
  let systemImage: String
  let tint: Color

  var help: String {
    [title, detail].compactMap { $0 }.joined(separator: ". ")
  }
}

private func formattedBytes(_ bytes: Int64) -> String {
  ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private enum WorktreeRemovalKind {
  case merged(target: String)
  case unmerged(target: String, preservingBranch: String)
}

extension CleanupRecommendation {
  fileprivate var removalKind: WorktreeRemovalKind? {
    switch self {
    case .cleanable(let target):
      .merged(target: target)
    case .needsReview(reason: .notMerged(let target, let preservingBranch)):
      .unmerged(target: target, preservingBranch: preservingBranch)
    default:
      nil
    }
  }
}
