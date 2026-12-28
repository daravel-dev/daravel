/// The `## Unreleased` section of CHANGELOG.md and the notes of `changelog.d/`.
///
/// `main` always carries an `## Unreleased` section with the three
/// sub-headers of [unreleasedTemplate], so a pull request only adds lines
/// under one of them and two pull requests no longer both create the
/// section. `tool/release.dart` turns it into the version's section with
/// [releaseChangelog] and puts a fresh empty one above it.
///
/// The notes can also come one file per pull request from `changelog.d/`
/// ([readFragments]), and a release writes them in the order of its kind
/// ([releaseSections], [assembleRelease]): a patch as 1.27.5 to 1.27.8, a
/// minor or major release as 1.24.0 to 1.27.0.
///
/// Every line of the notes that has text reaches the version's section
/// exactly once, or the input is refused with the file, the line number
/// and the line ([validateReleaseInput]): `--preview`,
/// `tool/changelog_check.dart` and `tool/release.dart` all go through that
/// one function. Empty lines are kept inside a code block and between the
/// paragraphs of the opening, and nowhere else ([assembleRelease]).
library;

import 'dart:convert';
import 'dart:io';

import 'release.dart' show previewCommand;

/// How text that git prints is decoded: as UTF-8, which is what the files
/// of the repository are read as. The default of `Process.run` is the
/// system's encoding, on Windows a code page, in which a note with `→` or
/// `é` read from a commit differs from the same note read from its file.
const Encoding gitText = utf8;

/// How a message of git is decoded for showing it: as UTF-8, and a byte
/// that is none does not fail the tool while it reports a failure.
const Encoding gitMessage = Utf8Codec(allowMalformed: true);

/// Says, under `### Changed`, what an upgrade can change for an
/// application. A pull request that adds a name to a package's public
/// library adds a line under it ([upgradeNoteProblems]).
const String upgradeLabel =
    '**Upgrading can change what an application sees:**';

/// The empty section `main` keeps at the top of CHANGELOG.md.
const String unreleasedTemplate =
    '## Unreleased\n'
    '\n'
    '### Added\n'
    '\n'
    '### Changed\n'
    '\n'
    '$upgradeLabel\n'
    '\n'
    '### Fixed\n'
    '\n';

/// [text] as the functions of this library read it: without a byte order
/// mark at its start and with `\n` line endings (for `\r\n`; normalizing
/// twice changes nothing more).
String normalizeChangelogText(String text) {
  final mark = String.fromCharCode(0xFEFF);
  final start = text.startsWith(mark) ? text.substring(1) : text;
  return start.replaceAll(_lineEnding, '\n');
}

final RegExp _lineEnding = RegExp(r'\r+\n');

/// Fenced code blocks, followed line by line as CommonMark reads them.
/// Inside one, `#` lines and `- ` lines are text of the note, not headers
/// or notes.
///
/// A block opens with a line whose text, after its indentation, starts
/// with at least three backticks or at least three tildes (an info string
/// may follow). Only a line of the same character, at least as many times
/// and with nothing after it but spaces, closes it: a shorter fence, the
/// other character, or a fence followed by text is a line of the block.
final class _Fences {
  String _character = '';
  int _length = 0;

  /// Whether the next line is inside a block.
  bool get inside => _length > 0;

  /// Outside a block: whether [line] opens one (and so is its first line).
  bool opens(String line) {
    final text = line.trimLeft();
    for (final character in const ['`', '~']) {
      var length = 0;
      while (length < text.length && text[length] == character) {
        length++;
      }
      if (length >= 3) {
        _character = character;
        _length = length;
        return true;
      }
    }
    return false;
  }

  /// Inside a block: reads [line], which closes the block or stays in it.
  void read(String line) {
    final text = line.trim();
    if (text.length >= _length &&
        text.split('').every((character) => character == _character)) {
      _length = 0;
    }
  }

  /// Reads [line]; whether it is a line of a code block (its fences too).
  bool takes(String line) {
    if (inside) {
      read(line);
      return true;
    }
    return opens(line);
  }
}

/// [line] in quotes for a message, a stray carriage return made visible.
String _quoted(String line) => '"${line.replaceAll('\r', r'\r')}"';

/// The header of a released version. Without the version the workspace is
/// at, `## Unreleased` is taken to end at the first of these.
final RegExp _versionHeader = RegExp(r'^## \d+\.\d+\.\d+([-+ ].*)?$');

/// A version a release can have, as Semantic Versioning 2.0.0 writes it:
/// `MAJOR.MINOR.PATCH` (`1.28.0`), each a number without leading zeros,
/// and optionally a pre-release (`1.28.0-rc.1`, `1.28.0-beta-1`): a `-`,
/// then identifiers of `[0-9A-Za-z-]` separated by dots, a numeric one
/// without leading zeros. No build metadata (`1.28.0+1`): pub.dev and the
/// tags name a release by its version alone. What `tool/release.dart` and
/// `--preview` accept; groups 1 to 3 are the numbers, group 4 the
/// pre-release without its `-`.
final RegExp releaseVersion = RegExp(
  r'^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)'
  r'(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)'
  r'(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?$',
);

/// What a message says of a version that [releaseVersion] refuses.
const String notAVersion =
    'not a version (1.2.3, or 1.2.3-rc.1; no leading zeros, no "+build")';

RegExpMatch _version(String version) =>
    releaseVersion.firstMatch(version) ??
    (throw ArgumentError.value(version, 'version', notAVersion));

/// Whether [version] is a patch release: `x.y.z` with `z > 0` (a
/// pre-release of one too, `1.27.9-rc.1`). `x.y.0` is a minor or major
/// release. Throws an [ArgumentError] when [version] is not a
/// [releaseVersion].
bool isPatchRelease(String version) => _version(version)[3] != '0';

/// Compares two [releaseVersion]s by the precedence of Semantic Versioning:
/// negative when [a] comes before [b], zero when they are the same
/// release, positive when [a] comes after. The numbers decide first; with
/// the same numbers a pre-release comes before the release (`1.28.0-rc.1`
/// before `1.28.0`), and two pre-releases compare identifier by identifier
/// (numbers by value and before words, words by their characters, fewer
/// identifiers first). Throws an [ArgumentError] when either is not a
/// [releaseVersion].
int compareReleaseVersions(String a, String b) {
  final x = _version(a);
  final y = _version(b);
  for (var group = 1; group <= 3; group++) {
    // BigInt: the length of a number cannot make the comparison wrong.
    final order = BigInt.parse(x[group]!).compareTo(BigInt.parse(y[group]!));
    if (order != 0) {
      return order;
    }
  }
  final before = x[4];
  final after = y[4];
  if (before == null || after == null) {
    return before == after ? 0 : (before == null ? 1 : -1);
  }
  final left = before.split('.');
  final right = after.split('.');
  final digits = RegExp(r'^\d+$');
  for (var i = 0; i < left.length && i < right.length; i++) {
    final leftNumber = digits.hasMatch(left[i]);
    final rightNumber = digits.hasMatch(right[i]);
    final order = leftNumber && rightNumber
        ? BigInt.parse(left[i]).compareTo(BigInt.parse(right[i]))
        : leftNumber != rightNumber
        ? (leftNumber ? -1 : 1)
        : left[i].compareTo(right[i]);
    if (order != 0) {
      return order;
    }
  }
  return left.length.compareTo(right.length);
}

