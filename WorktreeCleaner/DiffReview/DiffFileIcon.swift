import SwiftUI

struct DiffFileIcon: View {
  var body: some View {
    Image("FileDiff")
      .renderingMode(.template)
      .resizable()
      .scaledToFit()
      // Lucide's padding makes an 18 pt canvas match the 15 pt system symbols.
      .frame(width: 18, height: 18)
      .accessibilityHidden(true)
  }
}
