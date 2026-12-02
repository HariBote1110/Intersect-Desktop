import SwiftUI
import AppKit

/// A read-only, selectable, monospaced text view in a scroll view. An NSTextView is used rather than
/// a SwiftUI Text because licence texts run to tens of kilobytes and must scroll smoothly.
struct LicenceTextView: NSViewRepresentable {
    let text: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.string = text
        context.coordinator.shown = text
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard context.coordinator.shown != text,
              let textView = scrollView.documentView as? NSTextView
        else { return }
        textView.string = text
        textView.scroll(.zero)
        context.coordinator.shown = text
    }

    /// Remembers the text on screen, so a re-render with the same text does not reset the view.
    final class Coordinator {
        var shown: String?
    }
}
