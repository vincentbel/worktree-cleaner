import AppKit
import SwiftUI
import WorktreeCore

private final class DiffTreeItem: NSObject {
  let id: String
  let name: String
  let scope: WorktreeDiffScope
  let file: WorktreeFileChange?
  var group: WorktreeDiffGroup?
  var children: [DiffTreeItem]
  var isGroup: Bool { group != nil }
  var hasCommitSummary: Bool { isGroup && (scope == .ahead || scope == .behind) }

  init(
    id: String, name: String, scope: WorktreeDiffScope, file: WorktreeFileChange? = nil,
    group: WorktreeDiffGroup? = nil, children: [DiffTreeItem] = []
  ) {
    self.id = id
    self.name = name
    self.scope = scope
    self.file = file
    self.group = group
    self.children = children
  }

  static func roots(_ groups: [WorktreeDiffGroup]) -> [DiffTreeItem] {
    groups.flatMap { group -> [DiffTreeItem] in
      let children = folders(
        Array(group.files.prefix(DiffReviewState.fileTreeLimit)), scope: group.scope)
      if group.scope == .uncommitted { return children }
      return [
        DiffTreeItem(
          id: group.scope.rawValue, name: group.scope.title, scope: group.scope,
          group: group, children: children)
      ]
    }
  }

  private static func folders(
    _ files: [WorktreeFileChange], scope: WorktreeDiffScope,
    prefix: String = ""
  ) -> [DiffTreeItem] {
    var leaves: [DiffTreeItem] = []
    var directories: [String: [WorktreeFileChange]] = [:]
    for file in files {
      let relative = file.path.dropFirst(prefix.count)
      let parts = relative.split(separator: "/", maxSplits: 1)
      guard let name = parts.first.map(String.init) else { continue }
      if parts.count == 1 {
        leaves.append(
          DiffTreeItem(
            id: scope.rawValue + ":" + file.path, name: name,
            scope: scope, file: file))
      } else {
        directories[name, default: []].append(file)
      }
    }
    let branches = directories.map { name, children in
      let path = prefix + name + "/"
      var nested = folders(children, scope: scope, prefix: path)
      var label = name
      var id = scope.rawValue + ":" + path
      while nested.count == 1, let child = nested.first, child.file == nil {
        label += "/" + child.name
        id = child.id
        nested = child.children
      }
      return DiffTreeItem(id: id, name: label, scope: scope, children: nested)
    }
    let byName: (DiffTreeItem, DiffTreeItem) -> Bool = {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
    return branches.sorted(by: byName) + leaves.sorted(by: byName)
  }
}

private final class DiffOutlineView: NSOutlineView {
  var allowsInteraction = true
  override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
    var frame = super.frameOfCell(atColumn: column, row: row)
    if !frame.isEmpty {
      frame.origin.x += 8
      frame.size.width = max(0, frame.width - 8)
    }
    return frame
  }

  override func frameOfOutlineCell(atRow row: Int) -> NSRect {
    let frame = super.frameOfOutlineCell(atRow: row)
    guard !frame.isEmpty else { return frame }
    // Align the disclosure with the title in a two-line group heading.
    let offset: CGFloat = (item(atRow: row) as? DiffTreeItem)?.hasCommitSummary == true ? -8 : 0
    return frame.offsetBy(dx: 8, dy: offset)
  }

  override func mouseDown(with event: NSEvent) {
    guard allowsInteraction else { return }
    let row = row(at: convert(event.locationInWindow, from: nil))
    guard row >= 0, let item = item(atRow: row), isExpandable(item) else {
      super.mouseDown(with: event)
      return
    }
    window?.makeFirstResponder(self)
    guard event.clickCount == 1,
      let rowView = rowView(atRow: row, makeIfNecessary: false),
      let disclosure = rowView.subviews.first(where: {
        $0.identifier == NSOutlineView.disclosureButtonIdentifier
      }) as? NSButton
    else { return }
    disclosure.performClick(self)
  }
}

struct DiffFileTree: NSViewRepresentable {
  @Bindable var state: DiffReviewState

  func makeCoordinator() -> Coordinator { Coordinator(state: state) }

