import SwiftUI

struct DiffFileIcon: View {
  var body: some View {
    Image("FileDiff")
      .renderingMode(.template)
      .resizable()
      .scaledToFit()
      .frame(width: 16, height: 16)
      .accessibilityHidden(true)
  }
}
