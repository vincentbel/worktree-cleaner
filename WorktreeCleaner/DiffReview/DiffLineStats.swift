import SwiftUI

struct DiffLineStats: View {
  let additions: Int
  let deletions: Int

  var body: some View {
    HStack(spacing: 6) {
      Text("+\(additions)").foregroundStyle(.green)
      Text("−\(deletions)").foregroundStyle(.red)
    }
    .monospacedDigit().lineLimit(1).fixedSize()
  }
}