  func makeNSView(context: Context) -> NSScrollView {
    let outline = DiffOutlineView()
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("files"))
    outline.addTableColumn(column)
    outline.outlineTableColumn = column
    outline.headerView = nil
    outline.rowHeight = 26
    outline.intercellSpacing = NSSize(width: 0, height: 0)
    outline.style = .fullWidth
    outline.indentationPerLevel = 14
    outline.backgroundColor = .textBackgroundColor
    outline.usesAlternatingRowBackgroundColors = false
    outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
    outline.dataSource = context.coordinator
    outline.delegate = context.coordinator
    let menu = NSMenu()
    menu.delegate = context.coordinator
    outline.menu = menu
    outline.allowsEmptySelection = true
    outline.setAccessibilityLabel(L10n.string("diff.file_tree"))
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
    scroll.documentView = outline
    context.coordinator.outline = outline
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    context.coordinator.update(state)
  }

  @MainActor
  final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate
  {
    var state: DiffReviewState
    weak var outline: NSOutlineView?
    private var roots: [DiffTreeItem] = []
    private var lastGroups: [WorktreeDiffGroup] = []
    private var lastMode: DiffReviewMode?
    private var lastSelectionID: String?
    private var updating = false
    private var contextSelection: DiffFileSelection?

    init(state: DiffReviewState) { self.state = state }

    func update(_ state: DiffReviewState) {
      self.state = state
      guard let outline else { return }
      (outline as? DiffOutlineView)?.allowsInteraction = !state.isBusy
      updating = true
      defer { updating = false }
      if lastGroups != state.groups || lastMode != state.mode {
        let sameMode = lastMode == state.mode
        let origin = outline.enclosingScrollView?.contentView.bounds.origin
        let expanded = sameMode ? expandedItems() : state.expandedIDs[state.mode]
        lastGroups = state.groups
        lastMode = state.mode
        roots = DiffTreeItem.roots(state.groups)
        outline.reloadData()
        if let expanded {
          visit(roots) { if expanded.contains($0.id) { outline.expandItem($0) } }
        } else {
          for item in roots
          where item.scope == .ahead || item.scope == .uncommitted {
            outline.expandItem(item, expandChildren: true)
          }
        }
        if sameMode, let origin, let scroll = outline.enclosingScrollView {
          scroll.contentView.scroll(to: origin)
          scroll.reflectScrolledClipView(scroll.contentView)
        }
        var order: [DiffFileSelection] = []
        visit(roots) {
          if let file = $0.file { order.append(DiffFileSelection(scope: $0.scope, file: file)) }
        }
        state.reviewOrder = order
      }
      if let id = state.selection?.id {
        let selectionChanged = lastSelectionID != id
        lastSelectionID = id
        var target: DiffTreeItem?
        visit(roots) { if $0.id == id { target = $0 } }
        if let target {
          if selectionChanged {
            var ancestors: [Any] = []
            var parent = outline.parent(forItem: target)
            while let item = parent {
              ancestors.append(item)
              parent = outline.parent(forItem: item)
            }
            for ancestor in ancestors.reversed() { outline.expandItem(ancestor) }
          }
          if outline.row(forItem: target) >= 0 {
            outline.selectRowIndexes(
              IndexSet(integer: outline.row(forItem: target)), byExtendingSelection: false)
          }
        }
      } else {
        lastSelectionID = nil
        outline.deselectAll(nil)
      }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
      (item as? DiffTreeItem)?.children.count ?? roots.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
      ((item as? DiffTreeItem)?.children ?? roots)[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
      guard let item = item as? DiffTreeItem else { return false }
      return item.file == nil
    }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
      !state.isBusy && (item as? DiffTreeItem)?.file != nil
    }
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
      guard let item = item as? DiffTreeItem, item.isGroup else { return 26 }
      return item.hasCommitSummary ? 44 : 32
    }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any)
      -> NSView?
    {
      guard let item = item as? DiffTreeItem else { return nil }
      return NSHostingView(rootView: DiffTreeRow(item: item, state: state))
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
      guard !updating, !state.isBusy, let outline,
        let item = outline.item(atRow: outline.selectedRow) as? DiffTreeItem, let file = item.file
      else { return }
      state.select(DiffFileSelection(scope: item.scope, file: file))
    }
    func outlineViewItemDidExpand(_ notification: Notification) { saveExpansion() }
    func outlineViewItemDidCollapse(_ notification: Notification) { saveExpansion() }

    func menuNeedsUpdate(_ menu: NSMenu) {
      menu.removeAllItems()
      contextSelection = nil
      guard !state.isBusy, let outline,
        let item = outline.item(atRow: outline.clickedRow) as? DiffTreeItem, let file = item.file
      else { return }
      let selection = DiffFileSelection(scope: item.scope, file: file)
      contextSelection = selection
      state.select(selection)
      let copy = NSMenuItem(
        title: L10n.string("action.copy_path"), action: #selector(copyPath), keyEquivalent: "")
      copy.target = self
      menu.addItem(copy)
      if state.canDiscard(selection) {
        menu.addItem(.separator())
        let action = NSMenuItem(
          title: L10n.string("discard.file_action"),
          action: #selector(discardFile), keyEquivalent: "")
        action.target = self
        menu.addItem(action)
      }
    }

    @objc private func copyPath() {
      guard let selection = contextSelection else { return }
      OpenTargetService().copyPath(state.worktree.path.appending(path: selection.file.path))
    }

    @objc private func discardFile() {
      guard let selection = contextSelection else { return }
      Task { await state.prepareDiscard(for: selection) }
    }

    private func saveExpansion() {
      guard !updating else { return }
      state.expandedIDs[state.mode] = expandedItems()
    }
    private func expandedItems() -> Set<String> {
      var result: Set<String> = []
      visit(roots) { if outline?.isItemExpanded($0) == true { result.insert($0.id) } }
      return result
    }
    private func visit(_ nodes: [DiffTreeItem], _ action: (DiffTreeItem) -> Void) {
      for node in nodes {
        action(node)
        visit(node.children, action)
      }
    }
  }
}

