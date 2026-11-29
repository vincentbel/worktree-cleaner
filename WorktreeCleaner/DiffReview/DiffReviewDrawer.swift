import SwiftUI
import WorktreeCore

struct DiffReviewPresentation: Identifiable {
  let worktree: GitWorktree
  let mode: DiffReviewMode
  var id: URL { worktree.id }
}

struct DiffReviewOverlay: View {
  @State private var state: DiffReviewState
  let onChanges: () async -> Void
  let onClose: () -> Void

  init(
    presentation: DiffReviewPresentation, onChanges: @escaping () async -> Void,
    onClose: @escaping () -> Void
  ) {
    _state = State(
      initialValue: DiffReviewState(worktree: presentation.worktree, mode: presentation.mode))
    self.onChanges = onChanges
    self.onClose = onClose
  }

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .trailing) {
        Color.black.opacity(0.22)
          .contentShape(Rectangle()).onTapGesture { if !state.isDiscarding { onClose() } }
          .accessibilityHidden(true)
        DiffReviewDrawer(state: state, onChanges: onChanges, onClose: onClose)
          .frame(width: geometry.size.width * 0.9, height: geometry.size.height)
          .background(Color(nsColor: .textBackgroundColor))
          .overlay(alignment: .leading) {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
          }
          .transition(.move(edge: .trailing))
      }
    }
  }
}