/// The `### ` sections of the notes of [version], in the order
/// [assembleRelease] writes them (the opening paragraphs come before them;
/// the upgrade label and its notes are the end of `Changed`). This is the
/// one place where the order of a release is decided:
///
/// - a patch release ([isPatchRelease]) is read for what it repairs:
///   `Security`, `Fixed`, `Added`, `Changed`, as 1.27.5 to 1.27.8;
/// - a minor or major release is read for what it brings: `Security`,
///   `Added`, `Changed`, `Fixed`, as 1.24.0 to 1.27.0 (which had no
///   `Security` section; it comes first in either kind). The minors
///   before them, 1.20.0 to 1.23.0, were written by hand in other orders.
List<String> releaseSections(String version) => isPatchRelease(version)
    ? const ['Security', 'Fixed', 'Added', 'Changed']
    : const ['Security', 'Added', 'Changed', 'Fixed'];

/// The prefix of a breaking note: the upgrade note of a change that
/// Daravel ships only in a minor release of 1.x, never in a patch
/// ([breakingNoteProblems]). Written exactly so, then the text; any other
/// spelling is refused ([_breakingLookalike]).
const String breakingPrefix = 'Breaking: ';

/// A note that means to mark a breaking change: `breaking` in any case,
/// with emphasis, brackets or spaces around it and `change` or `changes`
/// after it, followed by a colon, a dash, or the end of its emphasis or
/// brackets (`- Breaking change: …`, `- BREAKING CHANGE: …`,
/// `- **BREAKING** …`, `- [Breaking] …`, `- Breaking — …`). The exact
/// [breakingPrefix] matches too; [_noteProblem] lets that one through.
/// `- Not breaking: …` and `- Breaking out of a loop: …` do not match.
final RegExp _breakingLookalike = RegExp(
  r'^[\s*_\[(]*breaking(?:[\s*_]+changes?)?'
  r'(?:[*_\])]+|\s*[:—–]|\s+-\s)',
  caseSensitive: false,
);

/// The word in capitals at the start of a note (`- BREAKING …`): a marker
/// too, whatever follows it.
final RegExp _breakingCapitals = RegExp(r'^[\s*_\[(]*BREAKING\b');

/// A note written as a breaking note: [breakingPrefix], then its text.
final RegExp _breakingExact = RegExp(r'^Breaking: \S');

/// Why [input] cannot be released as [version]: one problem per
/// `- Breaking: ` note ([breakingPrefix]) when [version] is a patch
/// release, or a pre-release of one ([isPatchRelease]), each naming the
/// file, the line number and the line, and the minor release to make
/// instead. The notes by hand under `## Unreleased` of CHANGELOG.md come
/// first, then those of the fragments. A minor or major release takes them
/// (#857). Any other spelling of the marker is refused in the input itself
/// ([_noteProblem]), so only the exact prefix is looked for here.
List<String> breakingNoteProblems(String version, ReleaseInput input) {
  if (!isPatchRelease(version)) {
    return const [];
  }
  // After a pre-release of a minor (1.28.0-rc.1) that minor takes them.
  final minor = nextMinorAfter(input.currentVersion ?? version);
  String problem(String where, String line, String what) =>
      '$where: ${_quoted(line)} is a breaking change, and $version is a '
      'patch release: breaking changes ship only in a minor release '
      '($minor) with their "- Breaking:" upgrade note, never in a patch. '
      'Release $minor instead, or keep this $what out of the patch.';
  final byHand = _scan(input.changelog, input.currentVersion);
  return [
    if (byHand != null)
      for (final (i, line) in byHand.noteLines.indexed)
        if (line.startsWith('- $breakingPrefix'))
          problem('CHANGELOG.md:${byHand.noteNumbers[i]}', line, 'note'),
    for (final MapEntry(key: fileName, value: text)
        in input.fragmentFiles.entries)
      for (final (i, line) in normalizeChangelogText(text).split('\n').indexed)
        if (line.startsWith('- $breakingPrefix'))
          problem('$fragmentsDirectory/$fileName:${i + 1}', line, 'fragment'),
  ];
}

/// The minor release after [current] (`1.27.8` gives `1.28.0`, and so does
/// its own pre-release `1.28.0-beta.1`): the version `--preview` shows
/// when it is given none. Null when [current] is not a [releaseVersion].
String? nextMinorAfter(String current) {
  final match = releaseVersion.firstMatch(current);
  if (match == null) {
    return null;
  }
  return match[4] != null && !isPatchRelease(current)
      ? '${match[1]}.${match[2]}.${match[3]}'
      : '${match[1]}.${BigInt.parse(match[2]!) + BigInt.one}.0';
}

/// What is wrong with [line] whatever it is: a carriage return that is not
/// part of a line ending would hide the text after it.
String? _carriageReturn(String where, String line) => line.contains('\r')
    ? '$where: ${_quoted(line)} holds a carriage return (shown as \\r) '
          'that is not part of a line ending; end the line there or remove it.'
    : null;

/// A note that means to be a security note but is not written as one:
/// `security:` in another case, without the space, with emphasis around
/// it or a space before the colon. It would stay under its own section.
final RegExp _securityLookalike = RegExp(
  r'^[\s*_]*security[\s*_]*:',
  caseSensitive: false,
);

/// What is wrong with note [line] (a line that starts with `- `) under
/// [section], one of `Security` and [fragmentSections]:
///
/// - it has no text;
/// - it is `- Security: ` and no more: nothing to put under
///   `### Security`;
/// - it starts with `security:` in any spelling but [securityPrefix]
///   followed at once by its text (`- security: x`, `- Security:x`,
///   `- **Security:** x`, `- Security:  x`): a release would leave it
///   where it is, a security note among the fixes;
/// - it is a `- Security: ` note among the upgrade notes, which are never
///   moved;
/// - it marks a breaking change in any spelling but [breakingPrefix]
///   followed at once by its text (`- Breaking change: x`,
///   `- **BREAKING** x`, `- Breaking:x`): a patch release looks for that
///   prefix alone ([breakingNoteProblems]).
String? _noteProblem(String where, String line, String section) {
  final text = line.substring(2);
  if (text.trim().isEmpty) {
    return '$where: ${_quoted(line)}: the note is empty.';
  }
  if (!text.startsWith(securityPrefix)) {
    if (_securityLookalike.hasMatch(text)) {
      return '$where: ${_quoted(line)}: a security note starts with exactly '
          '"- $securityPrefix" (a capital S, the colon, one space, no '
          'emphasis) and then its text; as written, the note would stay '
          'under its own section.';
    }
    return (_breakingLookalike.hasMatch(text) ||
                _breakingCapitals.hasMatch(text)) &&
            !_breakingExact.hasMatch(text)
        ? '$where: ${_quoted(line)}: a breaking note starts with exactly '
              '"- $breakingPrefix" (a capital B, the colon, one space, no '
              'emphasis, no "change") and then its text, so that a patch '
              'release can refuse it; a note about a name that reads so '
              'puts the name in backticks.'
        : null;
  }
  final rest = text.substring(securityPrefix.length);
  if (rest.trim().isEmpty) {
    return '$where: ${_quoted(line)}: the note has no text after '
        '"$securityPrefix".';
  }
  if (rest.trimLeft() != rest) {
    return '$where: ${_quoted(line)}: one space follows "Security:", then '
        'the text of the note.';
  }
  if (section == 'Upgrade notes') {
    return '$where: ${_quoted(line)}: a "- $securityPrefix" note among the '
        'upgrade notes would stay there. Write the security note under '
        '"### Fixed" (a release moves it under "### Security") and say '
        'here what an upgrade changes, without the prefix.';
  }
  return null;
}

