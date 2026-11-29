import SwiftUI
import WorktreeCore

struct DiffDiscardConfirmation: View {
  let plan: WorktreeDiscardPlan
  let selection: DiffFileSelection?
  let worktreeName: String
  let onReviewOther: (WorktreeDiffScope) -> Void
  let onDiscard: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(
        L10n.string(selection == nil ? "discard.confirm.all_title" : "discard.confirm.file_title")
      )
      .font(.headline)
      Text(selection?.file.path ?? worktreeName)
        .font(.system(.body, design: .monospaced)).textSelection(.enabled)
        .lineLimit(3).truncationMode(.middle)
      VStack(alignment: .leading, spacing: 8) {
        if selection?.scope == .ahead || selection?.scope == .all {
          Text(L10n.string("discard.confirm.keep_committed"))
        }
        if plan.restoredFileCount > 0 {
          Text(L10n.format("discard.confirm.restore", plan.restoredFileCount))
        }
        if plan.trashedFileCount > 0 {
          Text(L10n.format("discard.confirm.trash", plan.trashedFileCount))
        }
        if plan.stagedFileCount > 0 && plan.unstagedFileCount > 0 {
          Text(L10n.string("discard.confirm.both"))
          if let selection, selection.scope == .staged || selection.scope == .unstaged {
            let other: WorktreeDiffScope = selection.scope == .staged ? .unstaged : .staged
            Button(
              L10n.string(other == .staged ? "discard.review_staged" : "discard.review_unstaged")
            ) {
              onReviewOther(other)
            }.buttonStyle(.link)
          }
        } else if plan.stagedFileCount > 0 {
          Text(L10n.string("discard.confirm.staged"))
        }
      }
      Text(L10n.string("discard.confirm.warning"))
        .foregroundStyle(.secondary)
      HStack(spacing: 12) {
        Spacer()
        Button(L10n.string("common.cancel"), role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(L10n.string("discard.confirm.button"), role: .destructive, action: onDiscard)
          .foregroundStyle(.red)
      }.padding(.top, 4)
    }
    .padding(24).frame(width: 440, alignment: .leading)
  }
}
