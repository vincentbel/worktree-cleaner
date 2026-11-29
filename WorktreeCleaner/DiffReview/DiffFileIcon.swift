import SwiftUI

struct DiffFileIcon: View {
  var body: some View {
    Path { path in
      path.move(to: CGPoint(x: 2, y: 1))
      path.addLines([
        CGPoint(x: 9, y: 1), CGPoint(x: 14, y: 6),
        CGPoint(x: 14, y: 17), CGPoint(x: 2, y: 17), CGPoint(x: 2, y: 1),
      ])
      path.move(to: CGPoint(x: 9, y: 1))
      path.addLines([CGPoint(x: 9, y: 6), CGPoint(x: 14, y: 6)])
      path.move(to: CGPoint(x: 5, y: 9))
      path.addLine(to: CGPoint(x: 10, y: 9))
      path.move(to: CGPoint(x: 7.5, y: 6.5))
      path.addLine(to: CGPoint(x: 7.5, y: 11.5))
      path.move(to: CGPoint(x: 5, y: 14))
      path.addLine(to: CGPoint(x: 10, y: 14))
    }
    .stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
    .frame(width: 16, height: 18)
    .accessibilityHidden(true)
  }
}
