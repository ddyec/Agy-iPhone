import SwiftUI

struct NativeAGYLogo: View {
    var size: CGFloat = 48
    var body: some View {
        Image("AntigravityMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel("AGY")
    }
}

extension View {
    /// Retained for layout compatibility without unneeded GeometryReader preference passes.
    func reservesHorizontalSwipe() -> some View { self }
}