const String _noUnreleased =
    'CHANGELOG.md has no "## Unreleased" section above the releases.';

const String _noNotes =
    'CHANGELOG.md has no notes under "## Unreleased" and changelog.d/ no '
    'fragment; write them first.';

/// The `## Unreleased` section of a changelog, read once: where it is,
/// what is wrong with its lines, and its notes by section.
final class _Unreleased {
  _Unreleased(this.lines, this.start);

  /// The lines of the whole (normalized) file.
  final List<String> lines;

  /// The index in [lines] of `## Unreleased`.
  final int start;

  /// The index in [lines] of the next version's header, or `lines.length`
  /// when `## Unreleased` is the last section of the file.
  late final int end;

  /// What is wrong with a line, each with its 1-based line number.
  final List<String> problems = [];

  /// The sub-headers (and the upgrade label) the section has.
  final Set<String> headers = {};

  /// The opening paragraphs: the text above the first sub-header, with the
  /// empty lines between its paragraphs (an empty string each).
  final List<String> intro = [];

  /// The lines of each section: notes, each followed by its own lines.
  final Map<String, List<String>> notes = {
    for (final s in ['Security', ...fragmentSections]) s: <String>[],
  };

  /// The first line of every note, as written, in the file's order (the
  /// lines under a note, a code block and the opening paragraphs are not
  /// notes).
  final List<String> noteLines = [];

  /// The 1-based line number of each of [noteLines], in the same order.
  final List<int> noteNumbers = [];

  /// Adds note [line] of [section] where it belongs; returns that list. A
  /// `- Security: ` note goes under `Security` without the prefix, also
  /// when it was written under `### Security` by hand; among the upgrade
  /// notes it is a problem ([_noteProblem]) and stays.
  List<String> add(String section, String line) {
    if (section != 'Upgrade notes' && line.startsWith('- $securityPrefix')) {
      final rest = line.substring(2 + securityPrefix.length);
      final security = notes['Security']!;
      return security..add(
        rest.isEmpty ? '- ' : '- ${rest[0].toUpperCase()}${rest.substring(1)}',
      );
    }
    return notes[section]!..add(line);
  }

  /// The text under `## Unreleased`, as it is in the file.
  String get body =>
      lines.sublist(start + 1, end).map((line) => '$line\n').join();
}

/// Reads `## Unreleased` of [changelog] (normalized), or null when there
/// is none. Fenced code blocks are followed from the top of the file.
///
/// The section ends at the header of [currentVersion], the version the
/// workspace is at (`## 1.2.3`, a space and text may follow), or at the
/// end of the file; any other `## ` line under it is a problem, another
/// version's header too. Without [currentVersion] (for a reader that only
/// looks, and cannot know it) it ends at the first version header.
_Unreleased? _scan(String changelog, [String? currentVersion]) {
  final lines = changelog.split('\n');
  var start = -1;
  final fences = _Fences();
  for (var i = 0; i < lines.length; i++) {
    if (!fences.takes(lines[i]) && lines[i] == '## Unreleased') {
      start = i;
      break;
    }
  }
  if (start == -1) {
    return null;
  }
  final section = _Unreleased(lines, start);
  String where(int i) => 'CHANGELOG.md:${i + 1}: ${_quoted(lines[i])}';
  bool endsSection(String line) => currentVersion == null
      ? _versionHeader.hasMatch(line)
      : line == '## $currentVersion' || line.startsWith('## $currentVersion ');

  // The section a line belongs to; null above the first sub-header.
  String? current;
  // Under a header that was refused: its lines are not judged again.
  var refused = false;
  // The note the next continuation line belongs to.
  List<String>? last;
  // Where the lines of an open code block go (nowhere when the line that
  // opened it was refused).
  List<String>? block;
  var fenceStart = -1;
  // The empty lines right above the line being read.
  var blanks = 0;
  var end = lines.length;
  for (var i = start + 1; i < lines.length; i++) {
    final line = lines[i];
    if (fences.inside) {
      block?.add(line);
      fences.read(line);
      final stray = _carriageReturn('CHANGELOG.md:${i + 1}', line);
      if (stray != null) {
        section.problems.add(stray);
      }
      continue;
    }
    if (endsSection(line)) {
      end = i;
      break;
    }
    final stray = _carriageReturn('CHANGELOG.md:${i + 1}', line);
    if (stray != null) {
      // Not judged further: what follows the carriage return is hidden.
      section.problems.add(stray);
      blanks = 0;
      continue;
    }
    if (line.trim().isEmpty) {
      blanks++;
      continue;
    }
    final header = switch (line) {
      '### Security' => 'Security',
      '### Added' => 'Added',
      '### Changed' => 'Changed',
      upgradeLabel => 'Upgrade notes',
      '### Fixed' => 'Fixed',
      _ => null,
    };
    block = null;
    if (header != null) {
      current = header;
      refused = false;
      last = null;
      section.headers.add(line);
    } else if (line.startsWith('## ')) {
      section.problems.add(
        '${where(i)} under "## Unreleased" is neither a sub-header '
        '("### Security", "### Added", "### Changed", "### Fixed") nor '
        '${currentVersion == null ? 'the header of a released version '
                  '("## 1.2.3")' : 'the header that ends the section, '
                  '"## $currentVersion" (the version the workspace is at)'}.',
      );
      refused = true;
      last = null;
    } else if (line.startsWith('#')) {
      section.problems.add(
        'CHANGELOG.md:${i + 1}: unknown header ${_quoted(line)} under '
        '"## Unreleased" (expected "### Security", "### Added", '
        '"### Changed" or "### Fixed").',
      );
      refused = true;
      last = null;
    } else if (refused) {
      // Reported with its header.
    } else if (line.startsWith('* ')) {
      section.problems.add(
        '${where(i)}: a note starts with "- ", not with "* ".',
      );
    } else if (current == null) {
      // The opening keeps the empty lines between its paragraphs, as many
      // as were written (a line of spaces is an empty line).
      if (section.intro.isNotEmpty) {
        section.intro.addAll(List.filled(blanks, ''));
      }
      section.intro.add(line);
      block = section.intro;
    } else if (line.startsWith('- ')) {
      final wrong = _noteProblem('CHANGELOG.md:${i + 1}', line, current);
      if (wrong != null) {
        section.problems.add(wrong);
      }
      section.noteLines.add(line);
      section.noteNumbers.add(i + 1);
      last = section.add(current, line);
      block = last;
    } else if (last != null &&
        (line.startsWith(' ') || line.startsWith('\t') || blanks == 0)) {
      // A note's continuation line stays with the note.
      last.add(line);
      block = last;
    } else {
      section.problems.add(
        '${where(i)}: text under a sub-header is a "- " note or the '
        'continuation of one (indented, or on the line right after it); '
        'the opening paragraph goes above the first sub-header.',
      );
    }
    if (fences.opens(line)) {
      fenceStart = i;
    }
    blanks = 0;
  }
  if (fences.inside) {
    section.problems.add(
      '${where(fenceStart)}: this code block is never closed.',
    );
  }
  section.end = end;
  return section;
}

