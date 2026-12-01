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
        Self.root.appendingPathComponent("\(id).md")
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
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.root, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "md" {
            guard let raw = try? String(contentsOf: file, encoding: .utf8),
                  let sticky = Sticky(markdown: raw,
                                      id: file.deletingPathExtension().lastPathComponent)
            else { continue }
            next[sticky.id] = sticky
        }
        // Unsaved text outranks the file; it is written (or not) by flush.
        for id in dirty { if let mine = stickies[id] { next[id] = mine } }
        // And an open window keeps its note even when there is no file.
        for (id, mine) in stickies where next[id] == nil && isShowing(id) {
            next[id] = mine
        }
        stickies = next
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

    func flushAll() {
        for id in stickies.keys { flush(id) }
    }

    private func writeNow(_ sticky: Sticky) {
        // A sticky emptied out is a sticky you are done with, and a folder of
        // scratch buffers should not fill with blank files. But it goes to the
        // trash, not to nothing: this used to call removeItem, and any path
        // that made an in-memory copy blank — a second instance of the app with
        // a stale store, an editor that had not loaded yet — destroyed the file
        // with no way back. It cost a real note. Deletion has exactly one
        // meaning here now, and it is recoverable.
        if sticky.isBlank && !sticky.important {
            bin(sticky.id)
            return
        }
        try? sticky.markdown.write(to: url(for: sticky.id), atomically: true, encoding: .utf8)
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
    }
}
