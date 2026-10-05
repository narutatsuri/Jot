import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The text area of a note.
///
/// An `NSTextView` rather than SwiftUI's `TextEditor`, for reasons that each
/// matter here: the text has to be black on the paper colour regardless of the
/// system appearance (a sticky is a piece of paper, and `TextEditor` draws with
/// the system label colour, which is white in dark mode and therefore
/// invisible); the markers have to come out of the text as you write them,
/// which needs the text storage; equations have to become images, which needs
/// attachments; and paste has to arrive plain, because half the point of a
/// scratch buffer is that things come out of it the way they went in.
///
/// What is on screen is styled text with no `**` in it. What is on disk is
/// `**bold**`. `Attributed` converts between the two on every edit, so the file
/// stays greppable and the note stays readable.

/// Lets the surrounding SwiftUI view reach the text view, which is the only
/// thing that knows what is selected.
@MainActor
final class EditorHandle {
    weak var view: NSTextView?
    func apply(_ style: InlineStyle) { view?.jotToggle(style) }
    func applyMath() { view?.jotMath(nil) }
}

/// Plain paste and a place to keep the note's colours.
///
/// The colours live on the view because the emphasis commands arrive through
/// the responder chain from the main menu, which knows nothing about which note
/// it is talking to.
final class JotTextView: NSTextView {
    var ink: NSColor = .black
    var paper: NSColor = .white
    /// Given a dropped image file, returns the markdown to insert for it —
    /// after copying it wherever this app keeps images. Nil means image drops
    /// are not this app's business and fall through to the default.
    var imageDropHandler: ((URL) -> String?)?

    /// Everything here is plain text. A paste that carried fonts and colours in
    /// from a web page would be the exact thing this app exists to avoid.
    override func paste(_ sender: Any?) { pastePlain(from: .general) }
    override func pasteAsPlainText(_ sender: Any?) { pastePlain(from: .general) }

    override func copy(_ sender: Any?) { copySelection(to: .general) }

    override func cut(_ sender: Any?) {
        let selection = selectedRange()
        guard selection.length > 0, copySelection(to: .general) else { return }
        insertText("", replacementRange: selection)
    }

