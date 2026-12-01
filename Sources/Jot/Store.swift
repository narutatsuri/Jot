import Foundation

/// Every sticky, on disk as plain markdown.
///
/// `~/Library/Application Support/Jot/`, which is where macOS keeps data that
/// belongs to an app. Not the home folder — an app has no business putting a
/// directory next to Documents and Downloads — and emphatically not inside the
/// `.app` bundle, which is the obvious-sounding place and the one that would
/// destroy every note: `build.sh` deletes and replaces the bundle on each
/// rebuild, and writing into a signed bundle breaks its signature.
///
/// Still plain markdown, one file per note, so you can grep them, edit one in
/// vim, and back them up without knowing anything about this app. The menu bar
/// icon opens the folder, since it is not somewhere you would stumble on.
@MainActor
final class Store {
    static let shared = Store()

    /// `JOT_ROOT` points the whole store somewhere else — set by the selftest
    /// (via setenv, before this is first touched) so its probes never write
    /// into the real notes folder. `getenv`, not ProcessInfo: the selftest sets
    /// it at runtime and ProcessInfo's snapshot cannot be trusted to see that.
    nonisolated static let root: URL = {
        if let raw = getenv("JOT_ROOT"), raw.pointee != 0 {
            return URL(fileURLWithPath: String(cString: raw))
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Jot")
    }()
    /// True when the store has been pointed away from the real folder.
    nonisolated static var isOverridden: Bool {
        if let raw = getenv("JOT_ROOT"), raw.pointee != 0 { return true }
        return false
    }

    /// Where the notes used to live.
    private static let legacyRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("jot")
    /// Deleted stickies land here rather than vanishing. Deletion has to be one
    /// keystroke for a scratch buffer to be worth using, and one keystroke is
    /// also how you lose something you meant to keep.
    nonisolated static var trash: URL { root.appendingPathComponent(".trash") }

    private(set) var stickies: [String: Sticky] = [:]
    private var saveWork: [String: DispatchWorkItem] = [:]
    /// Notes changed in memory and not yet written. A reload never replaces
    /// or drops one of these: the words exist nowhere else.
    private(set) var dirty: Set<String> = []
    /// Whether a note has a window on screen. Installed by the app; a reload
    /// never drops a note that is open, even one with no file yet (a new,
    /// still-empty note is never written — the blank-note rule bins it).
    var isShowing: (String) -> Bool = { _ in false }
    /// The file each note was read from. A note's id is its frontmatter, not
    /// its filename, so a note renamed in Finder lives at a path that is not
    /// `<id>.md` — and must be saved back there, not forked into a new file.
    private var paths: [String: URL] = [:]
    /// What each note's file held when Jot last read or wrote it. A file that
    /// no longer matches was changed by something else — vim, a sync client —
    /// and is never overwritten blind.
    private var known: [String: String] = [:]
    /// Posted when notes were replaced from disk (reload, or a conflict kept
    /// the file's version). The object is the `[String]` of their ids, so an
    /// open window can show what the file now says.
    static let changedOnDisk = Notification.Name("jot.store.changedOnDisk")
    /// Called with the id of a conflict copy: Jot's version of a note whose
    /// file was edited elsewhere at the same time.
    var onConflict: (String) -> Void = { _ in }

    private init() {}

    func bootstrap() {
        Self.migrateFromHome()
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.trash, withIntermediateDirectories: true)
        reload()
    }

    /// Moves `~/jot` to Application Support the first time this runs.
    ///
    /// A move, not a copy: two folders of notes, one of them stale, is a worse
    /// outcome than either place on its own. Only ever done when the new
    /// location does not exist, so it cannot overwrite anything.
    private static func migrateFromHome() {
        // Never with an overridden root: a test must not move real notes.
        guard !isOverridden else { return }
        let manager = FileManager.default
        guard manager.fileExists(atPath: legacyRoot.path),
              !manager.fileExists(atPath: root.path) else { return }
        try? manager.createDirectory(at: root.deletingLastPathComponent(),
                                     withIntermediateDirectories: true)
        do {
            try manager.moveItem(at: legacyRoot, to: root)
        } catch {
            // Across volumes, or with the old folder open somewhere, a move can
            // fail. Copying leaves the original alone, which is the safe half of
            // the trade — better two copies than none.
            try? manager.copyItem(at: legacyRoot, to: root)
        }
    }

