# Changelog fragments

Each pull request writes its notes in a file of its own here,
`changelog.d/<slug>.md`, instead of in `## Unreleased` of
[CHANGELOG.md](../CHANGELOG.md), so two pull requests never touch the same
lines and the merge queue can take them one after the other (Blueprint
#142).

- **Name:** lower case letters, digits and dashes (`^[a-z0-9][a-z0-9-]*$`),
  ending in `.md`. Use the branch name: `horizon-package.md`. The file is
  in `changelog.d/` itself: one in a directory under it is refused, since
  no release would read it.
- **Content:** only these headers, each optional, each at most once, each
  with at least one `- ` note under it, and nothing else (blank lines
  aside).
- **One line per note.** A note is one long line that starts with `- ` and
  has text. A wrapped second line, a `* ` bullet, a code block, an empty
  note (`- `) or any other text is refused, with the file, the line number
  and the line.
- **Security notes** start with exactly `- Security: ` (capital S, the
  colon, one space) and then their text, under `### Fixed` (or `### Added`,
  `### Changed`). A release moves them to `### Security`, without the
  prefix and with a capital first letter. A note that starts with the word
  `security`, in any case and with or without `*` or `_` around it, and
  then a colon is refused unless it is spelt exactly so, because it would
  stay among the fixes: `- security: …`, `- Security:…` without the space,
  `- Security:  …` with two, `- **Security:** …`. Only that shape is
  caught: `- [Security] …` or a misspelt word is an ordinary note, and a
  note about a thing named `security:` needs backticks around the name.
  `### Security` is not a header of a fragment,
  and a `- Security: ` note under `### Upgrade notes` is refused: upgrade
  notes are never moved.
- **Breaking notes** start with exactly `- Breaking: ` (capital B, the
  colon, one space) and then their text, under `### Upgrade notes`.
  Breaking changes ship only in a minor release: `tool/release.dart` and
  the preview refuse a patch (`1.27.9`, or `1.27.9-rc.1`) while a fragment
  or a note by hand under `## Unreleased` holds one, with the file, the
  line number and the line. Any other spelling of the marker is refused,
  so that none slips into a patch: `- Breaking change: …`,
  `- BREAKING CHANGE: …`, `- **Breaking:** …`, `- **BREAKING** …`,
  `- [Breaking] …`, `- Breaking — …`, `- Breaking : …`, `- breaking: …`.
  `- Not breaking: …` or `- Breaking out of a loop: …` is an ordinary
  note, and a note about a thing named `Breaking:` needs backticks around
  the name.

```markdown
### Added

- What is new, in the style of CHANGELOG.md: one long line per change, naming the issue or pull request.

### Changed

- What behaves differently.

### Upgrade notes

- What an upgrade can change for an application: a new public name in a package's library, a changed default. Required, with the name in backticks, when the change makes a name public.

### Fixed

- What was wrong.
- Security: what an attacker could do, and what now stops it.
```

## What a release writes

`tool/release.dart` turns `## Unreleased` of CHANGELOG.md and the fragments
into the version's section, and removes the fragments in the release commit
(`git rm`). In each section the notes still in CHANGELOG.md come first, then
those of every fragment by slug: the file name without `.md`, character by
character, so `a.md` comes before `a-b.md` although a directory listing
shows them the other way round. A section without a note is left out.

- **The opening** is written by hand in CHANGELOG.md, above the first
  `### ` header of `## Unreleased`. It may have several paragraphs; they
  are kept as written, with the empty lines between them, at the top of the
  version's section. A list in the opening is part of it, not notes. A
  fragment cannot hold the opening.
- **`### Security`** comes next: the `- Security: ` notes, and any note
  written by hand under a `### Security` header of `## Unreleased` (a
  `- Security: ` prefix there is removed as well).
- **The order of the other sections** depends on the kind of release:

  | Release | Order |
  | --- | --- |
  | patch (`1.27.9`) | `### Security`, `### Fixed`, `### Added`, `### Changed` |
  | minor or major (`1.28.0`, `2.0.0`) | `### Security`, `### Added`, `### Changed`, `### Fixed` |

  Patches have been written this way since 1.27.5, minors from 1.24.0 to
  1.27.0 (the minors before them were written by hand, in other orders).
- **Upgrade notes** end `### Changed`, under
  "**Upgrading can change what an application sees:**". The label is
  written only when there is an upgrade note.

Notes written by hand under `## Unreleased` may wrap and hold a code block
(the wrapped lines indented, or right under the note). A header other than
`### Security`, `### Added`, `### Changed` and `### Fixed`, a `* ` bullet,
loose text under a header, an empty note, a misspelt security prefix, or a
code block that is never closed is refused with its line number.

What is kept and what is not: every line that has text reaches the
version's section once, or the release is refused. Empty lines are kept
inside a code block and between the paragraphs of the opening. Every other
empty line is dropped, also one inside a note written by hand: a nested
list followed by an empty line and a paragraph comes out without the empty
line. A line that holds only spaces counts as empty.

**The version** is one of Semantic Versioning: `1.28.0`, or a pre-release
such as `1.28.0-rc.1` or `1.28.0-beta-1`; no leading zeros (`1.0.00`), no
build metadata (`1.28.0+1`). It must come after the version the workspace
is at, so `1.27.0` is refused while the workspace is at `1.27.8`. A
pre-release takes every note and removes every fragment, like any release:
`1.28.0` after `1.28.0-rc.1` holds only what was written in between, and is
refused if nothing was.

## Commands

- `dart run tool/changelog.dart --preview` prints the section of the next
  minor release (`## 1.28.0` and its notes while the workspace is at
  `1.27.8`) exactly as the release will write it: only the sections that
  have notes, in that release's order. One line on stderr names the version
  shown. `dart run tool/changelog.dart --preview 1.27.9` shows a patch
  instead. The preview refuses what `tool/release.dart` would refuse for
  that version, with the same lines and exit code 1, and then prints no
  section: input that is refused, no note at all, a version that does not
  come after the current one. The one difference: it does not ask what is
  committed, so it shows a fragment that git does not track yet.
- `dart run tool/changelog_check.dart` makes the same check of the input in
  CI, and asks for an upgrade note when a change adds an `export`, and for
  one that names, in backticks, each public name of `api/*.txt` that is new
  since the last release. It needs that release's tag, which CI's shallow
  checkout gets with `--fetch-release`; without the tag it says that the
  names were not compared. With
  `--fragments-only` it also refuses a change that leaves more notes written
  by hand under `## Unreleased` of CHANGELOG.md than it found, and lists the
  notes that are new there. Correcting or removing a note by hand is
  allowed (so is replacing one by another: what counts is that there are
  not more of them), and so is the opening, a list in it included. On
  Windows, through the `fvm` shim, write `--base=HEAD~1`, not
  `--base=HEAD^1`: the caret never reaches the tool.
- `dart run tool/changelog_selftest.dart` tests the three tools, the
  example above included.

All three refuse an option they do not know (exit code 64) instead of
ignoring it: `tool/release.dart` has no `--dry-run`, the preview is the dry
run. An option given twice is not refused: the first one counts.

This file is not a fragment.
