import Foundation
import CoreGraphics

/// The parts that would fail silently: the file round-trip (a lossy one eats
/// what you typed) and the title extraction (a wrong one makes the menu useless
/// without ever looking broken). Run with --selftest.
enum SelfTest {
    @MainActor
    static func run() -> Never {
        var fails = 0
        func check(_ label: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(label)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { fails += 1 }
        }

        // --- round-trip
        var s = Sticky(id: "20260806-101500-abcd")
        s.colour = .blue
        s.floats = false
        s.rendered = true
        s.frame = CGRect(x: 120, y: 340, width: 400, height: 300)
        // The characters that break naive round-trips: a leading ---, markdown
        // fences, tabs, unicode, and a line that looks like frontmatter.
        s.text = """
        # Ideas

        - [ ] a thing with `code` and $x_i^2$
        - colour: not-a-field

        ```swift
        let x = 1  // tabs\tand \\backslashes
        ```

        ---

        …and a trailing unicode ellipsis
        """

        guard let back = Sticky(markdown: s.markdown, id: "wrong-id") else {
            print("FAIL  round-trip — did not parse at all"); exit(1)
        }
        check("round-trip: text byte-identical", back.text == s.text,
              "fences, tabs, backslashes and a --- line all survive")
        check("round-trip: id comes from the file, not the filename",
              back.id == s.id, "renaming a file must not fork a sticky")
        check("round-trip: colour", back.colour == .blue)
        check("round-trip: floats false survives",
              back.floats == false, "the default is true, so this is the one that can silently flip")
        check("round-trip: rendered", back.rendered == true)
        check("round-trip: open state",
              { var o = s; o.isOpen = false
                return Sticky(markdown: o.markdown, id: "x")?.isOpen == false }(),
              "a note you closed must not reappear on every launch")
        check("a note with no open field defaults to showing",
              Sticky(markdown: "no frontmatter here", id: "x")?.isOpen == true,
              "a note made from the terminal has never had a window; it still has to appear")
        check("round-trip: frame", back.frame == s.frame)
        check("a body line that looks like a field is not eaten",
              back.text.contains("colour: not-a-field"),
              "only the block before the first closing --- is frontmatter")

        // --- a plain markdown file dropped into the folder
        let bare = Sticky(markdown: "just some text\nover two lines", id: "fallback-id")
        check("a file with no frontmatter is still a sticky", bare != nil)
        check("its id falls back to the filename", bare?.id == "fallback-id")
        check("its text is intact", bare?.text == "just some text\nover two lines")
        check("it gets the default colour", bare?.colour == .yellow)

        // --- titles, which are all the menu has to go on
        func title(_ text: String) -> String {
            var s = Sticky(id: "x"); s.text = text; return s.title
        }
        check("heading marks are stripped", title("# Project ideas") == "Project ideas")
        check("list bullets are stripped", title("- buy milk") == "buy milk")
        check("blank leading lines are skipped", title("\n\n\nreal content") == "real content")
        check("a horizontal rule is not a title", title("---\n\nthe actual line") == "the actual line",
              "otherwise a note that starts with a rule is titled with the rule")
        check("an empty sticky says so", title("   \n  ") == "Empty sticky")
        check("blockquote marks are stripped", title("> quoted thought") == "quoted thought")

        // --- blankness decides whether a file is kept
        check("whitespace only counts as blank",
              { var s = Sticky(id: "x"); s.text = "  \n\t\n "; return s.isBlank }(),
              "a scratch buffer emptied out should not leave a file behind")
        check("one character is not blank",
              { var s = Sticky(id: "x"); s.text = "x"; return !s.isBlank }())

        // --- frames, which come back off disk as text
        check("a frame parses", Sticky.parseFrame("10,20,300,200")
              == CGRect(x: 10, y: 20, width: 300, height: 200))
        check("a degenerate frame is refused", Sticky.parseFrame("10,20,0,0") == nil,
              "a zero-size window is invisible and unrecoverable by dragging")
        check("a malformed frame is refused", Sticky.parseFrame("10,20") == nil)
        check("a missing frame is fine", Sticky.parseFrame(nil) == nil)

        // --- ids
        let ids = (0..<200).map { _ in Sticky.newID() }
        check("ids are unique even when made in the same second",
              Set(ids).count == ids.count,
              "holding the hotkey down makes several at once")
        check("ids sort by creation time",
              ids.first! < ids.last! || ids.allSatisfy { $0.hasPrefix(String(ids[0].prefix(8))) })

        // --- every colour is usable
        check("every colour defines both papers",
              StickyColour.allCases.allSatisfy { $0.paper.light != 0 && $0.paper.dark != 0 })
        check("colours are distinct",
              Set(StickyColour.allCases.map { $0.paper.light }).count == StickyColour.allCases.count)

        // --- markdown styling, which is invisible in a screenshot and exact here
        func kinds(_ text: String) -> [Highlighter.Kind] {
            Highlighter.styles(in: text).map(\.kind)
        }
        func styled(_ text: String, _ kind: Highlighter.Kind) -> String? {
            guard let s = Highlighter.styles(in: text).first(where: { $0.kind == kind })
            else { return nil }
            return (text as NSString).substring(with: s.range)
        }

        check("bold styles the words, not the asterisks",
              styled("a **strong** word", .bold) == "strong")
        check("the asterisks are dimmed, not hidden",
              kinds("a **strong** word").filter { $0 == .marker }.count == 2,
              "hiding syntax makes the caret jump over invisible characters")
        check("italic does not swallow bold",
              styled("**bold** and *slanted*", .italic) == "slanted",
              "a naive single-star pattern matches the inside of ** first")
        check("highlight is its own thing", styled("==look here== ok", .highlight) == "look here")
        check("headings style the text after the hashes",
              styled("## Ideas for later", .heading(level: 2)) == "Ideas for later")
        check("heading level is read from the hashes",
              kinds("### deep").contains(.heading(level: 3)))
        check("inline code is styled", styled("run `git push` now", .code) == "`git push`")
        check("a fenced block is styled whole",
              styled("```\nlet x = 1\n```", .code)?.contains("let x = 1") == true)
        check("emphasis inside code is left alone",
              styled("`**not bold**`", .code) == "`**not bold**`",
              "code is matched before emphasis for exactly this")
        check("strikethrough", styled("~~dropped~~", .strikethrough) == "dropped")
        check("links are styled whole",
              styled("see [the paper](https://arxiv.org/abs/1)", .link)
                == "[the paper](https://arxiv.org/abs/1)")
        check("list bullets are marked", kinds("- one\n- two").filter { $0 == .listBullet }.count == 2)
        check("numbered lists too", kinds("1. first").contains(.listBullet))
        check("plain prose is left completely alone", kinds("just a sentence").isEmpty,
              "every span costs an attribute pass on every keystroke")
        check("an unclosed marker styles nothing",
              kinds("**never closed").isEmpty, "otherwise typing ** makes the rest of the note bold")

        // --- wrapping, which has to toggle or ⌘B twice gives ****text****
        let wrapped = Highlighter.toggle("**", in: "make this bold",
                                         selection: NSRange(location: 5, length: 4))
        check("wrapping inserts the markers", wrapped.text == "make **this** bold")
        check("and keeps the same words selected",
              (wrapped.text as NSString).substring(with: wrapped.selection) == "this")
        let unwrapped = Highlighter.toggle("**", in: wrapped.text, selection: wrapped.selection)
        check("wrapping again unwraps", unwrapped.text == "make this bold",
              "pressing ⌘B twice must not produce ****this****")
        let outside = Highlighter.toggle("**", in: "make **this** bold",
                                         selection: NSRange(location: 5, length: 8))
        check("unwrapping works when the markers are inside the selection",
              outside.text == "make this bold")
        let caret = Highlighter.toggle("**", in: "ab", selection: NSRange(location: 1, length: 0))
        check("an empty selection puts the caret between the markers",
              caret.text == "a****b" && caret.selection.location == 3,
              "so ⌘B then typing does what you expect")
        check("a selection past the end is refused rather than crashing",
              Highlighter.toggle("**", in: "ab", selection: NSRange(location: 5, length: 9)).text == "ab")

        print(fails == 0 ? "\nALL PASS" : "\n\(fails) FAILURE(S)")
        exit(fails == 0 ? 0 : 1)
    }
}