    /// Copies the selection as the markdown it stands for — what the file
    /// holds, not what the screen shows. A typeset equation is one picture
    /// character on screen, and copying that pasted as a blank elsewhere;
    /// as markdown it is `$a$`, emphasis keeps its markers, and pasting back
    /// into a note rebuilds exactly what was copied.
    @discardableResult
    func copySelection(to pasteboard: NSPasteboard) -> Bool {
        guard let storage = textStorage else { return false }
        let selection = selectedRange()
        guard selection.length > 0 else { return false }
        var text = Attributed.markdown(from: storage.attributedSubstring(from: selection))
        // A selection that starts partway through a heading is a few words,
        // not a heading: the line's `#` marker belongs to the whole line.
        let ns = storage.string as NSString
        if selection.location != ns.paragraphRange(for: NSRange(location: selection.location, length: 0)).location,
           let marker = text.range(of: "^#{1,6} ", options: .regularExpression) {
            text.removeSubrange(marker)
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return true
    }

    /// The pasteboard's text, inserted the way typing is — with the typing
    /// attributes. AppKit's own plain paste gives the new text the attributes
    /// of the character before it, and when that character is an equation
    /// those include the equation's tag: every pasted character was then
    /// written to the file as another copy of the neighbouring equation, so
    /// pasting thirty characters after `$a$` produced `$a$` thirty times.
    func pastePlain(from pasteboard: NSPasteboard) {
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        insertText(text, replacementRange: selectedRange())
    }

    /// The image files on a drag, if any.
    private func imageFiles(on sender: NSDraggingInfo) -> [URL] {
        guard imageDropHandler != nil else { return [] }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options)
            as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        imageFiles(on: sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        imageFiles(on: sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    /// An image dropped on the text lands as `![name](path)` at the drop
    /// point, which the highlighter then collapses into the picture — the
    /// same path a typed link takes, so the binding, undo and the file on
    /// disk all see one ordinary text insertion.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = imageFiles(on: sender)
        guard !files.isEmpty, let handler = imageDropHandler else {
            return super.performDragOperation(sender)
        }
        let links = files.compactMap(handler)
        guard !links.isEmpty else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        insertImageLinks(links, at: characterIndexForInsertion(at: point))
        return true
    }

    /// Puts the links on lines of their own at the drop point, indented like
    /// the line they land in — one tab further when that line is a list item,
    /// so the picture is a paragraph inside the item and the list carries on
    /// past it. Whatever text follows the drop point goes to its own line with
    /// the same indent. A picture dropped at column 0 into a tabbed list used
    /// to end the list and turn the next bullets into a code block.
    func insertImageLinks(_ links: [String], at index: Int) {
        let ns = string as NSString
        let at = min(max(0, index), ns.length)
        let paragraph = ns.paragraphRange(for: NSRange(location: at, length: 0))
        let line = ns.substring(with: paragraph)
        let leading = line.prefix { $0 == "\t" || $0 == " " }
        let rest = line.dropFirst(leading.count)
        let isItem = rest.range(of: #"^([-*+]|\d+\.)[ \t]"#, options: .regularExpression) != nil
        let indent = String(leading) + (isItem ? "\t" : "")
        let atLineStart = at == paragraph.location
        // The head keeps everything before the drop point minus trailing
        // spaces; the tail is the rest of the line minus its newline.
        var headEnd = at
        while headEnd > paragraph.location,
              " \t".contains(ns.substring(with: NSRange(location: headEnd - 1, length: 1))) { headEnd -= 1 }
        var contentEnd = NSMaxRange(paragraph)
        while contentEnd > at,
              "\n\r".contains(ns.substring(with: NSRange(location: contentEnd - 1, length: 1))) { contentEnd -= 1 }
        let tail = ns.substring(with: NSRange(location: at, length: max(0, contentEnd - at)))
            .trimmingCharacters(in: .whitespaces)
        var text = links.map { indent + $0 }.joined(separator: "\n")
        if !atLineStart { text = "\n" + text }
        if !tail.isEmpty { text += "\n" + indent + tail } else if atLineStart { text += "\n" }
        let replaceStart = atLineStart ? at : headEnd
        setSelectedRange(NSRange(location: replaceStart, length: max(0, contentEnd - replaceStart)))
        insertText(text, replacementRange: selectedRange())
    }

    /// ⌫ at the very start of a heading line removes the title.
    ///
    /// The marker is invisible — the hashes collapsed when the heading was
    /// made — so this treats it as sitting just before the first character:
    /// one ⌫ deletes the title-ness, the next merges lines the way ⌫ always
    /// does. Without this there was no way back to plain text at all; the
    /// retyped-marker gesture only reaches levels one to six.
    override func deleteBackward(_ sender: Any?) {
        let caret = selectedRange()
        if caret.length == 0, let storage = textStorage {
            let ns = storage.string as NSString
            let para = ns.paragraphRange(for: NSRange(
                location: min(caret.location, ns.length), length: 0))
            if caret.location == para.location, para.length > 0,
               para.location < storage.length,
               (storage.attribute(Attributed.headingKey, at: para.location,
                                  effectiveRange: nil) as? Int ?? 0) > 0,
               let coordinator = delegate as? MarkdownEditor.Coordinator,
               coordinator.removeHeading(lineAt: para, in: self) {
                return
            }
        }
        super.deleteBackward(sender)
    }

    // MARK: - Editing an equation that has already been typeset

    /// The equation at a character index, if that character is one.
    func equation(at index: Int) -> MathSpec? {
        guard let storage = textStorage, index >= 0, index < storage.length,
              (storage.string as NSString).character(at: index) == 0xFFFC else { return nil }
        return storage.attribute(Attributed.mathKey, at: index, effectiveRange: nil) as? MathSpec
    }

    /// The equation the caret is touching: the one selected, else the one
    /// just before the caret, else the one just after it.
    func equationIndexAtCaret() -> Int? {
        let selection = selectedRange()
        if selection.length == 1 { return equation(at: selection.location) != nil ? selection.location : nil }
        guard selection.length == 0 else { return nil }
        if equation(at: selection.location - 1) != nil { return selection.location - 1 }
        if equation(at: selection.location) != nil { return selection.location }
        return nil
    }

    /// The equation under a point in the view, if the point is on its picture.
    func equationIndex(at point: NSPoint) -> Int? {
        guard let layout = layoutManager, let container = textContainer else { return nil }
        let origin = textContainerOrigin
        let inContainer = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layout.glyphIndex(for: inContainer, in: container)
        let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard rect.contains(inContainer) else { return nil }
        let index = layout.characterIndexForGlyph(at: glyph)
        return equation(at: index) != nil ? index : nil
    }

    /// Swaps the equation at `index` for new TeX, keeping whether it is inline
    /// or display and whatever emphasis wraps it. Empty TeX removes it.
    /// Goes through shouldChangeText/didChangeText, so undo, the binding and
    /// the file all see one ordinary edit.
    @discardableResult
    func replaceEquation(at index: Int, with tex: String) -> Bool {
        guard let storage = textStorage, let old = equation(at: index) else { return false }
        let trimmed = tex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != old.tex, !trimmed.contains("$") else { return false }
        let range = NSRange(location: index, length: 1)
        let style = InlineStyle(rawValue:
            storage.attribute(Attributed.styleKey, at: index, effectiveRange: nil) as? Int ?? 0)
        let run: NSAttributedString = trimmed.isEmpty
            ? NSAttributedString()
            : Attributed.mathRun(MathSpec(tex: trimmed, display: old.display),
                                 style: style, ink: ink, paper: paper)
        guard shouldChangeText(in: range, replacementString: run.string) else { return false }
        storage.replaceCharacters(in: range, with: run)
        didChangeText()
        setSelectedRange(NSRange(location: index + run.length, length: 0))
        return true
    }

    private var equationPopover: NSPopover?

    /// Opens a small field holding the equation's TeX, anchored to it.
    /// Return or clicking away keeps the edit; Esc throws it away.
    func editEquation(at index: Int) {
        guard let spec = equation(at: index), let layout = layoutManager,
              let container = textContainer else { return }
        equationPopover?.close()
        let glyph = layout.glyphIndexForCharacter(at: index)
        var rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        let editor = EquationEditor(tex: spec.tex) { [weak self] newTeX in
            guard let self, self.equation(at: index) == spec else { return }
            self.replaceEquation(at: index, with: newTeX)
            self.window?.makeFirstResponder(self)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = editor
        popover.delegate = editor
        editor.popover = popover
        equationPopover = popover
        popover.show(relativeTo: rect, of: self, preferredEdge: .maxY)
    }

    /// Double-clicking an equation opens it for editing. Once `$a$` has been
    /// typeset there is no source left on screen to put a caret in, and the
    /// only way to change it was to delete it and type it again.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2,
           let index = equationIndex(at: convert(event.locationInWindow, from: nil)) {
            editEquation(at: index)
            return
        }
        super.mouseDown(with: event)
    }

    /// ⌃⌫ deletes the previous word.
    ///
    /// The system binding sent it somewhere much bigger — it read as "delete
    /// everything before the cursor" in use — and word-wise is what was wanted.
    /// ⌥⌫ already does this natively; now both chords agree.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51,                                   // delete
           event.modifierFlags.contains(.control),
           !event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.option) {
            deleteWordBackward(self)
            return
        }
        super.keyDown(with: event)
    }
}

struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    var paper: NSColor
    var handle: EditorHandle?
    /// Black on light paper, always. Not `.labelColor`: a note is a physical
    /// object here, and its ink does not change when the OS switches to dark.
    var ink: NSColor = .black
    /// See `JotTextView.imageDropHandler`.
    var onImageDrop: ((URL) -> String?)? = nil

