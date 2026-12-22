import AppKit
import GanchoDesign
import GanchoKit
import SwiftUI

/// Lets the snippet editor's placeholder chips edit at the caret, through the
/// text view so undo and the binding keep working.
@MainActor
@Observable
final class SnippetBodyEditorHandle {
    /// True while the caret sits in or right after a placeholder.
    fileprivate(set) var canAddModifier = false
    @ObservationIgnored fileprivate weak var textView: NSTextView?

    /// Inserts at the caret and selects `selecting`, a range within `text`.
    func insert(_ text: String, selecting: NSRange? = nil) {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        let start = textView.selectedRange().location
        textView.insertText(text, replacementRange: textView.selectedRange())
        if let selecting {
            textView.setSelectedRange(
                NSRange(location: start + selecting.location, length: selecting.length))
        }
    }

    func add(_ modifier: SnippetTemplate.Modifier) {
        guard let textView,
            let point = SnippetTemplate.modifierInsertionPoint(
                in: textView.string, caret: textView.selectedRange().location)
        else { return }
        textView.window?.makeFirstResponder(textView)
        textView.insertText(
            " | \(modifier.rawValue)", replacementRange: NSRange(location: point, length: 0))
    }

    fileprivate func caretChanged() {
        // Setting the text from a SwiftUI update lands here too, so publish afterwards,
        // and only real changes: Observation notifies on every set.
        Task { @MainActor [weak self] in
            guard let self, let textView = self.textView else { return }
            let canAdd =
                SnippetTemplate.modifierInsertionPoint(
                    in: textView.string, caret: textView.selectedRange().location) != nil
            if canAdd != canAddModifier { canAddModifier = canAdd }
        }
    }
}

/// A monospaced, line-numbered code editor backed by `NSTextView` that applies
/// `GanchoSyntax` highlighting on every edit. Fully local — the text never
/// leaves the view. Used by the Library snippet editor; the tint matches the
/// floating-panel preview because both share `GanchoSyntax`.
///
/// It pins an explicit TextKit 1 stack (storage → layout manager → container):
/// the line-number ruler relies on the layout manager, which recent macOS no
/// longer exposes under the default TextKit 2 path.
struct SyntaxTextView: NSViewRepresentable {
    @Binding var text: String
    var highlightsPlaceholders: Bool
    var accessibilityID: String
    var accessibilityLabel: String?
    var accessibilityHelp: String?
    var handle: SnippetBodyEditorHandle?

    init(
        text: Binding<String>, highlightsPlaceholders: Bool = true,
        accessibilityID: String = "snippet-editor",
        accessibilityLabel: String? = nil,
        accessibilityHelp: String? = nil,
        handle: SnippetBodyEditorHandle? = nil
    ) {
        self._text = text
        self.highlightsPlaceholders = highlightsPlaceholders
        self.accessibilityID = accessibilityID
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHelp = accessibilityHelp
        self.handle = handle
    }

    static let editorFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer()
        container.widthTracksTextView = true
        layout.addTextContainer(container)

        let textView = NSTextView(frame: .zero, textContainer: container)
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.allowsUndo = true
        textView.font = Self.editorFont
        textView.backgroundColor = GanchoTokens.Syntax.editorSurface
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 8, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.setAccessibilityIdentifier(accessibilityID)
        textView.setAccessibilityLabel(
            accessibilityLabel ?? AppLanguage.localizedString("Snippet body"))
        textView.setAccessibilityHelp(
            accessibilityHelp ?? AppLanguage.localizedString("Command-S saves changes"))
        textView.string = text