/// The text under `## Unreleased`, or `null` when there is no such section.
/// The section ends at the header of [currentVersion] (see
/// [unreleasedInputProblems]) or, without it, at the first version header.
String? unreleasedBody(String changelog, {String? currentVersion}) =>
    _scan(normalizeChangelogText(changelog), currentVersion)?.body;

/// Whether [body] holds at least one note (a `- ` line outside a code
/// block).
bool hasNotes(String body) {
  final fences = _Fences();
  for (final line in normalizeChangelogText(body).split('\n')) {
    if (!fences.takes(line) && line.startsWith('- ')) {
      return true;
    }
  }
  return false;
}

/// What is wrong with the `## Unreleased` section of [changelog]: missing,
/// or without one of its sub-headers or the upgrade label.
List<String> unreleasedProblems(String changelog, {String? currentVersion}) {
  final section = _scan(normalizeChangelogText(changelog), currentVersion);
  if (section == null) {
    return [_noUnreleased];
  }
  return [
    for (final header in [
      '### Added',
      '### Changed',
      '### Fixed',
      upgradeLabel,
    ])
      if (!section.headers.contains(header))
        '"## Unreleased" in CHANGELOG.md lacks "$header".',
  ];
}

/// Everything wrong with the `## Unreleased` section of [changelog]: what
/// [unreleasedProblems] finds, and each line that a release could not
/// place, with its 1-based line number in `CHANGELOG.md` and its text:
///
/// - a `## ` line other than `## <currentVersion>` (a space and text may
///   follow it), the header of the version the workspace is at, where the
///   section ends: a header of another version would end it early or late
///   and leave notes out of the release;
/// - a `#` header other than `### Security`, `### Added`, `### Changed`
///   and `### Fixed`;
/// - a `* ` bullet;
/// - text under a sub-header that is neither a `- ` note nor the
///   continuation of one;
/// - a note without text (`- `), a `- Security: ` note with nothing after
///   the prefix, a note that starts with `security:` in another spelling
///   than `- Security: ` and its text, and a `- Security: ` note among the
///   upgrade notes ([_noteProblem]);
/// - a carriage return that is not part of a line ending;
/// - a code block that is never closed.
///
/// Inside a fenced code block (backticks or tildes, closed by a fence of
/// the same character that is at least as long) every line is text of the
/// note it belongs to.
List<String> unreleasedInputProblems(
  String changelog, {
  required String currentVersion,
}) {
  final text = normalizeChangelogText(changelog);
  return [
    ...unreleasedProblems(text, currentVersion: currentVersion),
    ...?_scan(text, currentVersion)?.problems,
  ];
}

/// The notes listed under [upgradeLabel] in the `## Unreleased` section of
/// [changelog]: the `- ` lines after it, up to the next header.
List<String> upgradeNotes(String changelog, {String? currentVersion}) => [
  for (final line
      in _scan(
            normalizeChangelogText(changelog),
            currentVersion,
          )?.notes['Upgrade notes'] ??
          const <String>[])
    if (line.startsWith('- ')) line,
];

/// The `daravelVersion` declared in [source] (the text of
/// `packages/daravel/lib/src/foundation/version.dart`), or null.
String? daravelVersionIn(String source) =>
    RegExp(r"""const String daravelVersion = '([^']+)';""")
        .firstMatch(source)?[1];

/// The notes listed under [upgradeLabel] in the `## <version>` section of
/// [changelog], as [releaseChangelog] leaves them: the `- ` lines after the
/// label, up to the next header.
List<String> releasedUpgradeNotes(String changelog, String version) {
  final lines = normalizeChangelogText(changelog).split('\n');
  final section = lines.indexOf('## $version');
  if (section == -1) {
    return const [];
  }
  final body = lines
      .skip(section + 1)
      .takeWhile((l) => !l.startsWith('## '))
      .toList();
  final start = body.indexOf(upgradeLabel);
  if (start == -1) {
    return const [];
  }
  return [
    for (final line
        in body.skip(start + 1).takeWhile((l) => !l.startsWith('#')))
      if (line.startsWith('- ')) line,
  ];
}

/// The problem when a pull request adds [addedExports] (lines that start
/// with `export` in a package's top-level library) but leaves the upgrade
/// notes of [baseChangelog] as they are in [headChangelog]: a new public
/// name can clash with a class of the same name in an application, as
/// `LegacyKey` did in 1.23.0.
///
/// [releasedVersion] is set for a release commit (the version changed and
/// `## Unreleased` holds no note, as `tool/release.dart` leaves it): the
/// notes of [headChangelog] are then those under `## <releasedVersion>`,
/// where the release moved them, and no other version's. It is set as well
/// for a change made before that release has its tag, when [baseVersion] is
/// that version already: what counts is then a note that is new there, or in
/// a fragment, for the release after it.
///
/// The upgrade notes of [baseFragments] and [headFragments] (in
/// `changelog.d/`) count as well ([allUpgradeNotes]). [baseVersion] and
/// [headVersion] are the versions the workspace is at on either side,
/// where each `## Unreleased` ends.
List<String> upgradeNoteProblems({
  required String baseChangelog,
  required String headChangelog,
  required List<String> addedExports,
  String? releasedVersion,
  List<Fragment> baseFragments = const [],
  List<Fragment> headFragments = const [],
  String? baseVersion,
  String? headVersion,
}) {
  if (addedExports.isEmpty) {
    return const [];
  }
  final hasNoTag = releasedVersion != null && releasedVersion == baseVersion;
  final before = [
    if (hasNoTag) ...releasedUpgradeNotes(baseChangelog, releasedVersion),
    ...allUpgradeNotes(
      baseChangelog,
      baseFragments,
      currentVersion: baseVersion,
    ),
  ];
  final after = [
    if (releasedVersion != null)
      ...releasedUpgradeNotes(headChangelog, releasedVersion),
    if (releasedVersion == null || hasNoTag)
      ...allUpgradeNotes(
        headChangelog,
        headFragments,
        currentVersion: headVersion,
      ),
  ];
  final changed =
      before.length != after.length ||
      [for (var i = 0; i < after.length; i++) before[i] != after[i]]
          .any((c) => c);
  if (changed) {
    return const [];
  }
  final section = releasedVersion == null
      ? '## Unreleased'
      : '## $releasedVersion';
  return [
    'This change adds to a package\'s public API:\n'
        '${addedExports.map((e) => '  $e').join('\n')}\n'
        'Say under "$upgradeLabel" in "$section" of CHANGELOG.md (or under '
        '"### Upgrade notes" of your fragment in changelog.d/) which '
        'names are new, so an application with a class of the same name '
        'knows to hide it in the import (see docs/guide/releases.md).',
  ];
}

