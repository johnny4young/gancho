import CoreGraphics
import Foundation

/// Pure screen-geometry placement for the floating history panel.
public enum PanelPlacement {
    /// Bottom-left origin (AppKit screen coordinates) for opening a panel at
    /// `cursor`, clamped inside `visibleFrame`. Places below the cursor when
    /// room allows and flips above it near the bottom edge.
    public static func clampedAtCursorOrigin(
        cursor: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - panelSize.width)
        let x = min(max(cursor.x - panelSize.width / 2, minX), maxX)

        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - panelSize.height)
        let belowY = cursor.y - panelSize.height
        let preferredY = belowY >= minY ? belowY : cursor.y
        let y = min(max(preferredY, minY), maxY)

        return CGPoint(x: x, y: y)
    }
}