    func makeNSView(context: Context) -> NSScrollView {
        // Built by hand rather than with NSTextView.scrollableTextView() so the
        // TextKit 1 stack is explicit: attachment images are swapped in place
        // when KaTeX finishes, and that needs a layout manager to invalidate.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)

        let view = JotTextView(frame: .zero, textContainer: container)
        view.ink = ink
        view.paper = paper
        view.delegate = context.coordinator
        view.isRichText = true                  // the styling lives in the storage
        view.usesFontPanel = false              // but the user never picks a font
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false   // "smart" quotes break code
        view.isAutomaticDashSubstitutionEnabled = false    // and -- becomes an em dash
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.minSize = NSSize.zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [NSView.AutoresizingMask.width]
        view.textColor = ink
        view.insertionPointColor = ink
        view.backgroundColor = paper
        view.drawsBackground = true
        view.textContainerInset = NSSize(width: 6, height: 10)
        view.typingAttributes = Attributed.attributes(style: [], ink: ink)
        // Selection has to stay legible on coloured paper; the system accent at
        // full strength hides the text under it. Inverts with the theme, or the
        // wash disappears entirely on dark paper.
        let selection: [NSAttributedString.Key: Any] = [.backgroundColor: Theme.selectionTint]
        view.selectedTextAttributes = selection

        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.drawsBackground = true
        scroll.backgroundColor = paper
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        view.imageDropHandler = onImageDrop
        context.coordinator.view = view
        handle?.view = view
        storage.setAttributedString(Attributed.make(from: text, ink: ink, paper: paper))
        context.coordinator.observeMath()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? JotTextView else { return }
        context.coordinator.parent = self
        handle?.view = view
        view.ink = ink
        view.paper = paper
        view.backgroundColor = paper
        view.insertionPointColor = ink
        view.selectedTextAttributes = [.backgroundColor: Theme.selectionTint]
        scroll.backgroundColor = paper

        // A theme change repaints everything: the styling and the equations are
        // baked into the storage as colours and images, so nothing short of
        // rebuilding them picks up new ink. Cheap, and only on an actual change.
        guard let storage = view.textStorage else { return }
        // The binding is the source of truth, except when it has not been
        // filled in yet: rebuilding from an empty `text` over a buffer that has
        // content is how a note gets erased by a repaint.
        let stale = text.isEmpty && storage.length > 0
        if context.coordinator.appearance != Theme.current, !stale {
            context.coordinator.appearance = Theme.current
            let caret = view.selectedRange()
            storage.setAttributedString(Attributed.make(from: text, ink: ink, paper: paper))
            view.undoManager?.removeAllActions()
            view.setSelectedRange(NSRange(location: min(caret.location, storage.length),
                                          length: min(caret.length, storage.length - min(caret.location, storage.length))))
            view.typingAttributes = Attributed.attributes(style: [], ink: ink)
            return
        }

        // Only touch the text when it changed underneath us — rebuilding
        // unconditionally would drop the selection on every keystroke. The
        // comparison is in markdown, because that is the shared language
        // between the styled buffer and the note.
        guard !stale, Attributed.markdown(from: storage) != text else { return }
        let caret = view.selectedRange()
        storage.setAttributedString(Attributed.make(from: text, ink: ink, paper: paper))
        // The undo stack still holds ranges into the text that was just thrown
        // away. Undoing into it reads past the end and takes the app down with
        // it — reachable for real by editing a note that the CLI then rewrites.
        view.undoManager?.removeAllActions()
        view.setSelectedRange(NSRange(location: min(caret.location, storage.length), length: 0))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        weak var view: NSTextView?
        /// The collapse edits the text, which calls back in here. Without this
        /// the first `**bold**` would recurse until the stack ran out.
        private var isCollapsing = false
        private var editedRange: NSRange?
        /// What the storage was last built for, so a theme change is noticed.
        var appearance = Theme.current

        init(_ parent: MarkdownEditor) { self.parent = parent }

        /// Equations arrive late, because KaTeX has to lay them out first.
        func observeMath() {
            NotificationCenter.default.addObserver(
                self, selector: #selector(mathArrived),
                name: MathRenderer.didRender, object: nil)
        }

        @objc private func mathArrived() { fillMath() }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange,
                      replacementString text: String?) -> Bool {
            // Where to look for a finished construct afterwards. Both ends
            // matter: pasting a block of markdown should collapse all of it,
            // not just the line the caret landed on.
            editedRange = NSRange(location: range.location, length: (text as NSString?)?.length ?? 0)
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let view, !isCollapsing else { return }
            // An undo that puts the markers back is immediately a text change,
            // and collapsing it again would take them straight back out — ⌘Z
            // would appear to do nothing at all.
            let reverting = (view.undoManager?.isUndoing ?? false)
                || (view.undoManager?.isRedoing ?? false)
            if !reverting { collapse(around: editedRange ?? view.selectedRange()) }
            editedRange = nil
            guard let storage = view.textStorage else { return }
            parent.text = Attributed.markdown(from: storage)
        }