private struct DiffTreeRow: View {
  let item: DiffTreeItem
  @Bindable var state: DiffReviewState
  @State private var isHovered = false

  var body: some View {
    Group {
      if let group = item.group {
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 8) {
            Text(item.name).fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            Text(L10n.format("diff.file_count", group.files.count)).foregroundStyle(.secondary)
              .fixedSize()
            DiffLineStats(additions: group.additions, deletions: group.deletions)
              .font(.system(size: 10))
          }
          if item.hasCommitSummary {
            HStack(spacing: 5) {
              Text(L10n.format("diff.commit_count", group.commitCount)).foregroundStyle(.secondary)
              if group.scope == .ahead {
                let count = group.files.count { state.hasUncommittedChanges($0) }
                if count > 0 {
                  Text(L10n.format("diff.includes_uncommitted", count)).foregroundStyle(.secondary)
                }
              }
            }.font(.system(size: 10)).lineLimit(1)
          }
        }.font(.system(size: 11))
      } else {
        HStack(spacing: 6) {
          Image(systemName: item.file == nil ? "folder.fill" : "doc.text")
            .foregroundStyle(.secondary).frame(width: 15)
          Text(item.name).lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 4)
          if let file = item.file {
            let selection = DiffFileSelection(scope: item.scope, file: file)
            if state.canDiscard(selection) {
              let visible = isHovered || state.selection?.id == item.id
              Button {
                Task { await state.prepareDiscard(for: selection) }
              } label: {
                Image(systemName: "arrow.uturn.backward")
                  .font(.system(size: 11)).frame(width: 22, height: 22)
                  .contentShape(Rectangle())
              }.buttonStyle(.plain).foregroundStyle(.secondary)
                .help(L10n.string("discard.file_action"))
                .accessibilityLabel(L10n.format("discard.file_accessibility", file.path))
                .opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
                .disabled(state.isBusy)
            }
            Text(file.status == "?" ? "U" : file.status)
              .font(.system(size: 10, design: .monospaced))
              .foregroundStyle(
                file.status == "D"
                  ? Color.red : file.status == "A" || file.isUntracked ? .green : .secondary)
          }
        }.font(.system(size: 12))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .contentShape(Rectangle())
    .onHover { isHovered = $0 }
    .help(item.file?.path ?? item.name)
    .accessibilityElement(children: item.file == nil ? .combine : .contain)
  }
}