/// The `export` lines a unified diff adds (`+export ...`), with their file.
List<String> addedExportsIn(String diff) {
  final added = <String>[];
  String? file;
  for (final line in diff.split('\n')) {
    if (line.startsWith('+++ ')) {
      file = line.startsWith('+++ b/') ? line.substring(6) : null;
    } else if (file != null &&
        line.startsWith('+') &&
        line.substring(1).trimLeft().startsWith('export ')) {
      added.add('$file: ${line.substring(1).trim()}');
    }
  }
  return added;
}

/// The names that the API surface [head] of a package (the text of its
/// `api/<package>.txt`, tool/api/surface.dart) exports and [released], the
/// same file at the last release, did not: each `lib <library> <name>` line
/// that is new, as (library, name).
///
/// A setter, listed as `name=`, goes by its name, as a note writes it and an
/// application's own declaration clashes with it.
///
/// The names of a library that is new itself are left out: no application
/// imports it yet, so they can clash with nothing.
List<(String, String)> newPublicNames(String released, String head) {
  Set<(String, String)> exported(String surface) => {
    for (final line in normalizeChangelogText(surface).split('\n'))
      if (line.split(' ') case ['lib', final library, final name, ...])
        (
          library,
          name.endsWith('=') ? name.substring(0, name.length - 1) : name,
        ),
  };
  final before = exported(released);
  final libraries = {for (final (library, _) in before) library};
  return [
    for (final entry in exported(head))
      if (libraries.contains(entry.$1) && !before.contains(entry)) entry,
  ];
}

/// The names that stand in backticks in an upgrade note written since
/// [releasedVersion]: under [upgradeLabel] in a section of [changelog] above
/// the header of that version (`## Unreleased`, and in a release commit the
/// new version's), or under `### Upgrade notes` of one of [fragments].
///
/// `Name`, `Name()` and `Name<T>` all name `Name`; `Other.name` names
/// `Other` only. A code block names nothing, and a `#` line in one is no
/// header.
Set<String> namesInUpgradeNotes(
  String changelog,
  List<Fragment> fragments, {
  required String releasedVersion,
}) {
  final notes = <String>[
    for (final fragment in fragments) ...?fragment.lines['Upgrade notes'],
  ];
  final header = '## $releasedVersion';
  final fences = _Fences();
  var inNotes = false;
  for (final line in normalizeChangelogText(changelog).split('\n')) {
    if (fences.takes(line)) {
      continue;
    }
    if (line == header || line.startsWith('$header ')) {
      break;
    }
    if (line == upgradeLabel || line.startsWith('#')) {
      inNotes = line == upgradeLabel;
    } else if (inNotes) {
      notes.add(line);
    }
  }
  return {
    for (final note in notes)
      for (final code in _codeSpan.allMatches(note))
        for (final name in _identifier.allMatches(code[1]!)) name[0]!,
  };
}

final RegExp _codeSpan = RegExp('`([^`]+)`');
final RegExp _identifier = RegExp(r'(?<![\w$.])[A-Za-z_$][\w$]*');

/// [changelog] with `## Unreleased` released as [version]: the section's
/// notes with those of [fragments], arranged by [assembleRelease] in the
/// order of [version]'s kind ([releaseSections]), under `## <version>`,
/// without the sub-headers (and the upgrade label) that stayed empty, and
/// a fresh [unreleasedTemplate] above it.
///
/// [currentVersion] is the version the workspace is at, whose header ends
/// `## Unreleased`. Throws a [StateError] with the lines of
/// [unreleasedInputProblems] when there are any, and when there is no note
/// to release; an [ArgumentError] when [version] is not a
/// [releaseVersion].
String releaseChangelog(
  String changelog,
  String version, {
  required String currentVersion,
  List<Fragment> fragments = const [],
}) {
  final text = normalizeChangelogText(changelog);
  final notes = assembleRelease(
    text,
    fragments,
    currentVersion: currentVersion,
    version: version,
  );
  final section = _scan(text, currentVersion)!;
  // Notes, not lines that look like one: a list in the opening paragraphs
  // is no note, and an opening alone is nothing to release.
  final count = fragments.fold(
    section.noteLines.length,
    (sum, f) => sum + f.lines.values.fold(0, (n, lines) => n + lines.length),
  );
  if (count == 0) {
    throw StateError(_noNotes);
  }
  final before = section.lines
      .sublist(0, section.start)
      .map((line) => '$line\n')
      .join();
  final after = section.lines.sublist(section.end).join('\n');
  final released = '$before$unreleasedTemplate## $version\n\n$notes';
  // As the last section of the file, it ends the file with one newline.
  return after.isEmpty ? '${released.trimRight()}\n' : '$released$after';
}

/// The sections a fragment may have, in the order a fragment's notes are
/// read (the order a release writes them in is [releaseSections]).
const List<String> fragmentSections = [
  'Added',
  'Changed',
  'Upgrade notes',
  'Fixed',
];

/// The directory of the fragments: `changelog.d/<slug>.md`, one per pull
/// request (Blueprint #142, ADR-038). `README.md` there is not a fragment.
const String fragmentsDirectory = 'changelog.d';

/// The prefix of a note that [assembleRelease] puts under `### Security`.
const String securityPrefix = 'Security: ';

final RegExp _slug = RegExp(r'^[a-z0-9][a-z0-9-]*$');

/// One pull request's notes: [lines] by section of [fragmentSections].
final class Fragment {
  /// The fragment [name] (its slug) with [lines].
  const Fragment(this.name, this.lines);

  /// The slug: the file name without `.md`.
  final String name;

  /// The `- ` lines of each section, in the file's order.
  final Map<String, List<String>> lines;
}