        /// Typing next to bold text should not silently continue it. The style
        /// carries on only when the caret is genuinely inside a run — between
        /// two characters that agree — which is what closing `**` meant.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isCollapsing else { return }
            refreshTypingAttributes()
        }

        /// What the next keystroke will be styled as, from where the caret sits.
        ///
        /// Called from the selection delegate, and *explicitly* at the end of a
        /// collapse: the collapse moves the caret while its re-entry guard is
        /// up, which silently swallowed the selection callback — so the first
        /// keystroke after `# T` became a heading was inserted with the stale
        /// plain attributes, and the second letter of every title came out
        /// unformatted.
        func refreshTypingAttributes() {
            guard let view, let storage = view.textStorage else { return }
            let caret = view.selectedRange()
            guard caret.length == 0 else { return }

            func style(at index: Int) -> InlineStyle? {
                guard index >= 0, index < storage.length else { return nil }
                return InlineStyle(rawValue:
                    storage.attribute(Attributed.styleKey, at: index, effectiveRange: nil) as? Int ?? 0)
            }
            let before = style(at: caret.location - 1)
            let after = style(at: caret.location)
            let inherited = (before != nil && before == after) ? before! : []

            // The heading level belongs to the line, not to the run, so it is
            // read from the start of the paragraph. Without this, everything
            // typed after the hashes came out as body text.
            let ns = storage.string as NSString
            let paragraph = ns.paragraphRange(for: NSRange(location: min(caret.location, ns.length),
                                                           length: 0))
            var heading = 0
            if paragraph.length > 0, paragraph.location < storage.length {
                heading = storage.attribute(Attributed.headingKey, at: paragraph.location,
                                            effectiveRange: nil) as? Int ?? 0
            }
            view.typingAttributes = Attributed.attributes(style: inherited, heading: heading,
                                                          ink: parent.ink)
        }

        /// Turns finished markdown into styling, and takes the markers out.
        ///
        /// The whole thing is done by round-tripping the affected lines: back to
        /// markdown, then forward again. That way there is exactly one parser
        /// and one serialiser, and a construct can never be recognised by the
        /// collapse but not by the file format, or the other way round.
        private func collapse(around range: NSRange) {
            guard let view, let storage = view.textStorage else { return }
            let ns = storage.string as NSString
            let clamped = NSRange(location: min(range.location, ns.length),
                                  length: min(range.length, max(0, ns.length - min(range.location, ns.length))))
            let lines = ns.paragraphRange(for: clamped)
            guard lines.length > 0 else { return }

            var source = Attributed.markdown(from: storage.attributedSubstring(from: lines))
            // A marker typed at the front of a heading that has already
            // collapsed *sets* the level — it does not stack. Once "## Title"
            // is styled there are no hashes left on screen, so retyping the
            // marker is the only way to reformat, and what the user types is
            // the level they mean: "# " makes it a title whatever it was,
            // "### " a sub-sub-heading. In serialised form that gesture is the
            // old marker followed by the typed one — "## # Title" — and the
            // old one gives way. The typed run must end in a space, the same
            // trigger every marker uses, so a heading whose text merely starts
            // with "#1" is left alone.
            source = Self.relevel.stringByReplacingMatches(
                in: source, range: NSRange(source.startIndex..., in: source),
                withTemplate: "$1")
            let rebuilt = Attributed.make(from: source, ink: parent.ink, paper: parent.paper)
            // Styling, not just characters. A letter typed with stale
            // attributes round-trips to the same *string* — "Ti" is "Ti"
            // whether or not the i knows it is in a heading — and comparing
            // strings alone meant that damage was never repaired.
            guard !stylingMatches(rebuilt, storage.attributedSubstring(from: lines)) else { return }

            let caret = view.selectedRange().location
            let delta = (rebuilt.string as NSString).length - lines.length
            isCollapsing = true
            defer { isCollapsing = false }
            // Undo, honestly: NSTextView coalesces a run of typing into one
            // action, and the collapse lands inside it however it is grouped —
            // breaking coalescing, an explicit group and deferring past the
            // event were all tried, and none of them separates the two. So ⌘Z
            // reverts the burst of typing rather than just the markers, which
            // is what TextEdit does with a burst of typing too. Nothing is
            // lost that was not just typed, and ⌘⇧Z puts it back.
            view.breakUndoCoalescing()
            view.undoManager?.beginUndoGrouping()
            guard view.shouldChangeText(in: lines, replacementString: rebuilt.string) else {
                view.undoManager?.endUndoGrouping()
                return
            }
            storage.replaceCharacters(in: lines, with: rebuilt)
            view.didChangeText()
            view.undoManager?.endUndoGrouping()
            view.breakUndoCoalescing()
            let moved = caret >= NSMaxRange(lines) ? caret + delta
                      : min(max(caret + delta, lines.location), lines.location + rebuilt.length)
            view.setSelectedRange(NSRange(location: max(0, min(moved, storage.length)), length: 0))
            // The caret move above happened with the re-entry guard up, so the
            // selection delegate did not run. Refresh by hand or the next
            // keystroke types with whatever the attributes were before the
            // collapse — the second-letter bug.
            refreshTypingAttributes()
        }

        /// The line's markdown without its heading marker, replacing the line.
        /// What ⌫ at the start of a heading means: back to plain text.
        func removeHeading(lineAt lines: NSRange, in view: NSTextView) -> Bool {
            guard let storage = view.textStorage else { return false }
            let source = Attributed.markdown(from: storage.attributedSubstring(from: lines))
            guard let range = source.range(of: "^#{1,6}[ \\t]+",
                                           options: .regularExpression) else { return false }
            let rebuilt = Attributed.make(from: String(source[range.upperBound...]),
                                          ink: parent.ink, paper: parent.paper)
            let caret = view.selectedRange().location
            isCollapsing = true
            defer { isCollapsing = false }
            view.breakUndoCoalescing()
            view.undoManager?.beginUndoGrouping()
            guard view.shouldChangeText(in: lines, replacementString: rebuilt.string) else {
                view.undoManager?.endUndoGrouping()
                return false
            }
            storage.replaceCharacters(in: lines, with: rebuilt)
            view.didChangeText()
            view.undoManager?.endUndoGrouping()
            view.breakUndoCoalescing()
            view.setSelectedRange(NSRange(location: min(caret, storage.length), length: 0))
            refreshTypingAttributes()
            // The keystroke never reaches the normal change path, so the
            // binding is updated by hand or the file keeps the heading.
            parent.text = Attributed.markdown(from: storage)
            return true
        }

        /// "## # Title" → "# Title": the typed marker replaces the stored one.
        nonisolated(unsafe) private static let relevel = try! NSRegularExpression(
            pattern: "^#{1,6}[ \\t]+(#{1,6}[ \\t])", options: [.anchorsMatchLines])

        /// Same words, same meaning? The semantic keys only — the attachment
        /// objects inside equations differ by identity on every rebuild, and
        /// visual attributes follow from these.
        private func stylingMatches(_ a: NSAttributedString, _ b: NSAttributedString) -> Bool {
            guard a.string == b.string, a.length == b.length else { return false }
            for i in 0..<a.length {
                if (a.attribute(Attributed.styleKey, at: i, effectiveRange: nil) as? Int ?? 0)
                    != (b.attribute(Attributed.styleKey, at: i, effectiveRange: nil) as? Int ?? 0)
                    { return false }
                if (a.attribute(Attributed.headingKey, at: i, effectiveRange: nil) as? Int ?? 0)
                    != (b.attribute(Attributed.headingKey, at: i, effectiveRange: nil) as? Int ?? 0)
                    { return false }
                if (a.attribute(Attributed.linkKey, at: i, effectiveRange: nil) as? String)
                    != (b.attribute(Attributed.linkKey, at: i, effectiveRange: nil) as? String)
                    { return false }
                if (a.attribute(Attributed.mathKey, at: i, effectiveRange: nil) as? MathSpec)
                    != (b.attribute(Attributed.mathKey, at: i, effectiveRange: nil) as? MathSpec)
                    { return false }
                if (a.attribute(Attributed.imageKey, at: i, effectiveRange: nil) as? ImageSpec)
                    != (b.attribute(Attributed.imageKey, at: i, effectiveRange: nil) as? ImageSpec)
                    { return false }
            }
            return true
        }

        /// Puts newly typeset equations into the attachments already in place,
        /// rather than rebuilding the text — which would move the caret out from
        /// under whoever is typing.
        private func fillMath() {
            guard let view, let storage = view.textStorage else { return }
            let full = NSRange(location: 0, length: storage.length)
            var touched = false
            // Character by character, not by attribute run: two identical
            // equations side by side are one run, and only the first of them
            // was ever filled in.
            for index in 0..<storage.length {
                // The style has to come along: a highlighted equation is drawn
                // against the highlight, because the image would otherwise paint
                // over it (see Attributed.mathPaper).
                let style = InlineStyle(rawValue: storage.attribute(
                    Attributed.styleKey, at: index, effectiveRange: nil) as? Int ?? 0)
                guard let spec = storage.attribute(Attributed.mathKey, at: index,
                                                   effectiveRange: nil) as? MathSpec,
                      let attachment = storage.attribute(.attachment, at: index,
                                                         effectiveRange: nil) as? MathAttachment,
                      !attachment.isTypeset,
                      let rendered = MathRenderer.shared.rendering(
                        tex: spec.tex, display: spec.display, size: Attributed.baseSize,
                        ink: parent.ink,
                        paper: Attributed.mathPaper(style: style, paper: parent.paper))
                else { continue }
                Attributed.apply(rendered, to: attachment, spec: spec, ink: parent.ink)
                touched = true
            }
            guard touched else { return }
            view.layoutManager?.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
            view.layoutManager?.invalidateDisplay(forCharacterRange: full)
        }
    }
}