        let scrollView = SyntaxScrollView { [weak coordinator = context.coordinator] in
            coordinator?.refreshAppearance()
        }
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = GanchoTokens.Syntax.editorSurface
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        let ruler = LineNumberRulerView(textView: textView)
        scrollView.verticalRulerView = ruler

        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.ruler = ruler
        context.coordinator.applyHighlight()
        handle?.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.setAccessibilityIdentifier(accessibilityID)
        textView.setAccessibilityLabel(
            accessibilityLabel ?? AppLanguage.localizedString("Snippet body"))
        textView.setAccessibilityHelp(
            accessibilityHelp ?? AppLanguage.localizedString("Command-S saves changes"))
        // Only push external (model-driven) changes back into the view — never
        // the value the user is typing, which would fight the cursor.
        let textChanged = textView.string != text
        let highlightChanged =
            context.coordinator.lastHighlightsPlaceholders != highlightsPlaceholders
        if textChanged {
            textView.string = text
        }
        if textChanged || highlightChanged {
            context.coordinator.lastHighlightsPlaceholders = highlightsPlaceholders
            context.coordinator.applyHighlight()
            if textChanged {
                context.coordinator.ruler?.needsDisplay = true
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SyntaxTextView
        var lastHighlightsPlaceholders: Bool
        weak var textView: NSTextView?
        weak var scrollView: NSScrollView?
        weak var ruler: LineNumberRulerView?

        init(_ parent: SyntaxTextView) {
            self.parent = parent
            self.lastHighlightsPlaceholders = parent.highlightsPlaceholders
        }

        func refreshAppearance() {
            textView?.backgroundColor = GanchoTokens.Syntax.editorSurface
            scrollView?.backgroundColor = GanchoTokens.Syntax.editorSurface
            applyHighlight()
            ruler?.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            applyHighlight()
            ruler?.needsDisplay = true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            parent.handle?.caretChanged()
        }

        /// Re-tint the whole document. Cheap for snippet-sized text, and the
        /// selection survives because only attributes change, not the string.
        func applyHighlight() {
            guard let textView, let storage = textView.textStorage else { return }
            let string = textView.string
            let whole = NSRange(location: 0, length: (string as NSString).length)
            storage.beginEditing()
            storage.setAttributes(
                [.font: SyntaxTextView.editorFont, .foregroundColor: NSColor.textColor],
                range: whole)
            for token in GanchoSyntax.tokens(
                in: string, includePlaceholders: parent.highlightsPlaceholders)
            {
                if token.kind == .placeholder, !parent.highlightsPlaceholders { continue }
                let nsRange = NSRange(token.range, in: string)
                storage.addAttribute(
                    .foregroundColor, value: GanchoTokens.Syntax.nsColor(for: token.kind),
                    range: nsRange)
                switch token.kind {
                case .comment:
                    storage.addAttribute(.obliqueness, value: 0.15, range: nsRange)
                case .placeholder:
                    storage.addAttribute(
                        .backgroundColor,
                        value: GanchoTokens.Syntax.nsBackgroundColor(for: .placeholder),
                        range: nsRange)
                default:
                    break
                }
            }
            if parent.highlightsPlaceholders {
                // Over the code tint: these spans can hold spaces the tokenizer skips.
                for token in SnippetTemplate.tokens(in: string) {
                    let color = GanchoTokens.Syntax.nsColor(for: token.placeholder)
                    let background = GanchoTokens.Syntax.nsBackgroundColor(for: token.placeholder)
                    let nsRange = NSRange(token.range, in: string)
                    storage.addAttribute(.foregroundColor, value: color, range: nsRange)
                    storage.addAttribute(.backgroundColor, value: background, range: nsRange)
                }
            }
            storage.endEditing()
        }
    }
}

@MainActor
private final class SyntaxScrollView: NSScrollView {
    private let onAppearanceChange: () -> Void

    init(onAppearanceChange: @escaping () -> Void) {
        self.onAppearanceChange = onAppearanceChange
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            onAppearanceChange()
        }
    }
}

/// A line-number gutter for `SyntaxTextView`. Numbers hard lines (soft-wrapped
/// continuations are not re-numbered) using the text view's TextKit 1 layout
/// manager. Background and text colors come from the design tokens.
@MainActor
final class LineNumberRulerView: NSRulerView {
    private weak var textView: NSTextView?
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 36
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.layoutManager else { return }

        GanchoTokens.Syntax.editorGutter.setFill()
        bounds.fill()
        GanchoTokens.Syntax.editorDivider.setFill()
        NSRect(x: ruleThickness - 1, y: rect.minY, width: 1, height: rect.height).fill()

        let content = textView.string as NSString
        let inset = textView.textContainerInset.height
        let yOffset = convert(NSPoint.zero, from: textView).y
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.font, .foregroundColor: GanchoTokens.Syntax.editorGutterText
        ]

        func draw(_ number: Int, atFragment fragment: NSRect) {
            let y = yOffset + fragment.minY + inset
            guard y + fragment.height >= rect.minY, y <= rect.maxY else { return }
            let label = "\(number)" as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(
                at: NSPoint(
                    x: ruleThickness - size.width - 6,
                    y: y + (fragment.height - size.height) / 2),
                withAttributes: attributes)
        }

        var line = 1
        var charIndex = 0
        let length = content.length
        while charIndex < length {
            let lineRange = content.lineRange(for: NSRange(location: charIndex, length: 0))
            let glyph = layout.glyphIndexForCharacter(at: lineRange.location)
            var effective = NSRange()
            let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &effective)
            draw(line, atFragment: fragment)
            line += 1
            charIndex = NSMaxRange(lineRange)
        }
        // The trailing empty line: an empty document, or text ending in `\n`.
        if length == 0 || content.hasSuffix("\n") {
            draw(line, atFragment: layout.extraLineFragmentRect)
        }
    }
}
