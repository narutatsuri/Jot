import AppKit

/// Markdown styling applied to the text you are typing.
///
/// The file on disk stays plain markdown — `**bold**` is stored as `**bold**`,
/// so a note can be grepped, piped, and opened in any editor. What changes is
/// only how it is *drawn*: bold looks bold, a highlight has a highlight behind
/// it, a heading is bigger. That is the distinction the built-in Stickies app
/// misses. There, formatting is state attached to each note, so every note ends
/// up looking different and nothing can be moved between them. Here formatting
/// is a function of the text, so every note looks the same and the styling can
/// never drift out of sync with what you would get elsewhere.
///
/// Pure and range-based so it can be checked without a window: a highlighter
/// that puts the emphasis on the wrong span is invisible in a screenshot and
/// obvious in a test.
enum Highlighter {
    struct Style: Equatable {
        var range: NSRange
        var kind: Kind
    }

    enum Kind: Equatable {
        case heading(level: Int)
        case bold
        case italic
        case highlight
        case code
        case strikethrough
        case link
        /// The `**` and `==` themselves, dimmed so they stay editable but recede.
        case marker
        case listBullet
        case quote
    }

    /// One regular expression per construct, compiled once.
    private static let patterns: [(NSRegularExpression, (NSTextCheckingResult) -> [Style])] = {
        func re(_ p: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
            try! NSRegularExpression(pattern: p, options: options)
        }
        return [
            // Headings: the whole line, so the size change reads as a heading.
            (re(#"^(#{1,6})\s+(.*)$"#, [.anchorsMatchLines]), { m in
                let level = m.range(at: 1).length
                return [Style(range: m.range(at: 1), kind: .marker),
                        Style(range: m.range(at: 2), kind: .heading(level: level))]
            }),
            // Fenced and inline code before emphasis, so ** inside code is left alone.
            (re(#"```[\s\S]*?```"#), { m in [Style(range: m.range, kind: .code)] }),
            (re(#"`[^`\n]+`"#), { m in [Style(range: m.range, kind: .code)] }),
            (re(#"==([^=\n]+)=="#), { m in
                [Style(range: NSRange(location: m.range.location, length: 2), kind: .marker),
                 Style(range: m.range(at: 1), kind: .highlight),
                 Style(range: NSRange(location: m.range.upperBound - 2, length: 2), kind: .marker)]
            }),
            (re(#"\*\*([^*\n]+)\*\*"#), { m in
                [Style(range: NSRange(location: m.range.location, length: 2), kind: .marker),
                 Style(range: m.range(at: 1), kind: .bold),
                 Style(range: NSRange(location: m.range.upperBound - 2, length: 2), kind: .marker)]
            }),
            // Single * for italic, but not the ** already handled above.
            (re(#"(?<!\*)\*(?!\*)([^*\n]+)\*(?!\*)"#), { m in
                [Style(range: NSRange(location: m.range.location, length: 1), kind: .marker),
                 Style(range: m.range(at: 1), kind: .italic),
                 Style(range: NSRange(location: m.range.upperBound - 1, length: 1), kind: .marker)]
            }),
            (re(#"~~([^~\n]+)~~"#), { m in
                [Style(range: NSRange(location: m.range.location, length: 2), kind: .marker),
                 Style(range: m.range(at: 1), kind: .strikethrough),
                 Style(range: NSRange(location: m.range.upperBound - 2, length: 2), kind: .marker)]
            }),
            (re(#"\[([^\]\n]+)\]\(([^)\n]+)\)"#), { m in [Style(range: m.range, kind: .link)] }),
            (re(#"^\s*([-*+]|\d+\.)\s"#, [.anchorsMatchLines]), { m in
                [Style(range: m.range(at: 1), kind: .listBullet)]
            }),
            (re(#"^\s*>\s?.*$"#, [.anchorsMatchLines]), { m in [Style(range: m.range, kind: .quote)] }),
        ]
    }()

    /// Every styled span in `text`, in the order the patterns are applied.
    ///
    /// Later styles win where they overlap, which is why code comes before
    /// emphasis: `**` inside a code span should stay literal.
    static func styles(in text: String) -> [Style] {
        let full = NSRange(text.startIndex..., in: text)
        var out: [Style] = []
        for (regex, build) in patterns {
            for match in regex.matches(in: text, range: full) {
                out.append(contentsOf: build(match).filter { $0.range.length > 0 })
            }
        }
        return out
    }

    /// Wraps `selection` in `marker`, or unwraps it when it is already wrapped.
    ///
    /// Returns the new text and where the selection should end up. Toggling
    /// matters more than it sounds: ⌘B on already-bold text should un-bold it,
    /// and a version that only ever adds produces `****text****`.
    static func toggle(_ marker: String, in text: String, selection: NSRange)
        -> (text: String, selection: NSRange) {
        let ns = text as NSString
        guard selection.location != NSNotFound,
              NSMaxRange(selection) <= ns.length else { return (text, selection) }

        let m = marker.count
        // Already wrapped, with the markers just outside the selection?
        if selection.location >= m, NSMaxRange(selection) + m <= ns.length,
           ns.substring(with: NSRange(location: selection.location - m, length: m)) == marker,
           ns.substring(with: NSRange(location: NSMaxRange(selection), length: m)) == marker {
            let outer = NSRange(location: selection.location - m, length: selection.length + m * 2)
            let inner = ns.substring(with: selection)
            return (ns.replacingCharacters(in: outer, with: inner),
                    NSRange(location: outer.location, length: selection.length))
        }
        // Already wrapped, with the markers inside the selection?
        if selection.length >= m * 2 {
            let body = ns.substring(with: selection)
            if body.hasPrefix(marker), body.hasSuffix(marker) {
                let inner = String(body.dropFirst(m).dropLast(m))
                return (ns.replacingCharacters(in: selection, with: inner),
                        NSRange(location: selection.location, length: inner.utf16.count))
            }
        }

        let body = ns.substring(with: selection)
        let wrapped = marker + body + marker
        // An empty selection puts the caret between the markers, so ⌘B then
        // typing does what you expect.
        let newSelection = selection.length == 0
            ? NSRange(location: selection.location + m, length: 0)
            : NSRange(location: selection.location + m, length: selection.length)
        return (ns.replacingCharacters(in: selection, with: wrapped), newSelection)
    }
}