/// The field that edits a typeset equation's TeX.
final class EquationEditor: NSViewController, NSPopoverDelegate, NSTextFieldDelegate {
    private let initial: String
    private let commit: (String) -> Void
    private let field = NSTextField()
    private var cancelled = false
    weak var popover: NSPopover?

    init(tex: String, commit: @escaping (String) -> Void) {
        self.initial = tex
        self.commit = commit
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        field.stringValue = initial
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.placeholderString = "TeX"
        field.delegate = self
        field.frame = NSRect(x: 10, y: 10, width: 320, height: 22)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 42))
        box.addSubview(field)
        view = box
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(field)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            popover?.close()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            cancelled = true
            popover?.close()
            return true
        }
        return false
    }

    /// Closing is committing, unless Esc said otherwise — an edit that only
    /// survives if you remember to press Return is how names got lost in
    /// Lanes.
    func popoverWillClose(_ notification: Notification) {
        guard !cancelled else { return }
        cancelled = true            // commit once
        commit(field.stringValue)
    }
}

/// The emphasis commands, on `NSTextView` so a menu item can target the first
/// responder. Going through the responder chain is what lets one menu drive
/// whichever note is focused, without the menu having to track which that is.
///
/// These set attributes rather than typing markers: the markers are the file
/// format, not the interface.
extension NSTextView {
    @objc func jotBold(_ sender: Any?) { jotToggle(.bold) }
    @objc func jotItalic(_ sender: Any?) { jotToggle(.italic) }
    @objc func jotHighlight(_ sender: Any?) { jotToggle(.highlight) }
    @objc func jotCode(_ sender: Any?) { jotToggle(.code) }
    @objc func jotStrike(_ sender: Any?) { jotToggle(.strikethrough) }