    func url(for id: String) -> URL {
        paths[id] ?? Self.root.appendingPathComponent("\(id).md")
    }

    /// Re-reads the folder — after `jot --new` from a terminal, say.
    ///
    /// A merge, not a replacement. This used to start from an empty
    /// dictionary, so a note that was open but had no file (new and still
    /// empty) or whose last keystrokes were still inside the write debounce
    /// vanished from memory, and its window then silently stopped saving:
    /// every later keystroke looked up a note the store no longer had.
    func reload() {
        var next: [String: Sticky] = [:]
        var nextPaths: [String: URL] = [:]
        var nextKnown: [String: String] = [:]
        var stamps: [String: Date] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        // Sorted, so the outcome never depends on directory order.
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.pathExtension == "md" {
            guard let raw = try? String(contentsOf: file, encoding: .utf8),
                  let sticky = Sticky(markdown: raw,
                                      id: file.deletingPathExtension().lastPathComponent)
            else { continue }
            let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            // Two files claiming one id (a copy made in Finder, or a rename
            // from before saves went back to the file they came from): the
            // newest wins; on a tie, the one named after the id. Nothing is
            // deleted — the other file stays on disk, untouched.
            if let held = stamps[sticky.id] {
                let heldIsCanonical = nextPaths[sticky.id]?.lastPathComponent == "\(sticky.id).md"
                let isCanonical = file.lastPathComponent == "\(sticky.id).md"
                guard mtime > held || (mtime == held && isCanonical && !heldIsCanonical) else { continue }
            }
            next[sticky.id] = sticky
            nextPaths[sticky.id] = file
            nextKnown[sticky.id] = raw
            stamps[sticky.id] = mtime
        }
        // Notes kept below without a file keep the path they already had.
        for (id, url) in paths where nextPaths[id] == nil { nextPaths[id] = url }
        // Unsaved text outranks the file; it is written (or not) by flush.
        // Its baseline stays what Jot last saw, so a file changed meanwhile is
        // still recognised as changed when the write comes.
        for id in dirty {
            guard let mine = stickies[id] else { continue }
            next[id] = mine
            nextKnown[id] = known[id]
        }
        // And an open window keeps its note even when there is no file.
        for (id, mine) in stickies where next[id] == nil && isShowing(id) {
            next[id] = mine
        }
        let replaced = next.compactMap { id, s in
            !dirty.contains(id) && stickies[id] != nil && stickies[id] != s ? id : nil
        }
        stickies = next
        paths = nextPaths.filter { next[$0.key] != nil }
        known = nextKnown.filter { next[$0.key] != nil }
        if !replaced.isEmpty {
            NotificationCenter.default.post(name: Self.changedOnDisk, object: replaced)
        }
    }