/// What is wrong with fragment [fileName] holding [text]: a file in a
/// directory under `changelog.d/` ([fileName] is then its path from
/// there, with `/`), a name that is not a slug, a header other than those
/// of [fragmentSections], a section without a `- ` line, text outside the
/// lists (a code block too: a fragment's notes are one line each), a `## `
/// header, a note without text or with a security prefix that a release
/// would not act on ([_noteProblem]), a carriage return that is not part
/// of a line ending, an empty file. Each line's problem names the line and
/// its text.
List<String> fragmentProblems(String fileName, String text) {
  final problems = <String>[];
  final where = '$fragmentsDirectory/$fileName';
  if (fileName.contains('/')) {
    // Its notes would never be read: a release takes the files of
    // changelog.d/ itself.
    return [
      '$where: a fragment is a file of $fragmentsDirectory/ itself; this '
          'one is in a directory under it, where no release reads it. Move '
          'it up.',
    ];
  }
  if (!fileName.endsWith('.md') ||
      !_slug.hasMatch(fileName.substring(0, fileName.length - 3))) {
    problems.add(
      '$where: name it <slug>.md, the slug in lower case letters, digits '
      'and dashes (the branch name, say).',
    );
  }
  String? section;
  final counts = <String, int>{};
  final fences = _Fences();
  for (final (i, line) in normalizeChangelogText(text).split('\n').indexed) {
    final stray = _carriageReturn('$where:${i + 1}', line);
    if (stray != null) {
      problems.add(stray);
      continue;
    }
    if (fences.takes(line)) {
      if (line.trim().isEmpty) {
        continue;
      }
      problems.add(
        '$where:${i + 1}: ${_quoted(line)}: a fragment holds only "- " '
        'notes under its section headers.',
      );
      continue;
    }
    if (line.trim().isEmpty) {
      continue;
    }
    if (line.startsWith('### ')) {
      final name = line.substring(4).trim();
      if (!fragmentSections.contains(name)) {
        problems.add(
          '$where:${i + 1}: "### $name" is not a fragment section '
          '(${fragmentSections.map((s) => '"### $s"').join(', ')}).',
        );
      } else if (counts.containsKey(name)) {
        problems.add('$where:${i + 1}: "### $name" is there twice.');
      }
      section = name;
      counts[name] = 0;
      continue;
    }
    if (line.startsWith('#')) {
      problems.add(
        '$where:${i + 1}: ${_quoted(line)} is not a fragment section: only '
        '"### " section headers belong in a fragment '
        '(${fragmentSections.map((s) => '"### $s"').join(', ')}).',
      );
      continue;
    }
    if (section == null || !line.startsWith('- ')) {
      problems.add(
        '$where:${i + 1}: ${_quoted(line)}: a fragment holds only "- " '
        'notes under its section headers.',
      );
      continue;
    }
    final wrong = _noteProblem('$where:${i + 1}', line, section);
    if (wrong != null) {
      problems.add(wrong);
    }
    counts[section] = (counts[section] ?? 0) + 1;
  }
  if (counts.isEmpty) {
    problems.add('$where: the fragment has no notes.');
  }
  for (final MapEntry(:key, :value) in counts.entries) {
    if (value == 0 && fragmentSections.contains(key)) {
      problems.add('$where: "### $key" has no note.');
    }
  }
  return problems;
}

/// Fragment [name] from [text], which [fragmentProblems] found in order.
Fragment parseFragment(String name, String text) {
  final lines = <String, List<String>>{};
  String? section;
  for (final line in normalizeChangelogText(text).split('\n')) {
    if (line.startsWith('### ')) {
      section = line.substring(4).trim();
      lines.putIfAbsent(section, () => []);
    } else if (section != null && line.startsWith('- ')) {
      lines[section]!.add(line);
    }
  }
  return Fragment(name, lines);
}

