#if DEBUG
    import SwiftUI
    import UIKit

    /// `-ui-test-width-follows-orientation`: portrait is compact and landscape
    /// regular, both tall, on any simulator, so one rotation stands in for a fold or a
    /// window resize, which XCUITest cannot drive.
    struct UITestWidthFollowsOrientation: ViewModifier {
        private let isActive = ProcessInfo.processInfo.arguments.contains(
            "-ui-test-width-follows-orientation")

        func body(content: Content) -> some View {
            content.onGeometryChange(for: CGSize.self) {
                $0.size
            } action: { _ in
                guard isActive,
                    let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
                else { return }
                let isLandscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
                for window in scene.windows {
                    window.traitOverrides.horizontalSizeClass = isLandscape ? .regular : .compact
                    window.traitOverrides.verticalSizeClass = .regular
                }
            }
        }
    }
#endif
