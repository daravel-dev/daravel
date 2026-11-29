# Changelog fragments

Each pull request writes its notes in a file of its own here,
`changelog.d/<slug>.md`, instead of in `## Unreleased` of
[CHANGELOG.md](../CHANGELOG.md), so two pull requests never touch the same
lines and the merge queue can take them one after the other (Blueprint
#142, ADR-038).

- **Name:** lower case letters, digits and dashes (`^[a-z0-9][a-z0-9-]*$`),
  ending in `.md`. Use the branch name: `horizon-package.md`.
- **Content:** only these headers, each optional, each at most once, each
  with at least one `- ` note under it, and nothing else (blank lines
  aside).
- **One line per note.** A note is one long line that starts with `- `. A
  wrapped second line, a `* ` bullet, a code block or any other text is
  refused, with the file, the line number and the line.
- **Security notes** start with `- Security: `, under `### Fixed` (or
  `### Added`, `### Changed`). A release moves them to `### Security`,
  without the prefix and with a capital first letter. `### Security` is
  not a header of a fragment, and a note under `### Upgrade notes` keeps
  the prefix.

```markdown
### Added

- What is new, in the style of CHANGELOG.md: one long line per change, naming the issue or pull request.

### Changed

- What behaves differently.

### Upgrade notes

- What an upgrade can change for an application: a new public name in a package's library, a changed default. Required when the change adds an `export` to `packages/<pkg>/lib/*.dart`.

### Fixed

- What was wrong.
- Security: what an attacker could do, and what now stops it.
```

## What a release writes

`tool/release.dart` turns `## Unreleased` of CHANGELOG.md and the fragments
into the version's section, and removes the fragments in the release commit
(`git rm`). In each section the notes still in CHANGELOG.md come first, then
those of every fragment by file name. A section without a note is left out.

- **The opening paragraph** is written by hand in CHANGELOG.md, above the
  first `### ` header of `## Unreleased`. It is kept as it is, at the top of
  the version's section. A fragment cannot hold it.
- **`### Security`** comes next: the `- Security: ` notes, and any note
  written by hand under a `### Security` header of `## Unreleased`.
- **The order of the other sections** depends on the kind of release:

  | Release | Order |
  | --- | --- |
  | patch (`1.27.9`) | `### Security`, `### Fixed`, `### Added`, `### Changed` |
  | minor or major (`1.28.0`, `2.0.0`) | `### Security`, `### Added`, `### Changed`, `### Fixed` |

- **Upgrade notes** end `### Changed`, under
  "**Upgrading can change what an application sees:**".

Notes written by hand under `## Unreleased` may wrap and hold a code block
(the wrapped lines indented, or right under the note). A header other than
`### Security`, `### Added`, `### Changed` and `### Fixed`, a `* ` bullet,
loose text under a header, or a code block that is never closed is refused
with its line number: no line is dropped in silence.

## Commands

- `dart run tool/changelog.dart --preview` prints the section of the next
  minor release (`## 1.28.0` and its notes while the workspace is at
  `1.27.8`) exactly as the release will write it: only the sections that
  have notes, in that release's order. One line on stderr names the version
  shown. `dart run tool/changelog.dart --preview 1.27.9` shows a patch
  instead. When CHANGELOG.md or a fragment is refused, it prints the
  problems and exits 1.
- `dart run tool/changelog_check.dart` makes the same check of the input in
  CI, and asks for an upgrade note when a change adds an `export`. With
  `--fragments-only` it also refuses a note added to `## Unreleased` of
  CHANGELOG.md (the opening paragraph is still written there).
- `dart run tool/changelog_selftest.dart` tests the three tools, the
  example above included.

This file is not a fragment.
