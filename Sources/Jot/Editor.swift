import AppKit
import SwiftUI

/// The text area of a note.
///
/// An `NSTextView` rather than SwiftUI's `TextEditor`, for three reasons that
/// each matter here: the text has to be black on the paper colour regardless of
/// the system appearance (a sticky is a piece of paper, and `TextEditor` draws
/// with the system label colour, which is white in dark mode and therefore
/// invisible); markdown has to be styled as you type, which needs access to the
/// text storage; and paste has to arrive as plain text, because half the point
/// of a scratch buffer is that things come out of it the way they went in.
/// Lets the surrounding SwiftUI view reach the text view, which is the only
/// thing that knows what is selected.
@MainActor
final class EditorHandle {
    weak var coordinator: MarkdownEditor.Coordinator?
    func wrap(_ marker: String) { coordinator?.wrap(marker) }
}

struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    var paper: NSColor
    var handle: EditorHandle?
    /// Black on light paper, always. Not `.labelColor`: a note is a physical
    /// object here, and its ink does not change when the OS switches to dark.
    var ink: NSColor = .black

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }

        view.delegate = context.coordinator
        view.isRichText = false                 // paste arrives plain
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false   // "smart" quotes break code
        view.isAutomaticDashSubstitutionEnabled = false    // and -- becomes an em dash
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.font = Coordinator.base
        view.textColor = ink
        view.insertionPointColor = ink
        view.backgroundColor = paper
        view.drawsBackground = true
        view.textContainerInset = NSSize(width: 6, height: 10)
        // Selection has to stay legible on yellow paper; the system accent at
        // full strength on a light background hides the text under it.
        view.selectedTextAttributes = [
            .backgroundColor: NSColor.black.withAlphaComponent(0.14)
        ]
        scroll.drawsBackground = true
        scroll.backgroundColor = paper
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        view.string = text
        context.coordinator.view = view
        handle?.coordinator = context.coordinator
        context.coordinator.restyle()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        handle?.coordinator = context.coordinator
        view.backgroundColor = paper
        scroll.backgroundColor = paper
        // Only touch the text when it changed underneath us — assigning `string`
        // unconditionally would drop the selection on every keystroke.
        if view.string != text {
            let selection = view.selectedRange()
            view.string = text
            view.setSelectedRange(NSRange(location: min(selection.location, text.utf16.count),
                                          length: 0))
        }
        context.coordinator.restyle()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        weak var view: NSTextView?

        static let base = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        private static let bold = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
        private static let italic = NSFontManager.shared.convert(
            NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), toHaveTrait: .italicFontMask)

        init(_ parent: MarkdownEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view else { return }
            parent.text = view.string
            restyle()
        }

        /// Applies the highlighter's spans to the live text storage.
        ///
        /// Everything is reset to the base attributes first: without that, a
        /// deleted `**` leaves its text permanently bold, because nothing ever
        /// takes the attribute back off.
        func restyle() {
            guard let view, let storage = view.textStorage else { return }
            let full = NSRange(location: 0, length: storage.length)
            let ink = parent.ink

            storage.beginEditing()
            storage.setAttributes([.font: Self.base, .foregroundColor: ink], range: full)

            for style in Highlighter.styles(in: view.string) {
                guard NSMaxRange(style.range) <= storage.length else { continue }
                switch style.kind {
                case .heading(let level):
                    let size: CGFloat = level == 1 ? 18 : level == 2 ? 16 : 14.5
                    storage.addAttributes([
                        .font: NSFont.monospacedSystemFont(ofSize: size, weight: .bold),
                        .foregroundColor: ink,
                    ], range: style.range)
                case .bold:
                    storage.addAttribute(.font, value: Self.bold, range: style.range)
                case .italic:
                    storage.addAttribute(.font, value: Self.italic, range: style.range)
                case .highlight:
                    storage.addAttribute(.backgroundColor,
                                         value: NSColor.systemYellow.withAlphaComponent(0.55),
                                         range: style.range)
                case .code:
                    storage.addAttributes([
                        .backgroundColor: NSColor.black.withAlphaComponent(0.07),
                        .foregroundColor: NSColor(srgbRed: 0.45, green: 0.16, blue: 0.16, alpha: 1),
                    ], range: style.range)
                case .strikethrough:
                    storage.addAttribute(.strikethroughStyle,
                                         value: NSUnderlineStyle.single.rawValue, range: style.range)
                case .link:
                    storage.addAttributes([
                        .foregroundColor: NSColor(srgbRed: 0.11, green: 0.34, blue: 0.72, alpha: 1),
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                    ], range: style.range)
                case .listBullet:
                    storage.addAttributes([
                        .font: Self.bold,
                        .foregroundColor: ink.withAlphaComponent(0.55),
                    ], range: style.range)
                case .quote:
                    storage.addAttribute(.foregroundColor,
                                         value: ink.withAlphaComponent(0.62), range: style.range)
                case .marker:
                    // Dimmed, not hidden: you can still select and delete them,
                    // and hiding syntax makes the caret jump over invisible
                    // characters, which is worse than seeing a faint asterisk.
                    storage.addAttribute(.foregroundColor,
                                         value: ink.withAlphaComponent(0.28), range: style.range)
                }
            }
            storage.endEditing()
        }

        /// ⌘B / ⌘I / ⌘⇧H wrap the selection. NSTextView owns the responder chain
        /// here, so these arrive as selectors rather than SwiftUI shortcuts.
        func wrap(_ marker: String) {
            guard let view else { return }
            let result = Highlighter.toggle(marker, in: view.string,
                                            selection: view.selectedRange())
            // Through the text view rather than the binding, so undo works.
            if view.shouldChangeText(in: NSRange(location: 0, length: view.string.utf16.count),
                                     replacementString: result.text) {
                view.textStorage?.replaceCharacters(
                    in: NSRange(location: 0, length: view.string.utf16.count), with: result.text)
                view.didChangeText()
            }
            view.setSelectedRange(result.selection)
            parent.text = view.string
            restyle()
        }
    }
}
