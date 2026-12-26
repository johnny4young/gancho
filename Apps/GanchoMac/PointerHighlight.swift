import AppKit
import GanchoDesign
import SwiftUI

extension View {
    /// Runs `highlight` when the pointer moves over this row. A row that
    /// scrolls under a resting pointer leaves the keyboard's highlight alone.
    func pointerHighlights(
        _ rest: Binding<PointerRest>, _ highlight: @escaping @MainActor () -> Void
    ) -> some View {
        onContinuousHover { phase in
            guard case .active = phase, rest.wrappedValue.moved(to: NSEvent.mouseLocation)
            else { return }
            highlight()
        }
    }
}
