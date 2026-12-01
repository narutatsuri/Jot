# Changelog

All releases of Jot. Versions follow semver; each is a git tag and a GitHub release.

## 1.3.1 — 2026-12-01

- A note made with `jot --new` from a terminal no longer makes an open note that is empty, or was typed into a moment ago, stop saving.
- Quitting no longer reverts a note you edited in another editor while Jot was running: only notes with unsaved changes are written, a file changed on disk is never overwritten (if both sides changed the words, Jot's version is kept as a conflict-copy note beside it), and coming back to Jot shows the outside edit.
- A note renamed or copied in Finder is saved back to the file it was loaded from, and when two files carry the same note id the newest one is used; neither file is deleted.
- A plain markdown file that starts with a `---` rule no longer loses the lines up to the next `---`, and frontmatter keys Jot does not use (`title:`, `tags:` …) are kept.
- The editor no longer rewrites markdown you did not touch (`~b~`, `[**a**](u)`, `#  Two spaces`), and lines inside a ``` code block are no longer treated as headings or lists.
- `--selftest` now runs in a temporary folder and never touches your notes.

## 1.3.0 — 2026-10-05

- Jot: edit a typeset equation in place

## 1.2.0 — 2026-09-23

- Jot: never-delete lock, snap-to-width, editing fixes
- Jot: pictures in a bulleted note no longer end the list

## 1.1.0 — 2026-08-10

- Jot: keep notes in Application Support

## 1.0.0 — 2026-08-08

- Jot: markdown scratch notes that float over your work
- Jot: live markdown with typeset maths, a menu, and a key-equivalent test
- Jot: never delete a note's file outright
- Jot: dark mode, readable rendered view, and a note that cannot vanish
- Jot: quitting is not closing every note