/// The files of [directory] that are fragments, name → text, by name
/// (`README.md` is not one; none when there is no such directory). A file
/// in a directory under [directory] is there too, named by its path from
/// [directory] with `/`: [fragmentProblems] refuses it, where leaving it
/// out would lose its notes in silence.
Map<String, String> readFragmentFiles(Directory directory) {
  if (!directory.existsSync()) {
    return const {};
  }
  final base = directory.path.replaceAll(r'\', '/');
  final prefix = base.endsWith('/') ? base : '$base/';
  final files = {
    for (final entity in directory.listSync(recursive: true))
      if (entity is File)
        entity.path.replaceAll(r'\', '/').substring(prefix.length): entity,
  };
  return {
    for (final name in files.keys.toList()..sort())
      if (name != 'README.md')
        // Refused by its place alone, so whatever it holds is not read.
        name: name.contains('/') ? '' : files[name]!.readAsStringSync(),
  };
}

/// The fragments of [directory], by name; [problems] receives what is
/// wrong with any of them (an invalid one is left out).
List<Fragment> readFragments(Directory directory, {List<String>? problems}) =>
    _fragments(readFragmentFiles(directory), problems);

List<Fragment> _fragments(Map<String, String> files, List<String>? problems) {
  final fragments = <Fragment>[];
  for (final MapEntry(key: fileName, value: text) in files.entries) {
    final found = fragmentProblems(fileName, text);
    if (found.isNotEmpty) {
      problems?.addAll(found);
      continue;
    }
    fragments.add(
      parseFragment(fileName.substring(0, fileName.length - 3), text),
    );
  }
  return fragments;
}

/// What a release reads: CHANGELOG.md and the fragments, checked.
final class ReleaseInput {
  /// The [changelog] and [fragments] with their [problems], read from
  /// [fragmentFiles].
  const ReleaseInput(
    this.changelog,
    this.fragments,
    this.problems,
    this.currentVersion, {
    this.fragmentFiles = const {},
  });

  /// The text of CHANGELOG.md ([normalizeChangelogText]).
  final String changelog;

  /// The version the workspace is at: `## Unreleased` ends at its header.
  /// Null only when it could not be read, which is one of the [problems].
  final String? currentVersion;

  /// The valid fragments, in the order their files were given.
  final List<Fragment> fragments;

  /// The fragment files as they were read, file name → text, valid or
  /// not: where [breakingNoteProblems] finds a line's number.
  final Map<String, String> fragmentFiles;

  /// What is wrong with the input, each with its file, and for a line its
  /// 1-based number and text. A release is refused unless this is empty.
  final List<String> problems;
}

/// The one check of what a release reads, for `--preview`,
/// `tool/changelog_check.dart` and `tool/release.dart`: the text of
/// CHANGELOG.md ([unreleasedInputProblems]) and of each fragment in
/// [fragmentFiles], file name → text ([fragmentProblems]). A byte order
/// mark at the start and `\r\n` line endings are read as if absent.
///
/// [currentVersion] is the version the workspace is at (`daravelVersion`):
/// `## Unreleased` ends at its header and at no other, so it is not
/// optional here, nor in [assembleRelease] and [releaseChangelog].
ReleaseInput validateReleaseInput(
  String changelog, {
  required String currentVersion,
  Map<String, String> fragmentFiles = const {},
}) {
  final text = normalizeChangelogText(changelog);
  final problems = unreleasedInputProblems(
    text,
    currentVersion: currentVersion,
  );
  final fragments = _fragments(fragmentFiles, problems);
  return ReleaseInput(
    text,
    fragments,
    problems,
    currentVersion,
    fragmentFiles: fragmentFiles,
  );
}

/// Where `daravelVersion` is declared, from the root of the repository.
const String versionFile = 'packages/daravel/lib/src/foundation/version.dart';

/// [validateReleaseInput] of `CHANGELOG.md` and `changelog.d/` under
/// [root] (the current directory by default), with the version declared
/// in [versionFile] there.
ReleaseInput readReleaseInput({String root = '.'}) {
  final changelog = File('$root/CHANGELOG.md').readAsStringSync();
  final source = File('$root/$versionFile');
  final current = source.existsSync()
      ? daravelVersionIn(source.readAsStringSync())
      : null;
  if (current == null) {
    return ReleaseInput(normalizeChangelogText(changelog), const [], const [
      '$versionFile does not declare daravelVersion: the version the '
          'workspace is at says where "## Unreleased" of CHANGELOG.md ends.',
    ], null);
  }
  return validateReleaseInput(
    changelog,
    currentVersion: current,
    fragmentFiles: readFragmentFiles(Directory('$root/$fragmentsDirectory')),
  );
}

/// The upgrade notes of [changelog] and [fragments] together, in the order
/// [assembleRelease] writes them: what the rule on new exports counts.
List<String> allUpgradeNotes(
  String changelog,
  List<Fragment> fragments, {
  String? currentVersion,
}) => [
  ...upgradeNotes(changelog, currentVersion: currentVersion),
  for (final fragment in [
    ...fragments,
  ]..sort((a, b) => a.name.compareTo(b.name)))
    ...?fragment.lines['Upgrade notes'],
];

/// The notes of [version] from `## Unreleased` of [changelog] and
/// [fragments]: the text before the first sub-header (the opening
/// paragraphs, written by hand), then the sections in the order of
/// [releaseSections] for [version]. A patch release (`1.27.9`) has
/// `### Security`, `### Fixed`, `### Added` and `### Changed`; a minor or
/// major release (`1.28.0`) has `### Security`, `### Added`, `### Changed`
/// and `### Fixed`. In either, `### Changed` ends with [upgradeLabel] and
/// the upgrade notes. In each section the changelog's own notes come
/// first, then the fragments' by slug (the file name without `.md`, by
/// code unit: `a.md` before `a-b.md`, which a directory listing shows the
/// other way round). A note that starts with [securityPrefix] goes under
/// `### Security` without it, from any section; a line under a note that
/// does not start a new one stays with it, a fenced code block as it is.
/// A section without a note is left out, and so is the label without an
/// upgrade note.
///
/// Empty lines: the opening keeps those between its paragraphs, as many as
/// were written, and a code block keeps its own. Every other empty line
/// is dropped, also one inside a note written by hand (between a nested
/// list and the paragraph after it, say): the note's lines then follow
/// each other. A line of spaces counts as empty.
///
/// [currentVersion] is the version the workspace is at, whose header ends
/// `## Unreleased`. Throws a [StateError] with the lines of
/// [unreleasedInputProblems] when there are any: no line with text is
/// dropped or moved in silence. Throws an [ArgumentError] when [version]
/// is not a [releaseVersion].
String assembleRelease(
  String changelog,
  List<Fragment> fragments, {
  required String currentVersion,
  required String version,
}) {
  // Read first: a version that is not one is refused before the notes.
  final order = releaseSections(version);
  final text = normalizeChangelogText(changelog);
  final problems = unreleasedInputProblems(
    text,
    currentVersion: currentVersion,
  );
  if (problems.isNotEmpty) {
    throw StateError(problems.join('\n'));
  }
  final section = _scan(text, currentVersion)!;
  final sorted = [...fragments]..sort((a, b) => a.name.compareTo(b.name));
  for (final fragment in sorted) {
    for (final s in fragmentSections) {
      for (final line in fragment.lines[s] ?? const <String>[]) {
        section.add(s, line);
      }
    }
  }
  List<String> of(String name) => section.notes[name]!;
  final parts = [
    if (section.intro.isNotEmpty) section.intro.join('\n'),
    for (final name in order)
      if (name == 'Changed') ...[
        if (of('Changed').isNotEmpty || of('Upgrade notes').isNotEmpty)
          [
            '### Changed',
            if (of('Changed').isNotEmpty) of('Changed').join('\n'),
            // The label stays as long as a line stands under it.
            if (of('Upgrade notes').isNotEmpty) ...[
              upgradeLabel,
              of('Upgrade notes').join('\n'),
            ],
          ].join('\n\n'),
      ] else if (of(name).isNotEmpty)
        '### $name\n\n${of(name).join('\n')}',
  ];
  return parts.isEmpty
      ? ''
      : '${parts.map((p) => p.trimRight()).join('\n\n')}\n\n';
}

/// The notes a change adds by hand to `## Unreleased`: what
/// `--fragments-only` of `tool/changelog_check.dart` refuses. A note is the
/// first line of a `- ` note under a sub-header; a line under a note, a
/// code block and the opening paragraphs (a list in them too) are not.
///
/// The notes of [headChangelog] whose text [baseChangelog] does not have
/// are new, and those of the base that the head no longer has are gone
/// (the same text twice counts twice). A change that corrects a note has
/// one of each, so new notes are refused only when they outnumber the ones
/// that are gone: the result is then every new note, in the file's order,
/// and empty otherwise. Replacing one note by another is therefore allowed
/// as well; what the switch stops is a change that leaves more notes in
/// CHANGELOG.md than it found.
///
/// [baseVersion] and [headVersion] are the versions the workspace is at on
/// either side, where each `## Unreleased` ends.
List<String> addedUnreleasedNotes(
  String baseChangelog,
  String headChangelog, {
  String? baseVersion,
  String? headVersion,
}) {
  List<String> notes(String changelog, String? version) =>
      _scan(normalizeChangelogText(changelog), version)?.noteLines ??
      const <String>[];

  final left = <String, int>{};
  for (final note in notes(baseChangelog, baseVersion)) {
    left[note] = (left[note] ?? 0) + 1;
  }
  final added = <String>[];
  for (final note in notes(headChangelog, headVersion)) {
    final count = left[note] ?? 0;
    if (count > 0) {
      left[note] = count - 1;
    } else {
      added.add(note);
    }
  }
  final gone = left.values.fold(0, (sum, count) => sum + count);
  return added.length > gone ? added : const [];
}

/// How the CHANGELOG.md of a package that is not on pub.dev yet says so
/// under its `## Unreleased`: one line that starts with this. It keeps
/// `dart pub publish --dry-run` content (a package's changelog must name
/// its current version) until the package's first release, which removes
/// it ([releasePackageChangelog]).
const String notOnPubDevYet = 'Not on pub.dev yet:';

/// What a release makes of the CHANGELOG.md of one package
/// ([releasePackageChangelog]).
final class PackageChangelogRelease {
  /// The new [text], or the [problems] that stop the release.
  const PackageChangelogRelease({
    this.text,
    this.firstRelease = false,
    this.problems = const [],
  });

  /// The text to write; null when there are [problems].
  final String? text;

  /// Whether the [notOnPubDevYet] line was removed: the release publishes
  /// the package for the first time.
  final bool firstRelease;

  /// Why the release cannot write this file, each with the path and the
  /// 1-based line number.
  final List<String> problems;
}

/// The section of [version] in the changelog of the workspace, at its tag. Not
/// on main: the notes of a patch of an older minor come there later, and until
/// then the page would open at another version.
String _changelogOf(String version) =>
    'https://github.com/daravel-dev/daravel/blob/v$version/CHANGELOG.md'
    '#${version.replaceAll('.', '')}';

/// The CHANGELOG.md of a package ([text], at [path] from the root) for a
/// release of [version]:
///
/// - with a line `## <version>` it stays as it is;
/// - with a line `## Unreleased` (exactly that, outside a code block), the
///   notes written ahead become the version's: the header becomes
///   `## <version>`, and the one [notOnPubDevYet] line of that section,
///   with the empty line after it, is removed;
/// - with neither, an entry that points to the workspace's changelog goes
///   under `# Changelog`.
///
/// It refuses, with a problem and no text, whatever it could not do
/// exactly:
///
/// - a carriage return anywhere (CRLF line endings): the file is read and
///   written with LF only;
/// - a header that reads as the unreleased one but is not the line
///   `## Unreleased` (`### Unreleased`, `## [Unreleased]`, a space after
///   it), or that line twice;
/// - a [notOnPubDevYet] line inside a code block, a second such line, or
///   one whose sentence goes on in the next line (only a `- ` note, a
///   header or an empty line may follow it);
/// - an unreleased section without a `- ` note once that line is gone: the
///   version's section would be empty;
/// - no `# Changelog` header with an empty line after it, where the entry
///   would go.
///
/// A [notOnPubDevYet] line of another section is left alone.
PackageChangelogRelease releasePackageChangelog(
  String path,
  String text,
  String version,
) {
  final carriageReturn = text.indexOf('\r');
  if (carriageReturn != -1) {
    final line = '\n'.allMatches(text.substring(0, carriageReturn)).length + 1;
    return PackageChangelogRelease(
      problems: [
        '$path:$line: the file has a carriage return (CRLF line endings, '
            'or a stray one). A release reads and writes the changelog of '
            'a package with LF line endings only: convert the file.',
      ],
    );
  }
  final lines = text.split('\n');
  final fences = _Fences();
  final inBlock = [for (final line in lines) fences.takes(line)];
  final problems = <String>[];
  final unreleased = <int>[];
  var released = false;
  for (final (i, line) in lines.indexed) {
    if (inBlock[i]) {
      continue;
    }
    if (line == '## Unreleased') {
      unreleased.add(i);
    } else if (line.startsWith('#') &&
        line.toLowerCase().contains('unreleased')) {
      problems.add(
        '$path:${i + 1}: ${_quoted(line)} reads as the header of the '
        'unreleased notes but is not the line "## Unreleased" (two #, one '
        'space, nothing after the word): a release would not turn it into '
        '"## $version".',
      );
    } else if (line == '## $version') {
      released = true;
    }
  }
  if (unreleased.length > 1) {
    problems.add(
      '$path:${unreleased[1] + 1}: "## Unreleased" is there twice (the '
      'first at line ${unreleased.first + 1}); a release turns one section '
      'into "## $version".',
    );
  }
  if (problems.isNotEmpty) {
    return PackageChangelogRelease(problems: problems);
  }
  if (released) {
    return PackageChangelogRelease(text: text);
  }
  if (unreleased.isEmpty) {
    const header = '# Changelog\n\n';
    if (!text.contains(header)) {
      return PackageChangelogRelease(
        problems: [
          '$path has no "# Changelog" header followed by an empty line '
              '(the entry of $version goes under it), nor "## Unreleased" '
              'or "## $version".',
        ],
      );
    }
    return PackageChangelogRelease(
      text: text.replaceFirst(
        header,
        '$header## $version\n\n'
        '- Version aligned with Daravel $version; see the '
        '[changelog](${_changelogOf(version)}).\n\n',
      ),
    );
  }

  // Notes written ahead under `## Unreleased` become the version's. The
  // section ends at the next `## ` header: an older section is not read.
  final start = unreleased.single;
  var end = lines.length;
  for (var i = start + 1; i < lines.length; i++) {
    if (!inBlock[i] && lines[i].startsWith('## ')) {
      end = i;
      break;
    }
  }
  final sentences = [
    for (var i = start + 1; i < end; i++)
      if (lines[i].startsWith(notOnPubDevYet)) i,
  ];
  final removed = <int>{};
  for (final (n, i) in sentences.indexed) {
    final next = i + 1 < end ? lines[i + 1] : '';
    if (inBlock[i]) {
      problems.add(
        '$path:${i + 1}: the "$notOnPubDevYet" line is inside a code '
        'block, where a release does not remove it. Write it as a line of '
        'its own under "## Unreleased", or take it out of the block.',
      );
    } else if (n > 0) {
      problems.add(
        '$path:${i + 1}: a second "$notOnPubDevYet" line under '
        '"## Unreleased" (the first is at line ${sentences.first + 1}); '
        'a release removes the one line. Keep one.',
      );
    } else if (next.trim().isNotEmpty &&
        !next.startsWith('- ') &&
        !next.startsWith('#')) {
      problems.add(
        '$path:${i + 2}: ${_quoted(next)} goes on with the '
        '"$notOnPubDevYet" sentence of the line above; a release removes '
        'that one line and would leave this one. Write the sentence on '
        'one line.',
      );
    } else {
      removed.add(i);
      // The empty line that set the sentence apart goes with it.
      if (i + 1 < end && next.trim().isEmpty) {
        removed.add(i + 1);
      }
    }
  }
  final hasNote = [
    for (var i = start + 1; i < end; i++)
      if (!inBlock[i] && !removed.contains(i) && lines[i].startsWith('- ')) i,
  ].isNotEmpty;
  if (!hasNote) {
    problems.add(
      '$path:${start + 1}: "## Unreleased" has no "- " note'
      '${sentences.isEmpty ? '' : ' besides the "$notOnPubDevYet" line'}: '
      '"## $version" would be an empty section. Write what the package '
      'brings as a "- " note, or remove the section.',
    );
  }
  if (problems.isNotEmpty) {
    return PackageChangelogRelease(problems: problems);
  }
  return PackageChangelogRelease(
    text: [
      for (final (i, line) in lines.indexed)
        if (i == start) '## $version' else if (!removed.contains(i)) line,
    ].join('\n'),
    firstRelease: removed.isNotEmpty,
  );
}

/// `dart run tool/changelog.dart --preview [<version>]`: prints the
/// section a release of `<version>` writes from `## Unreleased` of
/// CHANGELOG.md and the fragments of `changelog.d/`, or why that release
/// would be refused (exit code 1). The work is `previewCommand` in
/// tool/release.dart, where a release is planned.
void main(List<String> args) {
  exitCode = previewCommand(args);
}