private struct DiffReviewDrawer: View {
  @Bindable var state: DiffReviewState
  @State private var browserWidth: CGFloat = 300
  @State private var dragWidth: CGFloat?
  @State private var viewerError: String?
  let onChanges: () async -> Void
  let onClose: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      GeometryReader { geometry in
        HStack(spacing: 0) {
          Group {
            if state.isLoading && state.comparison == nil {
              ProgressView()
            } else if let error = state.error {
              message(error)
            } else if state.groups.isEmpty {
              message(L10n.string("diff.target_unavailable"))
            } else {
              VStack(spacing: 0) {
                fileTreeToolbar
                Divider()
                if state.isFileTreeLimited {
                  Text(L10n.format("diff.file_tree_limit", DiffReviewState.fileTreeLimit))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                  Divider()
                }
                DiffFileTree(state: state)
                  .disabled(state.isBusy)
              }
            }
          }
          .frame(width: min(browserWidth, geometry.size.width * 0.46))
          .frame(maxHeight: .infinity)
          .background(Color(nsColor: .textBackgroundColor))
          Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
            .overlay {
              Color.clear.frame(width: 7).contentShape(Rectangle())
                .gesture(
                  DragGesture().onChanged { value in
                    if dragWidth == nil { dragWidth = browserWidth }
                    browserWidth = min(
                      max(210, (dragWidth ?? browserWidth) + value.translation.width),
                      geometry.size.width * 0.46)
                  }.onEnded { _ in dragWidth = nil })
            }
          codePane.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
    .task(id: state.refreshID) { await state.load() }
    .task(id: state.patchKey) {
      viewerError = nil
      await state.loadPatch()
    }
    .onChange(of: state.mode) { state.showAllContext = false }
    .sheet(item: $state.pendingDiscard) { plan in
      DiffDiscardConfirmation(
        plan: plan, selection: state.discardSelection,
        worktreeName: state.worktree.branch ?? state.worktree.path.lastPathComponent,
        otherVersion: state.alternateDiscardVersion,
        onReviewOther: { version in
          state.pendingDiscard = nil
          if let selection = state.discardSelection {
            state.reviewUncommitted(selection.file, version: version)
          }
        },
        onDiscard: {
          Task { await state.discard(plan, onChanges: onChanges) }
        })
    }
    .alert(
      L10n.string("alert.operation_failed"),
      isPresented: Binding(
        get: { state.discardError != nil }, set: { if !$0 { state.discardError = nil } }
      )
    ) {
      Button(L10n.string("common.ok"), role: .cancel) {}
    } message: {
      Text(state.discardError ?? "")
    }
  }

  private var header: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
        Text(state.worktree.branch ?? "Detached HEAD").foregroundStyle(.primary).font(
          .system(size: 14, weight: .semibold)
        )
        .lineLimit(1)
        Spacer(minLength: 4)
        if state.isPreparingDiscard || state.isDiscarding {
          ProgressView().controlSize(.small).frame(width: 28, height: 28)
            .accessibilityLabel(
              L10n.string(state.isDiscarding ? "discard.in_progress" : "discard.preparing"))
        }
        Button {
          state.refreshID = UUID()
        } label: {
          Image(systemName: "arrow.clockwise").frame(width: 28, height: 28)
        }.help(L10n.string("toolbar.refresh")).disabled(state.isBusy)
        Button(action: onClose) {
          Image(systemName: "xmark").frame(width: 28, height: 28)
        }.help(L10n.string("diff.close")).accessibilityLabel(L10n.string("diff.close"))
          .keyboardShortcut(.escape, modifiers: [])
          .disabled(state.isDiscarding)
      }
      .buttonStyle(.plain).foregroundStyle(.secondary)
      .frame(height: 43).padding(.horizontal, 16)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 16) {
          modeTabs
          Spacer(minLength: 16)
          displayControls
        }.frame(height: 38)
        VStack(alignment: .leading, spacing: 0) {
          modeTabs.frame(height: 36)
          HStack {
            Spacer(minLength: 0)
            displayControls
          }.frame(height: 34)
        }
      }.padding(.horizontal, 16)
    }.background(Color(nsColor: .controlBackgroundColor))
  }

  private var fileTreeToolbar: some View {
    HStack(spacing: 8) {
      if state.mode == .workspace, let group = state.groups.first {
        Text(L10n.format("diff.file_count", group.files.count)).foregroundStyle(.secondary)
        DiffLineStats(additions: group.additions, deletions: group.deletions)
          .font(.system(size: 10))
      } else {
        Text(L10n.string("diff.files")).foregroundStyle(.secondary)
      }
      Spacer(minLength: 4)
      Button {
        Task { await state.prepareDiscard() }
      } label: {
        Label(L10n.string("discard.all_short"), systemImage: "arrow.uturn.backward")
      }.buttonStyle(.borderless)
        .help(L10n.string("discard.all_action"))
        .accessibilityLabel(L10n.string("discard.all_action"))
        .disabled(state.uncommittedPaths.isEmpty || state.isBusy)
    }.font(.system(size: 11)).frame(height: 32).padding(.horizontal, 12)
  }

  private var modeTabs: some View {
    HStack(spacing: 20) {
      ForEach(DiffReviewMode.allCases, id: \.self) { mode in
        Button {
          state.mode = mode
        } label: {
          Text(mode.title).font(
            .system(size: 13, weight: mode == state.mode ? .semibold : .regular)
          )
          .foregroundStyle(mode == state.mode ? Color.primary : .secondary)
          .fixedSize(horizontal: true, vertical: false)
          .frame(maxHeight: .infinity).contentShape(Rectangle())
          .overlay(alignment: .bottom) {
            if mode == state.mode { Rectangle().fill(Color.accentColor).frame(height: 2) }
          }
        }.buttonStyle(.plain).accessibilityAddTraits(mode == state.mode ? .isSelected : [])
          .disabled(state.isPreparingDiscard || state.isDiscarding)
      }
    }.fixedSize(horizontal: true, vertical: false)
  }

  private var displayControls: some View {
    HStack(spacing: 12) {
      if state.mode == .comparison, let target = state.comparison?.targetName {
        Text(L10n.format("diff.comparing_target", target)).font(.system(size: 11))
          .foregroundStyle(.secondary)
          .padding(.trailing, 4)
      }
      Picker(L10n.string("diff.layout"), selection: $state.splitDiff) {
        Text(L10n.string("diff.layout.unified")).tag(false)
        Text(L10n.string("diff.layout.split")).tag(true)
      }
      .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
      Toggle(L10n.string("diff.wrap_lines"), isOn: $state.wrapLines)
        .toggleStyle(.checkbox).controlSize(.small)
    }.font(.system(size: 12)).fixedSize()
  }

  private var codePane: some View {
    VStack(spacing: 0) {
      if let selection = state.selection, let displayedFile = state.displayedFile {
        HStack(spacing: 12) {
          Text(selection.file.path).font(.system(size: 12, weight: .medium, design: .monospaced))
            .lineLimit(1).truncationMode(.middle)
            .help(selection.file.path + "\n" + state.endpoints(for: selection.scope))
          if selection.scope == .uncommitted, selection.version == .staged,
            state.fileVersions?.availableVersions.count == 1
          {
            Text(L10n.string("diff.version.staged")).font(.system(size: 11)).foregroundStyle(
              .secondary)
          }
          Spacer(minLength: 4)
          if !displayedFile.isBinary {
            DiffLineStats(additions: displayedFile.additions, deletions: displayedFile.deletions)
              .font(.system(size: 11))
          }
          if state.canDiscard(selection) {
            Button(role: .destructive) {
              Task { await state.prepareDiscard(for: selection) }
            } label: {
              Image(systemName: "arrow.uturn.backward").frame(width: 28, height: 28)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary)
              .help(L10n.string("discard.file_action")).accessibilityLabel(
                L10n.string("discard.file_action")
              )
              .disabled(state.isBusy || state.isLoadingPatch)
          }
          fileActions(for: selection).disabled(state.isBusy)
        }
        .padding(.horizontal, 16).frame(height: 36)
        Divider()
        if let versions = state.fileVersions, versions.availableVersions.count > 1 {
          HStack {
            Picker(
              L10n.string("diff.version"),
              selection: Binding(
                get: { selection.version ?? versions.defaultVersion },
                set: { state.selectVersion($0) }
              )
            ) {
              ForEach(versions.availableVersions, id: \.self) { version in
                Text(L10n.string("diff.version.\(version.rawValue)")).tag(version)
              }
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
              .disabled(state.isBusy)
            Spacer(minLength: 0)
          }.padding(.horizontal, 16).frame(height: 34)
          Divider()
        }
        if state.isLoadingPatch {
          ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = state.patchError ?? viewerError {
          message(error)
        } else if let patch = state.patch {
          if patch.isBinary {
            message(L10n.string("diff.binary"))
          } else if patch.text.isEmpty {
            message(L10n.string("diff.no_text_changes"))
          } else if !patch.text.contains("\n@@") {
            message(L10n.string("diff.metadata_only"))
          } else {
            DiffReviewWebView(
              state: state, patch: patch, selection: selection,
              split: state.splitDiff, wrap: state.wrapLines, showContext: state.showAllContext
            ) { viewerError = $0 }
          }
        } else {
          message(L10n.string("diff.no_changes"))
        }
      } else {
        message(
          state.mode == .comparison
            ? L10n.string("diff.no_ahead_changes") : L10n.string("diff.no_changes"))
      }
    }
  }

  private func fileActions(for selection: DiffFileSelection) -> some View {
    Menu {
      Button {
        OpenTargetService().copyPath(state.worktree.path.appending(path: selection.file.path))
      } label: {
        Label(L10n.string("action.copy_path"), systemImage: "doc.on.doc")
      }
      Divider()
      Button(
        L10n.string(state.showAllContext ? "diff.changed_lines_only" : "diff.expand_file")
      ) {
        state.showAllContext.toggle()
      }
      .disabled(
        state.isLoadingPatch || state.contextError != nil || state.patch?.isBinary != false
          || state.patch?.text.contains("\n@@") != true
      )
      .help(state.contextError ?? "")
      if state.mode == .comparison && state.hasUncommittedChanges(selection.file) {
        Divider()
        Button(L10n.string("diff.review_workspace")) { state.reviewUncommitted(selection.file) }
      }
    } label: {
      Image(systemName: "ellipsis").frame(width: 28, height: 28).contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    .help(L10n.string("diff.file_actions")).accessibilityLabel(L10n.string("diff.file_actions"))
  }

  private func message(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
      .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