    /// Newest first — the sticky you just made should be at the top of the list.
    var ordered: [Sticky] {
        stickies.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    func sticky(_ id: String) -> Sticky? { stickies[id] }

    /// Writes after a short pause. Typing a sentence should not be sixty file
    /// writes, but the pause has to be short enough that a crash costs a word,
    /// not a paragraph.
    func save(_ sticky: Sticky, debounce: TimeInterval = 0.6) {
        var s = sticky
        // Only a change to the words is a change to the note.
        //
        // This used to stamp the time on every save, and saves happen for
        // things that are not edits: moving a window, opening one, the app
        // writing its state back at launch. The menu sorts on this field, so
        // after a restart every note carried the same timestamp — measured, all
        // three of them to the second — and the list order became arbitrary.
        // The note you wrote last stopped being the one at the top, which is
        // the only reason to sort by time at all.
        if stickies[s.id]?.text != s.text { s.updatedAt = Date() }
        // Saving what is already there is not a change.
        guard stickies[s.id] != s || dirty.contains(s.id) else { return }
        stickies[s.id] = s
        dirty.insert(s.id)

        let id = s.id
        saveWork[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flush(id) }
        }
        saveWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    /// Used when a window closes or the app quits, where waiting for a debounce
    /// would mean losing whatever was typed last.
    func flush(_ id: String) {
        saveWork[id]?.cancel()
        saveWork[id] = nil
        guard dirty.contains(id), let s = stickies[id] else { return }
        writeNow(s)
        dirty.remove(id)
    }

    /// Only notes with unsaved changes: a note Jot has not touched is never
    /// rewritten, so quitting cannot undo an edit made elsewhere.
    func flushAll() {
        for id in Array(dirty) { flush(id) }
    }

    private func writeNow(_ sticky: Sticky) {
        // A sticky emptied out is a sticky you are done with, and a folder of
        // scratch buffers should not fill with blank files. But it goes to the
        // trash, not to nothing: this used to call removeItem, and any path
        // that made an in-memory copy blank — a second instance of the app with
        // a stale store, an editor that had not loaded yet — destroyed the file
        // with no way back. It cost a real note. Deletion has exactly one
        // meaning here now, and it is recoverable.
        let target = url(for: sticky.id)
        // Never over a file that changed since Jot last read or wrote it.
        // Quitting used to write every note from memory, so an edit made in
        // vim while Jot ran was silently reverted.
        if let onDisk = try? String(contentsOf: target, encoding: .utf8), onDisk != known[sticky.id] {
            resolveConflict(sticky, disk: onDisk, at: target)
            return
        }
        if sticky.isBlank && !sticky.important {
            bin(sticky.id)
            known[sticky.id] = nil
            return
        }
        let markdown = sticky.markdown
        try? markdown.write(to: target, atomically: true, encoding: .utf8)
        paths[sticky.id] = target
        known[sticky.id] = markdown
    }

    /// The file changed outside Jot and Jot has unsaved changes too.
    ///
    /// If Jot's words are the ones it last read (only the colour, the window
    /// or the like changed here), the file's words win and Jot's settings are
    /// laid over them. If both sides changed the words, the file keeps its
    /// version and Jot's goes to a new note beside it — a conflict copy — so
    /// neither edit is lost and nothing is overwritten.
    private func resolveConflict(_ mine: Sticky, disk: String, at target: URL) {
        guard var theirs = Sticky(markdown: disk, id: mine.id) else { return }
        theirs.id = mine.id
        let baseText = known[mine.id].flatMap { Sticky(markdown: $0, id: mine.id) }?.text
        if mine.text == baseText || mine.isBlank || mine.text == theirs.text {
            var merged = theirs
            merged.colour = mine.colour
            merged.frame = mine.frame
            merged.floats = mine.floats
            merged.rendered = mine.rendered
            merged.important = mine.important
            merged.isOpen = mine.isOpen
            if merged != theirs {
                let markdown = merged.markdown
                try? markdown.write(to: target, atomically: true, encoding: .utf8)
                known[mine.id] = markdown
            } else {
                known[mine.id] = disk
            }
            stickies[mine.id] = merged
        } else {
            var copy = mine
            copy.id = Sticky.newID()
            copy.extraFront = []
            let copyURL = Self.root.appendingPathComponent("\(copy.id).md")
            let markdown = copy.markdown
            try? markdown.write(to: copyURL, atomically: true, encoding: .utf8)
            stickies[copy.id] = copy
            paths[copy.id] = copyURL
            known[copy.id] = markdown
            stickies[mine.id] = theirs
            known[mine.id] = disk
            onConflict(copy.id)
        }
        paths[mine.id] = target
        NotificationCenter.default.post(name: Self.changedOnDisk, object: [mine.id])
    }

    /// Moves a note's file into `.trash`, keeping whatever is already there.
    private func bin(_ id: String) {
        let from = url(for: id)
        guard FileManager.default.fileExists(atPath: from.path) else { return }
        let to = Self.trash.appendingPathComponent(
            "\(id)-\(Int(Date().timeIntervalSince1970)).md")
        try? FileManager.default.moveItem(at: from, to: to)
    }

    @discardableResult
    func create(colour: StickyColour = .yellow, text: String = "") -> Sticky {
        let s = Sticky(id: Sticky.newID(), text: text, colour: colour)
        stickies[s.id] = s
        // Not on disk yet: until it is written, it exists only here.
        dirty.insert(s.id)
        return s
    }

    /// Moves the file to `.trash` instead of deleting it. Recoverable by hand,
    /// which is the compromise that lets deletion be a single keystroke.
    ///
    /// An important note is refused here, not just hidden from in the view: the
    /// view's missing button is courtesy, this is the guarantee, and it holds
    /// for every caller there will ever be.
    func delete(_ id: String) {
        guard stickies[id]?.important != true else { return }
        saveWork[id]?.cancel()
        saveWork[id] = nil
        bin(id)
        stickies[id] = nil
        dirty.remove(id)
        paths[id] = nil
        known[id] = nil
    }
}