    /// ⌘⇧M turns the selection into an equation, treating what is selected as
    /// the TeX. With nothing selected there is no equation to make, so it types
    /// the delimiters and lets the collapse take over once you close them.
    @objc func jotMath(_ sender: Any?) {
        guard let storage = textStorage else { return }
        let ink = (self as? JotTextView)?.ink ?? .black
        let paper = (self as? JotTextView)?.paper ?? .white
        let selection = selectedRange()
        // With the caret on an equation, ⌘⇧M opens it for editing.
        if let me = self as? JotTextView, let index = me.equationIndexAtCaret() {
            me.editEquation(at: index)
            return
        }
        guard selection.length > 0 else {
            insertText("$$", replacementRange: selection)
            setSelectedRange(NSRange(location: selection.location + 1, length: 0))
            return
        }
        let tex = (storage.string as NSString).substring(with: selection)
        guard !tex.contains("$") else { return }
        let spec = MathSpec(tex: tex, display: false)
        let run = Attributed.mathRun(spec, ink: ink, paper: paper)
        guard shouldChangeText(in: selection, replacementString: run.string) else { return }
        storage.replaceCharacters(in: selection, with: run)
        didChangeText()
        setSelectedRange(NSRange(location: selection.location + run.length, length: 0))
    }

    /// Adds the style where it is missing, removes it where it is not.
    func jotToggle(_ style: InlineStyle) {
        guard let storage = textStorage else { return }
        let ink = (self as? JotTextView)?.ink ?? .black
        let selection = selectedRange()

        func current(at index: Int) -> InlineStyle {
            InlineStyle(rawValue:
                storage.attribute(Attributed.styleKey, at: index, effectiveRange: nil) as? Int ?? 0)
        }

        guard selection.length > 0 else {
            // Nothing selected: arm the style for whatever is typed next, the
            // way every other editor treats ⌘B on an empty selection.
            var pending = InlineStyle(rawValue: typingAttributes[Attributed.styleKey] as? Int ?? 0)
            pending.formSymmetricDifference(style)
            typingAttributes = Attributed.attributes(style: pending, ink: ink)
            return
        }

        var everywhere = true
        for i in selection.location..<NSMaxRange(selection)
        where !current(at: i).contains(style) { everywhere = false; break }

        guard shouldChangeText(in: selection, replacementString: nil) else { return }
        storage.beginEditing()
        for i in selection.location..<NSMaxRange(selection) {
            let one = NSRange(location: i, length: 1)

            // An equation takes the style too. It used to be skipped — "you
            // cannot embolden a picture" — but the style is also what says where
            // the markers go, so a highlight dragged across an equation left a
            // gap and was written back out as two separate highlights. The
            // attributes are merged rather than set: an attachment's own keys
            // are the equation, and replacing them wholesale would erase it.
            if let spec = storage.attribute(Attributed.mathKey, at: i,
                                            effectiveRange: nil) as? MathSpec {
                var next = current(at: i)
                if everywhere { next.remove(style) } else { next.insert(style) }
                // Rebuilt rather than re-attributed, because a highlight has to
                // be inside the rendered picture, not behind it. One character
                // replaced by one character, so the loop's indices still hold.
                let paper = (self as? JotTextView)?.paper ?? .white
                storage.replaceCharacters(
                    in: one,
                    with: Attributed.mathRun(spec, style: next, ink: ink, paper: paper))
                continue
            }

            var next = current(at: i)
            if everywhere { next.remove(style) } else { next.insert(style) }
            let heading = storage.attribute(Attributed.headingKey, at: i, effectiveRange: nil) as? Int ?? 0
            let link = storage.attribute(Attributed.linkKey, at: i, effectiveRange: nil) as? String
            storage.setAttributes(
                Attributed.attributes(style: next, heading: heading, link: link, ink: ink),
                range: NSRange(location: i, length: 1))
        }
        storage.endEditing()
        didChangeText()
    }
}
