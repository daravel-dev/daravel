import 'dart:io';
import 'dart:math';

import 'changelog.dart';
import 'changelog_check.dart';
import 'docs/i18n.dart';
import 'release.dart';

/// Tests of tool/changelog.dart and tool/release.dart, run in CI:
/// `dart run tool/changelog_selftest.dart`. The workspace root has no
/// `package:test`, so this is a plain program that exits 1 on a failure.
Future<void> main() async {
  var failures = 0;
  void check(String name, Object? actual, Object? expected) {
    final ok = '$actual' == '$expected';
    if (!ok) {
      failures++;
      stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
    } else {
      stdout.writeln('ok   $name');
    }
  }

  const older = '## 1.0.0\n\n- First.\n';
  const head = '# Changelog\n\nIntro.\n\n';

  // The template is a valid, empty section.
  final empty = '$head$unreleasedTemplate$older';
  check('template has no problems', unreleasedProblems(empty), <String>[]);
  check('template has no notes', hasNotes(unreleasedBody(empty)!), false);
  check(
    'a missing section is reported',
    unreleasedProblems('$head$older').length,
    1,
  );
  check(
    'a missing sub-header is reported',
    unreleasedProblems(empty.replaceFirst('### Fixed\n', '')),
    ['"## Unreleased" in CHANGELOG.md lacks "### Fixed".'],
  );

  // Releasing keeps the notes, drops the empty parts, adds a new template.
  final withNotes = empty
      .replaceFirst('### Added\n\n', '### Added\n\n- A thing.\n\n')
      .replaceFirst('### Fixed\n\n', '### Fixed\n\n- A bug.\n\n');
  check(
    'release drops empty Changed and the empty label (a minor: Added first)',
    _release(withNotes, '1.1.0'),
    '$head$unreleasedTemplate'
        '## 1.1.0\n\n### Added\n\n- A thing.\n\n### Fixed\n\n- A bug.\n\n'
        '$older',
  );
  check(
    'release drops empty Changed and the empty label (a patch: Fixed first)',
    _release(withNotes, '1.0.1'),
    '$head$unreleasedTemplate'
        '## 1.0.1\n\n### Fixed\n\n- A bug.\n\n### Added\n\n- A thing.\n\n'
        '$older',
  );
  final withUpgrade = empty.replaceFirst(
    '$upgradeLabel\n\n',
    '$upgradeLabel\n\n- `X` is exported now.\n\n',
  );
  check(
    'release keeps Changed with its upgrade note',
    _release(withUpgrade, '1.1.0'),
    '$head$unreleasedTemplate'
        '## 1.1.0\n\n### Changed\n\n$upgradeLabel\n\n- `X` is exported now.\n\n'
        '$older',
  );
  var refused = false;
  try {
    _release(empty, '1.1.0');
  } on StateError {
    refused = true;
  }
  check('release refuses an empty section', refused, true);

  // A new export needs a new upgrade note.
  const diff =
      'diff --git a/packages/daravel/lib/daravel.dart b/packages/daravel/lib/daravel.dart\n'
      '--- a/packages/daravel/lib/daravel.dart\n'
      '+++ b/packages/daravel/lib/daravel.dart\n'
      '@@ -10,0 +11 @@\n'
      "+export 'src/database/legacy_key.dart';\n"
      " // context\n"
      "-export 'src/old.dart';\n";
  final added = addedExportsIn(diff);
  check('added exports are found', added, [
    "packages/daravel/lib/daravel.dart: export 'src/database/legacy_key.dart';",
  ]);
  check(
    'no new note is a problem',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: empty,
      addedExports: added,
    ).length,
    1,
  );
  check(
    'a new note under the label passes',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: withUpgrade,
      addedExports: added,
    ),
    <String>[],
  );
  check(
    'a note elsewhere does not count',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: withNotes,
      addedExports: added,
    ).length,
    1,
  );
  check(
    'no export, no problem',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: empty,
      addedExports: const [],
    ),
    <String>[],
  );

  // A release commit: tool/release.dart moved the notes under the version.
  final released = _release(withUpgrade, '1.1.0');
  check(
    'a release with its note under the version passes',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: released,
      addedExports: added,
      releasedVersion: '1.1.0',
    ),
    <String>[],
  );
  final releasedWithoutNote = _release(withNotes, '1.1.0');
  check(
    'a release without a note under the version is a problem',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: releasedWithoutNote,
      addedExports: added,
      releasedVersion: '1.1.0',
    ).length,
    1,
  );
  check(
    'a note under another version does not count',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: released,
      addedExports: added,
      releasedVersion: '1.2.0',
    ).length,
    1,
  );
  check(
    'before the tag of a release, a new note in a fragment does as well',
    upgradeNoteProblems(
      baseChangelog: released,
      headChangelog: released,
      addedExports: added,
      releasedVersion: '1.1.0',
      baseVersion: '1.1.0',
      headVersion: '1.1.0',
      headFragments: [
        parseFragment('a', '### Upgrade notes\n\n- `Y` is new.\n'),
      ],
    ),
    <String>[],
  );
  check(
    'before the tag of a release, one that the base has does not',
    upgradeNoteProblems(
      baseChangelog: released,
      headChangelog: released,
      addedExports: added,
      releasedVersion: '1.1.0',
      baseVersion: '1.1.0',
      headVersion: '1.1.0',
      baseFragments: [
        parseFragment('a', '### Upgrade notes\n\n- `Y` is new.\n'),
      ],
      headFragments: [
        parseFragment('a', '### Upgrade notes\n\n- `Y` is new.\n'),
      ],
    ).length,
    1,
  );
  check(
    'the same version and an empty Unreleased is a problem, as before',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: released,
      addedExports: added,
    ).length,
    1,
  );
  check(
    'the version is read from version.dart',
    daravelVersionIn("const String daravelVersion = '1.27.6';\n"),
    '1.27.6',
  );

  _fragmentChecks(check, head, older, empty);
  _kindChecks(check, empty);
  _mainChecks(check, empty);
  _openingChecks(check, empty);
  _hidingNoteChecks(check);
  _packageChangelogChecks(check);
  _inputChecks(check);
  _propertyChecks(check);
  _releaseChecks(check);
  _firstReleaseChecks(check);
  await _entryPointChecks(check);
  await _previewAndSwitchChecks(check);
  await _newNameChecks(check);
  await _commandChecks(check);
  await _utf8Checks(check);

  if (failures > 0) {
    stderr.writeln('$failures failure(s).');
    exitCode = 1;
  }
}

/// Fragments (`changelog.d/`) and the patch order of a version's notes.
void _fragmentChecks(
  void Function(String, Object?, Object?) check,
  String head,
  String older,
  String empty,
) {
  Fragment fragment(String name, String text) {
    check(
      'fragment $name is valid',
      fragmentProblems('$name.md', text),
      <String>[],
    );
    return parseFragment(name, text);
  }

  String section(String changelog, String version) {
    final start = changelog.indexOf('## $version\n');
    final end = changelog.indexOf('\n## ', start + 1);
    return changelog.substring(start, end == -1 ? null : end + 1);
  }

  // Zero fragments: the hand-written notes, with an opening paragraph and a
  // "Security:" note, in the order of the patches.
  final byHand = empty
      .replaceFirst(
        '## Unreleased\n\n',
        '## Unreleased\n\nA patch. Upgrade every application.\n\n',
      )
      .replaceFirst('### Added\n\n', '### Added\n\n- `X.y`, new.\n\n')
      .replaceFirst(
        '$upgradeLabel\n\n',
        '$upgradeLabel\n\n- New public name: `X.y`.\n\n',
      )
      .replaceFirst(
        '### Fixed\n\n',
        '### Fixed\n\n- A bug.\n- Security: a hole, closed.\n'
            '  (a line under the note)\n\n',
      );
  check(
    'zero fragments: opening paragraph, Security, Fixed, Added, Changed',
    section(_release(byHand, '1.27.8'), '1.27.8'),
    '## 1.27.8\n\n'
        'A patch. Upgrade every application.\n\n'
        '### Security\n\n- A hole, closed.\n  (a line under the note)\n\n'
        '### Fixed\n\n- A bug.\n\n'
        '### Added\n\n- `X.y`, new.\n\n'
        '### Changed\n\n$upgradeLabel\n\n- New public name: `X.y`.\n\n',
  );
  check(
    'a release leaves a fresh template on top',
    _release(byHand, '1.27.8').startsWith('$head$unreleasedTemplate'),
    true,
  );

  // Fragments without a "Security:" prefix, under an empty Unreleased.
  final plain = [
    fragment('b-second', '### Fixed\n\n- Second fix.\n'),
    fragment(
      'a-first',
      '### Changed\n\n- Behaves otherwise.\n\n'
          '### Upgrade notes\n\n- Say so.\n\n'
          '### Fixed\n\n- First fix.\n',
    ),
  ];
  check(
    'fragments without a prefix: by file name, no Security section',
    section(_release(empty, '1.27.8', fragments: plain), '1.27.8'),
    '## 1.27.8\n\n'
        '### Fixed\n\n- First fix.\n- Second fix.\n\n'
        '### Changed\n\n- Behaves otherwise.\n\n$upgradeLabel\n\n- Say so.\n\n',
  );
  check(
    'the body\'s own notes come before the fragments\'',
    section(
      _release(byHand, '1.27.8', fragments: plain),
      '1.27.8',
    ).contains('### Fixed\n\n- A bug.\n- First fix.\n- Second fix.\n'),
    true,
  );

  // "Security:" from a fragment, from any section (among the upgrade notes
  // it is refused: see the notes that hide).
  final secure = [
    fragment(
      'c-hole',
      '### Fixed\n\n- Security: `Thing` leaked.\n- Plain fix.\n\n'
          '### Changed\n\n- Security: a default, tightened.\n\n'
          '### Upgrade notes\n\n- Stays an upgrade note.\n',
    ),
  ];
  check(
    'Security notes from fragments, prefix dropped, first letter upper '
        '(a fragment\'s in the order of its sections)',
    section(_release(empty, '1.27.8', fragments: secure), '1.27.8'),
    '## 1.27.8\n\n'
        '### Security\n\n- A default, tightened.\n- `Thing` leaked.\n\n'
        '### Fixed\n\n- Plain fix.\n\n'
        '### Changed\n\n$upgradeLabel\n\n- Stays an upgrade note.\n\n',
  );
  var refused = false;
  try {
    _release(empty, '1.27.8');
  } on StateError {
    refused = true;
  }
  check('zero fragments and no notes: refused', refused, true);

  // What a fragment may not be.
  check(
    'a fragment name that is not a slug',
    fragmentProblems('My Branch.md', '### Fixed\n\n- X.\n').length,
    1,
  );
  check(
    '"### Security" is not a fragment section (use the prefix)',
    fragmentProblems('x.md', '### Security\n\n- X.\n').length,
    1,
  );
  check(
    'text outside the lists',
    fragmentProblems('x.md', '### Fixed\n\nProse.\n- X.\n').length,
    1,
  );
  check(
    'a section without a note',
    fragmentProblems('x.md', '### Fixed\n\n### Added\n\n- X.\n'),
    ['changelog.d/x.md: "### Fixed" has no note.'],
  );
  check('an empty fragment', fragmentProblems('x.md', '\n'), [
    'changelog.d/x.md: the fragment has no notes.',
  ]);

  // An upgrade note in a fragment counts for a new export.
  const export = ["packages/daravel/lib/daravel.dart: export 'src/x.dart';"];
  check(
    'an upgrade note in a fragment passes',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: empty,
      addedExports: export,
      headFragments: [fragment('x', '### Upgrade notes\n\n- New `X`.\n')],
    ),
    <String>[],
  );
  check(
    'a fragment without one does not',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: empty,
      addedExports: export,
      headFragments: [fragment('x', '### Fixed\n\n- A bug.\n')],
    ).length,
    1,
  );

  // A `### Security` section written by hand under `## Unreleased` is kept
  // as `### Security` verbatim (first letter unchanged), and any other
  // unknown `### ` header is refused with its name and line number.
  final withSecurityHeader = empty.replaceFirst(
    '### Added\n\n',
    '### Security\n\n- `foo` rejects bad input.\n\n### Added\n\n- X.\n\n',
  );
  check(
    'hand-written ### Security under ## Unreleased is preserved verbatim',
    _release(withSecurityHeader, '1.1.0'),
    '$head$unreleasedTemplate'
        '## 1.1.0\n\n### Security\n\n- `foo` rejects bad input.\n\n'
        '### Added\n\n- X.\n\n$older',
  );

  final withUnknownHeader = empty.replaceFirst(
    '### Added\n\n',
    '### Removed\n\n- Old thing.\n\n### Added\n\n- X.\n\n',
  );
  String? unknownError;
  try {
    _release(withUnknownHeader, '1.1.0');
  } on StateError catch (e) {
    unknownError = '$e';
  }
  check(
    'unknown ### header under ## Unreleased is refused with name and line',
    unknownError != null &&
        unknownError.contains('### Removed') &&
        RegExp(r'\b7\b').hasMatch(unknownError),
    true,
  );
  for (final bad in ['#### Deep', '###Removed']) {
    final text = empty.replaceFirst(
      '### Added\n\n',
      '$bad\n\n- Note.\n\n### Added\n\n- X.\n\n',
    );
    String? err;
    try {
      _release(text, '1.1.0');
    } on StateError catch (e) {
      err = '$e';
    }
    check(
      'unknown header "$bad" under ## Unreleased is refused with name and line',
      err != null && err.contains(bad) && RegExp(r'\b7\b').hasMatch(err),
      true,
    );
  }

  // The released patches, rebuilt: their notes as fragments (Security
  // notes as "Security: " notes under Fixed) and their opening paragraph
  // by hand give back the section as released. So do the minors before
  // them, which the tool writes in a minor's order.
  //
  // The notes are taken from the released section itself, so rewording a
  // note there changes nothing here. What fails these checks is a change
  // of the section's structure that the tool would not write: sections in
  // another order, an unknown header, an empty line the tool drops.
  final changelog = File('CHANGELOG.md').readAsStringSync();
  for (final (previous, version) in [
    ('1.27.4', '1.27.5'),
    ('1.27.5', '1.27.6'),
    ('1.27.6', '1.27.7'),
    // The patch after them, and the minors before them, in a minor's order.
    ('1.27.7', '1.27.8'),
    ('1.26.0', '1.27.0'),
    ('1.25.0', '1.26.0'),
    ('1.24.1', '1.25.0'),
    // A patch whose opening has two paragraphs, with the empty line
    // between them.
    ('1.21.0', '1.21.1'),
  ]) {
    // Above the version that was the current one before the release.
    final above = empty.replaceFirst('## 1.0.0\n', '## $previous\n');
    final released = section(changelog, version);
    final intro = <String>[];
    final parts = <String, List<String>>{};
    String? part;
    for (final line in released.split('\n').skip(1)) {
      if (line.startsWith('### ')) {
        part = line.substring(4);
      } else if (line == upgradeLabel) {
        part = 'Upgrade notes';
      } else if (line.trim().isEmpty) {
        // The opening keeps the empty lines between its paragraphs.
        if (part == null && intro.isNotEmpty) {
          intro.add('');
        }
      } else if (part == null) {
        intro.add(line);
      } else {
        (parts[part] ??= []).add(line);
      }
    }
    while (intro.isNotEmpty && intro.last.isEmpty) {
      intro.removeLast();
    }
    // A Security note becomes "- Security: <note, first letter lower>";
    // the lines under it stay as they are.
    final fixed = [
      for (final note in parts['Security'] ?? const <String>[])
        note.startsWith('- ')
            ? '- $securityPrefix${note[2].toLowerCase()}${note.substring(3)}'
            : note,
      ...?parts['Fixed'],
    ];
    final sections = [
      ('Added', parts['Added'] ?? const <String>[]),
      ('Changed', parts['Changed'] ?? const <String>[]),
      ('Upgrade notes', parts['Upgrade notes'] ?? const <String>[]),
      ('Fixed', fixed),
    ];
    final opening = '## Unreleased\n\n${intro.join('\n')}\n\n';
    // A fragment holds only one-line notes; 1.27.6 wraps its notes, so it
    // is rebuilt from notes written by hand under `## Unreleased` instead.
    final oneLine = sections.every(
      (s) => s.$2.every((line) => line.startsWith('- ')),
    );
    final String rebuilt;
    if (oneLine) {
      final text = StringBuffer();
      for (final (name, lines) in sections) {
        if (lines.isNotEmpty) {
          text.write('### $name\n\n${lines.join('\n')}\n\n');
        }
      }
      rebuilt = _release(
        above.replaceFirst('## Unreleased\n\n', opening),
        version,
        current: previous,
        fragments: [fragment('patch-${version.replaceAll('.', '-')}', '$text')],
      );
    } else {
      String lines(int i) =>
          sections[i].$2.isEmpty ? '' : '${sections[i].$2.join('\n')}\n\n';
      rebuilt = _release(
        above.replaceFirst(
          unreleasedTemplate,
          '$opening### Added\n\n${lines(0)}### Changed\n\n${lines(1)}'
          '$upgradeLabel\n\n${lines(2)}### Fixed\n\n${lines(3)}',
        ),
        version,
        current: previous,
      );
    }
    check(
      '$version rebuilt (${oneLine ? 'one fragment' : 'by hand'}) is the '
      'section released',
      section(rebuilt, version),
      released,
    );
  }
}

/// The `## <version>` section of [changelog], up to the next `## ` header.
String _sectionOf(String changelog, String version) {
  final start = changelog.indexOf('## $version\n');
  final end = changelog.indexOf('\n## ', start + 1);
  return changelog.substring(start, end == -1 ? null : end + 1);
}

/// The kind of a release decides the order of its sections, in one place
/// ([releaseSections]): a patch as 1.27.5 to 1.27.8, a minor or major
/// release as 1.24.0 to 1.27.0.
void _kindChecks(void Function(String, Object?, Object?) check, String empty) {
  check(
    'the kind of a version',
    [
      for (final version in [
        '1.27.9',
        '1.28.0',
        '2.0.0',
        '1.28.0-beta.1',
        '1.28.0-beta-1',
        '1.27.9-rc.1',
        '1.0.10',
        '0.0.0',
      ])
        '$version: ${isPatchRelease(version) ? 'patch' : 'minor or major'}',
    ],
    [
      '1.27.9: patch',
      '1.28.0: minor or major',
      '2.0.0: minor or major',
      '1.28.0-beta.1: minor or major',
      '1.28.0-beta-1: minor or major',
      '1.27.9-rc.1: patch',
      '1.0.10: patch',
      '0.0.0: minor or major',
    ],
  );
  // Semantic Versioning, without build metadata: what is no version.
  check(
    'what is a version and what is not',
    [
      for (final text in [
        '1.28.0',
        '1.28.0-rc.1',
        '1.28.0-beta-1',
        '1.28.0-0',
        '1.28.0-0a.x-y',
        '10.20.30',
        '01.28.0',
        '1.028.0',
        '1.0.00',
        '1.28.0+1',
        '1.28.0-rc.1+build',
        '1.28.0-01',
        '1.28.0-rc..1',
        '1.28.0-',
        '1.28.0-rc_1',
        '1.28',
        '1.28.0.1',
        ' 1.28.0',
        '1.28.0\n',
      ])
        if (releaseVersion.hasMatch(text)) text,
    ],
    [
      '1.28.0',
      '1.28.0-rc.1',
      '1.28.0-beta-1',
      '1.28.0-0',
      '1.28.0-0a.x-y',
      '10.20.30',
    ],
  );
  // Precedence: each version comes before the next one of this list.
  const ascending = [
    '1.27.8',
    '1.27.10',
    '1.28.0-0',
    '1.28.0-2',
    '1.28.0-10',
    '1.28.0-alpha',
    '1.28.0-alpha.1',
    '1.28.0-alpha.beta',
    '1.28.0-beta',
    '1.28.0-beta.2',
    '1.28.0-beta.11',
    '1.28.0-rc.1',
    '1.28.0',
    '1.100.0',
    '2.0.0',
    '99999999999999999999.0.0',
    '100000000000000000000.0.0',
  ];
  check('the order of versions (Semantic Versioning precedence)', [
    for (var i = 0; i < ascending.length; i++)
      for (var j = 0; j < ascending.length; j++)
        if (compareReleaseVersions(ascending[i], ascending[j]).sign !=
            i.compareTo(j))
          '${ascending[i]} against ${ascending[j]}',
  ], <String>[]);
  check('the sections of a patch', releaseSections('1.27.9'), [
    'Security',
    'Fixed',
    'Added',
    'Changed',
  ]);
  check('the sections of a minor', releaseSections('1.28.0'), [
    'Security',
    'Added',
    'Changed',
    'Fixed',
  ]);
  for (final bad in [
    '<next>',
    '1.28',
    'v1.28.0',
    '1.28.0 (draft)',
    '',
    '1.0.00',
    '01.28.0',
    '1.28.0+1',
  ]) {
    String? error;
    try {
      _release(empty, bad);
    } on ArgumentError catch (e) {
      error = '${e.message}';
    } on StateError catch (e) {
      error = 'read the notes first: ${e.message}';
    }
    check('"$bad" is not a version: no order, no release', error, notAVersion);
  }
  check(
    'the next minor, which the preview shows by default',
    [
      for (final current in [
        '1.27.8',
        '1.9.0',
        '1.28.0-beta.1',
        '1.27.9-rc.1',
        'main',
      ])
        nextMinorAfter(current),
    ],
    ['1.28.0', '1.10.0', '1.28.0', '1.28.0', null],
  );

  // Notes of every kind, by hand and from a fragment: a "- Security: " note
  // under "### Fixed" of either, and one written under "### Security".
  final byHand = empty
      .replaceFirst(
        '## Unreleased\n\n',
        '## Unreleased\n\nA release. Two lines\nof opening paragraph [K0].\n\n'
            '### Security\n\n- Written under the header [K1].\n\n',
      )
      .replaceFirst('### Added\n\n', '### Added\n\n- `X.y`, new [K4].\n\n')
      .replaceFirst(
        '### Changed\n\n',
        '### Changed\n\n- Behaves otherwise [K6].\n\n',
      )
      .replaceFirst(
        '$upgradeLabel\n\n',
        '$upgradeLabel\n\n- New public name: `X.y` [K8].\n\n',
      )
      .replaceFirst(
        '### Fixed\n\n',
        '### Fixed\n\n- A bug [K10].\n- Security: a hole, closed [K2].\n\n',
      );
  const fragmentText =
      '### Added\n\n- From a fragment [K5].\n\n'
      '### Changed\n\n- Changed by a fragment [K7].\n\n'
      '### Upgrade notes\n\n- Said by a fragment [K9].\n\n'
      '### Fixed\n\n- Security: `Thing` leaked [K3].\n'
      '- Fixed by a fragment [K11].\n';
  check(
    'the fragment of the kind checks is valid',
    fragmentProblems('e2-hole.md', fragmentText),
    <String>[],
  );
  final fragments = [parseFragment('e2-hole', fragmentText)];
  const opening = 'A release. Two lines\nof opening paragraph [K0].\n\n';
  const security =
      '### Security\n\n- Written under the header [K1].\n'
      '- A hole, closed [K2].\n- `Thing` leaked [K3].\n\n';
  const added = '### Added\n\n- `X.y`, new [K4].\n- From a fragment [K5].\n\n';
  const changed =
      '### Changed\n\n- Behaves otherwise [K6].\n'
      '- Changed by a fragment [K7].\n\n'
      '$upgradeLabel\n\n- New public name: `X.y` [K8].\n'
      '- Said by a fragment [K9].\n\n';
  const fixed = '### Fixed\n\n- A bug [K10].\n- Fixed by a fragment [K11].\n\n';
  final minor = _sectionOf(
    _release(byHand, '1.28.0', fragments: fragments),
    '1.28.0',
  );
  check(
    'a minor: opening paragraph, Security, Added, Changed, Fixed; a '
        '"- Security: " note under "### Fixed" of a fragment is under Security',
    minor,
    '## 1.28.0\n\n$opening$security$added$changed$fixed',
  );
  final patch = _sectionOf(
    _release(byHand, '1.27.9', fragments: fragments),
    '1.27.9',
  );
  check(
    'a patch, from the same notes: opening paragraph, Security, Fixed, '
        'Added, Changed',
    patch,
    '## 1.27.9\n\n$opening$security$fixed$added$changed',
  );
  check(
    'either kind holds the same lines, each once',
    (minor.split('\n').skip(1).toList()..sort()).join('\n'),
    (patch.split('\n').skip(1).toList()..sort()).join('\n'),
  );
  for (final version in ['2.0.0', '1.28.0-beta.1']) {
    check(
      '$version is written in the order of a minor',
      _sectionOf(_release(byHand, version, fragments: fragments), version),
      '## $version\n\n$opening$security$added$changed$fixed',
    );
  }
  check(
    '1.27.9-rc.1 is written in the order of a patch',
    _sectionOf(
      _release(byHand, '1.27.9-rc.1', fragments: fragments),
      '1.27.9-rc.1',
    ),
    '## 1.27.9-rc.1\n\n$opening$security$fixed$added$changed',
  );
  check(
    'the assembled notes are the section without its header',
    _assemble(byHand, fragments, version: '1.28.0'),
    '$opening$security$added$changed$fixed',
  );

  // A minor without a Security note, as 1.26.0 and 1.27.0: Added first.
  check(
    'a minor without a "- Security: " note has no Security section',
    _sectionOf(
      _release(
        empty,
        '1.28.0',
        fragments: [
          parseFragment(
            'plain',
            '### Added\n\n- New.\n\n### Fixed\n\n- Repaired.\n',
          ),
        ],
      ),
      '1.28.0',
    ),
    '## 1.28.0\n\n### Added\n\n- New.\n\n### Fixed\n\n- Repaired.\n\n',
  );

  // The upgrade label stands only above upgrade notes: "### Changed" with
  // notes and none of them has no label, in either order.
  final changedOnly = [
    parseFragment(
      'plain',
      '### Changed\n\n- Behaves otherwise.\n\n### Fixed\n\n- Repaired.\n',
    ),
  ];
  check(
    'a minor with "### Changed" and no upgrade note: no upgrade label',
    _assemble(empty, changedOnly, version: '1.28.0'),
    '### Changed\n\n- Behaves otherwise.\n\n### Fixed\n\n- Repaired.\n\n',
  );
  check(
    'a patch with "### Changed" and no upgrade note: no upgrade label',
    _assemble(empty, changedOnly, version: '1.27.9'),
    '### Fixed\n\n- Repaired.\n\n### Changed\n\n- Behaves otherwise.\n\n',
  );
  final upgradeOnly = [
    parseFragment('plain', '### Upgrade notes\n\n- New name `X`.\n'),
  ];
  for (final version in ['1.28.0', '1.27.9']) {
    check(
      '$version with an upgrade note and no other change: "### Changed" '
          'and the label',
      _assemble(empty, upgradeOnly, version: version),
      '### Changed\n\n$upgradeLabel\n\n- New name `X`.\n\n',
    );
  }
}

/// What the tool of `main` had before the tool of `1.x` replaced it, kept:
/// its checks of a fragment, the rule on new exports counted against the
/// fragments of the base, `--fragments-only`, and the example of
/// `changelog.d/README.md`.
void _mainChecks(void Function(String, Object?, Object?) check, String empty) {
  check(
    'a repeated header in a fragment is reported',
    fragmentProblems('b.md', '### Added\n\n- X.\n\n### Added\n\n- Y.\n'),
    ['changelog.d/b.md:5: "### Added" is there twice.'],
  );
  check(
    'a "## " header in a fragment is reported',
    fragmentProblems('b.md', '## 1.0.0\n\n### Added\n\n- X.\n').length,
    1,
  );
  const export = ["packages/daravel/lib/daravel.dart: export 'src/x.dart';"];
  final upgrade = parseFragment('x', '### Upgrade notes\n\n- New `X`.\n');
  check(
    'an upgrade note in a fragment already on the base does not count again',
    upgradeNoteProblems(
      baseChangelog: empty,
      headChangelog: empty,
      addedExports: export,
      baseFragments: [upgrade],
      headFragments: [upgrade],
    ).length,
    1,
  );

  // The fragments of a section follow each other by slug, the file name
  // without ".md": "a" before "a-b", though a listing by file name shows
  // "a-b.md" before "a.md".
  check(
    'fragments are taken by slug, not by file name',
    _assemble(empty, [
      parseFragment('a-b', '### Fixed\n\n- From a-b.\n'),
      parseFragment('a0', '### Fixed\n\n- From a0.\n'),
      parseFragment('a', '### Fixed\n\n- From a.\n'),
    ]),
    '### Fixed\n\n- From a.\n- From a-b.\n- From a0.\n\n',
  );

  // --fragments-only: the notes a change adds to "## Unreleased".
  final withNotes = empty
      .replaceFirst('### Added\n\n', '### Added\n\n- A thing.\n\n')
      .replaceFirst('### Fixed\n\n', '### Fixed\n\n- A bug.\n\n');
  check(
    '--fragments-only sees notes added to CHANGELOG.md',
    addedUnreleasedNotes(empty, withNotes),
    ['- A thing.', '- A bug.'],
  );
  check(
    '--fragments-only lets older notes be',
    addedUnreleasedNotes(withNotes, withNotes),
    <String>[],
  );
  check(
    '--fragments-only: an opening paragraph, a wrapped line and a "- " '
    'line inside a code block are no new notes',
    addedUnreleasedNotes(
      withNotes,
      withNotes
          .replaceFirst('## Unreleased\n\n', '## Unreleased\n\nA patch.\n\n')
          .replaceFirst(
            '- A bug.\n',
            '- A bug.\n  wrapped\n  ```\n- in code\n  ```\n',
          ),
    ),
    <String>[],
  );
  check(
    '--fragments-only reads each side up to the version it is at (a '
    'release commit adds no note)',
    addedUnreleasedNotes(
      withNotes,
      _release(withNotes, '1.1.0'),
      baseVersion: '1.0.0',
      headVersion: '1.1.0',
    ),
    <String>[],
  );
  check(
    '--fragments-only with CRLF line endings on one side',
    addedUnreleasedNotes(withNotes.replaceAll('\n', '\r\n'), withNotes),
    <String>[],
  );
  // A note that is corrected is not a note that is added: new notes count
  // only when they outnumber the ones that are gone.
  check(
    '--fragments-only: a corrected note is no added note',
    addedUnreleasedNotes(
      withNotes,
      withNotes.replaceFirst('- A bug.', '- A bug, corrected.'),
    ),
    <String>[],
  );
  check(
    '--fragments-only: a corrected note and one more: every new line is '
    'named',
    addedUnreleasedNotes(
      withNotes,
      withNotes.replaceFirst(
        '- A bug.\n',
        '- A bug, corrected.\n- One more.\n',
      ),
    ),
    ['- A bug, corrected.', '- One more.'],
  );
  check(
    '--fragments-only: removing notes adds none',
    addedUnreleasedNotes(withNotes, empty),
    <String>[],
  );
  check(
    '--fragments-only: a note moved to another section is no added note',
    addedUnreleasedNotes(
      withNotes,
      empty.replaceFirst(
        '### Fixed\n\n',
        '### Fixed\n\n- A thing.\n- A bug.\n\n',
      ),
    ),
    <String>[],
  );
  check(
    '--fragments-only: the same note written a second time is one more',
    addedUnreleasedNotes(
      withNotes,
      withNotes.replaceFirst('- A bug.\n', '- A bug.\n- A bug.\n'),
    ),
    ['- A bug.'],
  );
  check(
    '--fragments-only: a list in the opening paragraphs is no note',
    addedUnreleasedNotes(
      withNotes,
      withNotes.replaceFirst(
        '## Unreleased\n\n',
        '## Unreleased\n\nA patch:\n\n- point one\n- point two\n\n',
      ),
    ),
    <String>[],
  );

  // The example of changelog.d/README.md obeys the rules it documents.
  final readme = normalizeChangelogText(
    File('$fragmentsDirectory/README.md').readAsStringSync(),
  );
  final example = RegExp(
    r'^```markdown\n(.*?)^```$',
    multiLine: true,
    dotAll: true,
  ).firstMatch(readme)?[1];
  check(
    'changelog.d/README.md: its example is a valid fragment',
    example == null
        ? ['no ```markdown block']
        : fragmentProblems('example.md', example),
    <String>[],
  );
  final parsed = parseFragment('example', example ?? '');
  check(
    'changelog.d/README.md: the example shows every section',
    parsed.lines.keys.toList(),
    fragmentSections,
  );
  check(
    'changelog.d/README.md: the example shows a "- Security: " note, which '
    'a release puts under "### Security"',
    _assemble(empty, [parsed], version: '1.1.0').startsWith('### Security\n'),
    true,
  );
}

/// A package that is not on pub.dev yet: the release that turns the
/// `## Unreleased` of its CHANGELOG.md into the version removes the
/// "Not on pub.dev yet:" line, as part of the plan. A minor release, so
/// the notes of the workspace are written in a minor's order.
void _firstReleaseChecks(void Function(String, Object?, Object?) check) {
  const unpublished =
      '# Changelog\n\n## Unreleased\n\n'
      'Not on pub.dev yet: first published with the release after 1.0.0.\n\n'
      '- First slice [P1].\n- Second slice [P2].\n\n'
      '## 1.0.0\n\n'
      'Not on pub.dev yet: a line of an older section, which stays.\n\n'
      '- Version number aligned with 1.0.0.\n';
  const replace = {
    'packages/extra/CHANGELOG.md': unpublished,
    'changelog.d/c-add.md':
        '### Added\n\n- A new thing [R6].\n\n'
        '### Fixed\n\n- Security: a leak [R7].\n',
  };
  File file(Directory root, String path) => File('${root.path}/$path');

  // Refused for another reason: the line is still there.
  var root = _workspace(replace: replace);
  try {
    file(root, 'docs/guide/releases.md').deleteSync();
    _commit(root, 'Without a release page');
    final before = _snapshot(root);
    final code = release(
      root.path,
      '1.1.0',
      summary: 'A minor',
      summaryId: 'Sebuah minor',
      out: StringBuffer(),
      err: StringBuffer(),
    );
    check(
      'first release, refused for a missing release page: no file changed',
      [code != 0, _snapshot(root) == before],
      [true, true],
    );
  } on Object catch (e) {
    check('first release, refused', 'threw $e', 'an exit code');
  } finally {
    _delete(root);
  }

  root = _workspace(replace: replace);
  try {
    final plan = planRelease(
      root.path,
      '1.1.0',
      summary: 'A minor',
      summaryId: 'Sebuah minor',
    );
    check(
      'first release: the plan names the package changelog and writes '
      'nothing',
      [
        plan.problems,
        plan.firstReleases,
        file(root, 'packages/extra/CHANGELOG.md').readAsStringSync() ==
            unpublished,
      ],
      [
        <String>[],
        ['packages/extra/CHANGELOG.md'],
        true,
      ],
    );
    final out = StringBuffer();
    final errors = StringBuffer();
    final code = release(
      root.path,
      '1.1.0',
      summary: 'A minor',
      summaryId: 'Sebuah minor',
      out: out,
      err: errors,
    );
    check('first release: a minor is released', '$code $errors', '0 ');
    check(
      'first release: "## Unreleased" of the package is the version, '
          'without the line; the older section keeps its own',
      file(root, 'packages/extra/CHANGELOG.md').readAsStringSync(),
      '# Changelog\n\n## 1.1.0\n\n'
          '- First slice [P1].\n- Second slice [P2].\n\n'
          '## 1.0.0\n\n'
          'Not on pub.dev yet: a line of an older section, which stays.\n\n'
          '- Version number aligned with 1.0.0.\n',
    );
    check(
      'first release: a package without "## Unreleased" gets the aligned '
      'entry, as before',
      file(root, 'packages/daravel/CHANGELOG.md').readAsStringSync().startsWith(
        '# Changelog\n\n## 1.1.0\n\n- Version aligned with Daravel 1.1.0; ',
      ),
      true,
    );
    check(
      'first release: the output names the package',
      '$out'.contains(
        'First release, the "Not on pub.dev yet:" line removed from:\n'
        '  packages/extra/CHANGELOG.md\n',
      ),
      true,
    );
    check(
      'first release: the notes of the workspace in the order of a minor',
      file(root, 'CHANGELOG.md').readAsStringSync(),
      '# Changelog\n\n$unreleasedTemplate'
          '## 1.1.0\n\n'
          '### Security\n\n- A hole [R3].\n- A leak [R7].\n\n'
          '### Added\n\n- A new thing [R6].\n\n'
          '### Changed\n\n$upgradeLabel\n\n- New name [R4].\n\n'
          '### Fixed\n\n- By hand [R1].\n- Fragment fix [R2].\n\n'
          '## 1.0.0\n\n- First.\n',
    );
    check(
      'first release: the three fragments are removed with git rm',
      _git(root, [
        'status',
        '--porcelain',
        '--',
        'changelog.d',
      ]).replaceAll('\r', ''),
      'D  changelog.d/a-fix.md\nD  changelog.d/b-new.md\n'
          'D  changelog.d/c-add.md\n',
    );
  } on Object catch (e) {
    check('first release: a minor is released', 'threw $e', 'released');
  } finally {
    _delete(root);
  }

  // A package that declares its version in its code (daravel_native).
  const declared = 'packages/extra/lib/src/version.dart';
  for (final (version, problems, written) in [
    ('1.0.0', <String>[], "const String extraVersion = '1.1.0';\n"),
    (
      '0.9.0',
      ['$declared does not declare the version "1.0.0".'],
      null as String?,
    ),
  ]) {
    root = _workspace(
      replace: {declared: "const String extraVersion = '$version';\n"},
    );
    try {
      final plan = planRelease(
        root.path,
        '1.1.0',
        summary: 'A minor',
        summaryId: 'Sebuah minor',
      );
      check(
        'a version declared in a package at $version',
        [plan.problems, plan.writes[declared]],
        [problems, written],
      );
    } finally {
      _delete(root);
    }
  }

  // A package already released at the version keeps its "## Unreleased".
  root = _workspace(
    replace: {
      'packages/extra/CHANGELOG.md':
          '# Changelog\n\n## Unreleased\n\n'
          'Not on pub.dev yet: later.\n\n- Ahead [P1].\n\n'
          '## 1.1.0\n\n- Written by hand.\n',
    },
  );
  try {
    final plan = planRelease(
      root.path,
      '1.1.0',
      summary: 'A minor',
      summaryId: 'Sebuah minor',
    );
    check(
      'first release: a package changelog that has the version already is '
      'left as it is',
      [
        plan.problems,
        plan.firstReleases,
        plan.writes['packages/extra/CHANGELOG.md'],
      ],
      [
        <String>[],
        <String>[],
        '# Changelog\n\n## Unreleased\n\n'
            'Not on pub.dev yet: later.\n\n- Ahead [P1].\n\n'
            '## 1.1.0\n\n- Written by hand.\n',
      ],
    );
  } on Object catch (e) {
    check('first release: the version already there', 'threw $e', 'a plan');
  } finally {
    _delete(root);
  }

  // A version that is not one is refused before anything is read.
  root = _workspace();
  try {
    final before = _snapshot(root);
    final errors = StringBuffer();
    final code = release(
      root.path,
      'next',
      summary: 'A patch',
      summaryId: 'Sebuah patch',
      out: StringBuffer(),
      err: errors,
    );
    check(
      'release, a version that is not one: refused, no file changed',
      ['$code $errors', _snapshot(root) == before],
      [
        '1 Fix these before the release:\n'
            '- "next" is $notAVersion.\n'
            'No file was changed.\n',
        true,
      ],
    );
  } on Object catch (e) {
    check('release, a version that is not one', 'threw $e', 'an exit code');
  } finally {
    _delete(root);
  }
}

/// A new public name is in an upgrade note (#1011): the `lib` lines of
/// `api/<package>.txt` against those at the tag of the last release, in a
/// full clone and in one as CI makes it.
Future<void> _newNameChecks(
  void Function(String, Object?, Object?) check,
) async {
  check(
    'new names: a `lib` line that is new, in a library that is not',
    newPublicNames(
      'lib a.dart Old\nlib a.dart Gone\ntype Old class\n',
      'lib a.dart Alias (from other)\r\nlib a.dart New [deprecated]\r\n'
          'lib a.dart Old\r\nlib b.dart Other\r\ntop a method\r\n'
          'type Whole class\r\n',
    ),
    ['(a.dart, Alias)', '(a.dart, New)'],
  );
  check(
    'new names: a name a library exported and another one exports now',
    newPublicNames(
      'lib a.dart A\nlib b.dart B\n',
      'lib a.dart A\nlib b.dart A\nlib b.dart B\n',
    ),
    ['(b.dart, A)'],
  );
  check(
    'new names: a setter goes by its name, and is new only without a getter',
    newPublicNames(
      'lib a.dart level\n',
      'lib a.dart debugMode=\nlib a.dart level\nlib a.dart level=\n',
    ),
    ['(a.dart, debugMode)'],
  );
  for (final fence in ['```', '~~~~']) {
    check(
      'named: a `#` line in a code block ($fence) ends neither the notes nor '
      'the section',
      namesInUpgradeNotes(
        '## Unreleased\n\n### Changed\n\n$upgradeLabel\n\n- `Before`:\n\n'
        '  ${fence}sh\n# a comment\n## 1.0.0\n### Fixed\n  $fence\n\n'
        '- `After` is new.\n\n### Fixed\n\n- `Fixed`.\n\n'
        '## 1.0.0\n\n$upgradeLabel\n\n- `Older` is new.\n',
        const [],
        releasedVersion: '1.0.0',
      ).toList(),
      ['Before', 'After'],
    );
  }
  const older = '$upgradeLabel\n\n- `Older` is new.\n';
  check(
    'named: in backticks, in an upgrade note, above the last release',
    namesInUpgradeNotes(
      '# Changelog\n\n## Unreleased\n\n### Added\n\n- `Added` is there.\n\n'
      '### Changed\n\n- `Changed` differs.\n\n$upgradeLabel\n\n'
      '- `Plain`, `Called()`, `Generic<Inner>` and `Owner.member`; Bare.\n'
      '  A second line: `Wrapped`.\n\n### Fixed\n\n- `Fixed`.\n\n'
      '## 1.1.0\n\n### Changed\n\n$upgradeLabel\n\n- `Released`.\n\n'
      '## 1.0.0 (2026-01-01)\n\n### Changed\n\n$older',
      [
        parseFragment(
          'a',
          '### Added\n\n- `InAdded`.\n\n### Upgrade notes\n\n- `InNotes`.\n',
        ),
      ],
      releasedVersion: '1.0.0',
    ).toList()..sort(),
    [
      'Called',
      'Generic',
      'InNotes',
      'Inner',
      'Owner',
      'Plain',
      'Released',
      'Wrapped',
    ],
  );

  const surface = 'lib daravel.dart Old\ntype Old class\n';
  const surfaceWithNew =
      'lib daravel.dart New\nlib daravel.dart Old\nlib testing.dart Fake\n'
      'type New class\ntype Old class\n';
  const refusal =
      '1 These public names are new since v1.0.0, and no upgrade note names '
      'them:\n  New (package:daravel/daravel.dart)\n';
  final root = _workspace(replace: {'api/daravel.txt': surface});
  final shallow = Directory.systemTemp.createTempSync('daravel_shallow_');
  try {
    final notes = File('${root.path}/changelog.d/c-more.md');
    void write(String path, String text) => File('${root.path}/$path')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text);
    Future<String> run(
      Directory at,
      String base, [
      List<String> more = const [],
    ]) async {
      final said = StringBuffer();
      final code = await checkCommand(
        ['--base=$base', ...more],
        root: at.path,
        out: said,
        err: said,
      );
      return '$code $said';
    }

    check(
      'new names: without the tag of the last release it says so',
      await run(root, 'HEAD'),
      '0 CHANGELOG.md is in order, 2 fragment(s); public names not compared: '
          'there is no tag v1.0.0 here (git fetch --tags).\n',
    );
    _git(root, ['tag', 'v1.0.0']);
    check(
      'new names: none since the last release',
      await run(root, 'HEAD'),
      '0 CHANGELOG.md is in order, 2 fragment(s).\n',
    );

    // No `export` line changes: the file of the class is exported whole. A
    // new library and a new package clash with nothing.
    write('api/daravel.txt', surfaceWithNew);
    write('api/fresh.txt', 'lib fresh.dart Fresh\ntype Fresh class\n');
    _commit(root, 'A new name');
    check(
      'new names: one that no note names is refused, and only that one',
      (await run(root, 'HEAD~1')).startsWith('${refusal}Name each '),
      true,
    );
    notes.writeAsStringSync(
      '### Added\n\n- `New`: a class.\n\n'
      '### Upgrade notes\n\n- `Newer` is a new name, New is not named.\n',
    );
    _commit(root, 'A note about another name');
    check(
      'new names: a note about another name does not do, nor one under '
      '"### Added", nor the name without backticks',
      (await run(root, 'HEAD~1')).startsWith(refusal),
      true,
    );

    // As CI has it: two commits, no tags.
    String clone(String name) {
      final path = '${shallow.path}/$name';
      _git(root, [
        'clone',
        '--quiet',
        '--depth=2',
        '--no-tags',
        root.absolute.uri.toString(),
        path,
      ]);
      return path;
    }

    final ci = Directory(clone('ci'));
    check(
      'new names: a shallow clone without the tag cannot compare',
      (await run(ci, 'HEAD~1')).startsWith(
        '0 CHANGELOG.md is in order, 3 fragment(s); public names not '
        'compared: there is no tag v1.0.0 here',
      ),
      true,
    );
    check(
      'new names: --fetch-release fetches the tag and compares',
      (await run(ci, 'HEAD~1', ['--fetch-release'])).startsWith(refusal),
      true,
    );
    check(
      'new names: the base is still there after the fetch',
      (await run(ci, 'HEAD~1')).startsWith(refusal),
      true,
    );
    final cut = Directory(clone('cut'));
    _git(cut, ['remote', 'set-url', 'origin', '${shallow.path}/nowhere']);
    check(
      'new names: a remote that does not answer is a failure (2), not a pass',
      (await run(cut, 'HEAD~1', [
        '--fetch-release',
      ])).startsWith('2 git ls-remote '),
      true,
    );

    notes.writeAsStringSync(
      '### Upgrade notes\n\n- `New` is a new public name.\n',
    );
    _commit(root, 'A note that names it');
    check(
      'new names: the note that names it is in order',
      await run(root, 'HEAD~1'),
      '0 CHANGELOG.md is in order, 3 fragment(s) (1 new public name(s) since '
          'v1.0.0).\n',
    );

    // The release moves the note under its version; its tag comes later.
    final released = release(
      root.path,
      '1.1.0',
      summary: 'A minor',
      summaryId: 'Sebuah minor',
      out: StringBuffer(),
      err: StringBuffer(),
    );
    _commit(root, 'Release 1.1.0');
    check(
      'new names: a release commit has them under its version',
      '$released ${await run(root, 'HEAD~1')}',
      '0 0 CHANGELOG.md is in order (1 new public name(s) since v1.0.0).\n',
    );
    final after = Directory(clone('after'));
    check(
      'new names: a release without its tag yet is no failure',
      await run(after, 'HEAD', ['--fetch-release']),
      '0 CHANGELOG.md is in order; public names not compared: there is no tag '
          'v1.1.0.\n',
    );

    // Until its tag is there, a release still takes a change, and the note
    // of that stands with the others of the version.
    final changelog = File('${root.path}/CHANGELOG.md');
    final asReleased = changelog.readAsStringSync();
    const library = 'packages/daravel/lib/daravel.dart';
    write(library, "export 'src/late.dart';\n");
    _commit(root, 'A new export after the release commit');
    final late = await run(root, 'HEAD~1');
    check(
      'a release without its tag yet: a new export without a new upgrade note '
          'is refused, and the version named where it goes',
      late.startsWith('1 This change adds to a package\'s public API:\n') &&
              late.contains(' in "## 1.1.0" of CHANGELOG.md ')
          ? 'refused'
          : late,
      'refused',
    );
    changelog.writeAsStringSync(
      asReleased.replaceFirst('- `New` is', '- `Later` is new.\n- `New` is'),
    );
    write(library, "export 'src/late.dart';\nexport 'src/later.dart';\n");
    _commit(root, 'Another, with its note');
    check(
      'a release without its tag yet: the note under its version passes',
      await run(Directory(clone('late')), 'HEAD~1', ['--fetch-release']),
      '0 CHANGELOG.md is in order (1 new export line(s), upgrade note '
          'present); public names not compared: there is no tag v1.1.0.\n',
    );
    _git(root, ['tag', 'v1.1.0', 'HEAD~2']);
    final tagged = await run(Directory(clone('tagged')), 'HEAD~1', [
      '--fetch-release',
    ]);
    check(
      'a release with its tag: a note under its version comes too late',
      tagged.startsWith('1 This change adds to a package\'s public API:\n') &&
              tagged.contains(' in "## Unreleased" of CHANGELOG.md ')
          ? 'refused'
          : tagged,
      'refused',
    );
  } on Object catch (e) {
    check('new names on a workspace', 'threw $e', 'the checks');
  } finally {
    _delete(root);
    _delete(shallow);
  }
}

/// The preview shows the section of a version in the order of its kind,
/// and `--fragments-only` of the check refuses a note added to
/// CHANGELOG.md; each on a workspace in a git repository of its own.
Future<void> _previewAndSwitchChecks(
  void Function(String, Object?, Object?) check,
) async {
  const security = '### Security\n\n- A hole [R3].\n\n';
  const changed = '### Changed\n\n$upgradeLabel\n\n- New name [R4].\n\n';
  const fixed = '### Fixed\n\n- By hand [R1].\n- Fragment fix [R2].\n\n';
  var root = _workspace();
  try {
    final before = _snapshot(root);
    var out = StringBuffer();
    var errors = StringBuffer();
    var code = preview(root.path, out, errors);
    check(
      'preview without a version: the next minor, in a minor\'s order',
      '$code $out',
      '0 ## 1.1.0\n\n$security$changed$fixed',
    );
    check(
      'preview without a version: one line says which version is shown',
      '$errors',
      'Shown as 1.1.0, the next minor release after 1.0.0 (sections: '
          'Security, Added, Changed, Fixed). A patch has another order: '
          'dart run tool/changelog.dart --preview <version>.\n',
    );
    out = StringBuffer();
    errors = StringBuffer();
    code = preview(root.path, out, errors, version: '1.0.1');
    check(
      'preview of a patch: its order, and nothing else said',
      '$code $out|$errors',
      '0 ## 1.0.1\n\n$security$fixed$changed|',
    );
    out = StringBuffer();
    code = preview(root.path, out, StringBuffer(), version: '2.0.0');
    check(
      'preview of a major: a minor\'s order',
      '$code $out',
      '0 ## 2.0.0\n\n$security$changed$fixed',
    );
    check('preview: no file changed', _snapshot(root) == before, true);

    // The release writes what the preview of the same version showed.
    final shown = StringBuffer();
    preview(root.path, shown, StringBuffer(), version: '1.1.0');
    final released = release(
      root.path,
      '1.1.0',
      summary: 'A minor',
      summaryId: 'Sebuah minor',
      out: StringBuffer(),
      err: StringBuffer(),
    );
    check(
      'the release of a version writes the section its preview showed',
      [
        released,
        _sectionOf(
          File('${root.path}/CHANGELOG.md').readAsStringSync(),
          '1.1.0',
        ),
      ],
      [0, '$shown'],
    );

    // The release commit itself passes the check, with the switch too.
    _commit(root, 'Release 1.1.0');
    for (final fragmentsOnly in [false, true]) {
      final checkErrors = StringBuffer();
      final checkCode = await checkChangelog(
        root.path,
        'HEAD~1',
        StringBuffer(),
        checkErrors,
        fragmentsOnly: fragmentsOnly,
      );
      check(
        'check of a release commit'
            '${fragmentsOnly ? ' with --fragments-only' : ''}: in order',
        '$checkCode $checkErrors',
        '0 ',
      );
    }
  } on Object catch (e) {
    check('preview: the section of a version', 'threw $e', 'a section');
  } finally {
    _delete(root);
  }

  // --fragments-only: a commit that adds a note to CHANGELOG.md.
  root = _workspace();
  try {
    final changelog = File('${root.path}/CHANGELOG.md');
    final long = '- Another by hand [R8], ${'long ' * 30}end.';
    changelog.writeAsStringSync(
      changelog.readAsStringSync().replaceFirst(
        '- By hand [R1].\n',
        '- By hand [R1].\n$long\n  (its second line)\n',
      ),
    );
    _commit(root, 'A note by hand');
    var errors = StringBuffer();
    var code = await checkChangelog(
      root.path,
      'HEAD~1',
      StringBuffer(),
      errors,
      fragmentsOnly: true,
    );
    const refusal =
        'This change leaves more notes under "## Unreleased" of '
        'CHANGELOG.md than it found. These are new there:\n';
    const advice =
        'Write new notes in a fragment, changelog.d/<branch>.md, instead '
        '(changelog.d/README.md); correcting a note that is there is fine.\n';
    check(
      '--fragments-only: a note added to CHANGELOG.md is refused, named '
          '(its first 100 characters)',
      '$code $errors',
      '1 $refusal  ${long.substring(0, 100)}...\n$advice',
    );
    errors = StringBuffer();
    code = await checkChangelog(root.path, 'HEAD~1', StringBuffer(), errors);
    check(
      'without --fragments-only the same change is in order',
      '$code $errors',
      '0 ',
    );
    // The command line: the switch is honoured, and only when given.
    for (final (args, expected) in [
      (['--base=HEAD~1', '--fragments-only'], 1),
      (['--fragments-only', '--base=HEAD~1'], 1),
      (['--base=HEAD~1'], 0),
    ]) {
      errors = StringBuffer();
      code = await checkCommand(
        args,
        root: root.path,
        out: StringBuffer(),
        err: errors,
      );
      check(
        'changelog_check.dart ${args.join(' ')}: exit code $expected',
        '$code ${'$errors'.startsWith(refusal)}',
        '$expected ${expected == 1}',
      );
    }
    for (final args in [
      ['--fragment-only'],
      ['--base=HEAD~1', '--verbose'],
      ['HEAD~1'],
      ['--base='],
      ['--base'],
    ]) {
      errors = StringBuffer();
      final said = StringBuffer();
      code = await checkCommand(args, root: root.path, out: said, err: errors);
      check(
        'changelog_check.dart ${args.join(' ')}: refused as an argument it '
        'does not know (64), nothing checked',
        [code, '$said', '$errors'.startsWith('Unknown argument ')],
        [64, '', true],
      );
    }

    // A commit that corrects the note is in order with the switch.
    changelog.writeAsStringSync(
      changelog.readAsStringSync().replaceFirst('long end.', 'long, end.'),
    );
    _commit(root, 'The note, corrected');
    errors = StringBuffer();
    code = await checkCommand(
      ['--base=HEAD~1', '--fragments-only'],
      root: root.path,
      out: StringBuffer(),
      err: errors,
    );
    check(
      '--fragments-only: a commit that corrects a note by hand is in order',
      '$code $errors',
      '0 ',
    );

    // The next commit adds a fragment and an opening paragraph only.
    File('${root.path}/changelog.d/c-more.md')
        .writeAsStringSync('### Fixed\n\n- One more [R9].\n');
    changelog.writeAsStringSync(
      changelog.readAsStringSync().replaceFirst(
        '## Unreleased\n\n',
        '## Unreleased\n\nA patch. Upgrade.\n\n',
      ),
    );
    _commit(root, 'A fragment and the opening paragraph');
    final out = StringBuffer();
    errors = StringBuffer();
    code = await checkChangelog(
      root.path,
      'HEAD~1',
      out,
      errors,
      fragmentsOnly: true,
    );
    check(
      '--fragments-only: a fragment and an opening paragraph are in order',
      '$code $out|$errors',
      '0 CHANGELOG.md is in order, 3 fragment(s).\n|',
    );
  } on Object catch (e) {
    check('--fragments-only on a workspace', 'threw $e', 'two checks');
  } finally {
    _delete(root);
  }
}

/// The opening paragraphs, written by hand above the first sub-header of
/// `## Unreleased`, are kept as written, the empty lines between them
/// too. An empty line inside a note written by hand is another matter and
/// is dropped, as before.
void _openingChecks(
  void Function(String, Object?, Object?) check,
  String empty,
) {
  String withOpening(String opening) => empty
      .replaceFirst('## Unreleased\n\n', '## Unreleased\n\n$opening\n\n')
      .replaceFirst('### Fixed\n\n', '### Fixed\n\n- A bug.\n\n');
  String released(String changelog, String version) {
    try {
      return _sectionOf(_release(changelog, version), version);
    } on StateError catch (e) {
      return 'refused: ${e.message}';
    }
  }

  for (final (name, opening) in [
    ('one paragraph of two lines', 'A release. Two lines\nof it.'),
    ('two paragraphs', 'Para one.\n\nPara two.'),
    (
      'three paragraphs',
      'Para one,\nwrapped.\n\n**Para two** says more.\n\nPara three.',
    ),
    ('two paragraphs two empty lines apart', 'Para one.\n\n\nPara two.'),
    (
      'a list between two paragraphs',
      'Opening:\n\n- point one\n- point two\n\nAnd a last word.',
    ),
    (
      'a code block between two paragraphs',
      'Run:\n\n```bash\ndart run x\n\n- no note\n### no header\n```\n\n'
          'Then read on.',
    ),
  ]) {
    for (final version in ['1.0.1', '1.1.0']) {
      check(
        'an opening of $name is kept as written ($version)',
        released(withOpening(opening), version),
        '## $version\n\n$opening\n\n### Fixed\n\n- A bug.\n\n',
      );
    }
  }
  check(
    'a line of spaces between two paragraphs comes out as an empty line',
    released(withOpening('Para one.\n   \nPara two.'), '1.0.1'),
    '## 1.0.1\n\nPara one.\n\nPara two.\n\n### Fixed\n\n- A bug.\n\n',
  );
  check(
    'empty lines above the opening and below it are not part of it',
    released(withOpening('\n\nPara one.\n\nPara two.\n\n\n'), '1.0.1'),
    '## 1.0.1\n\nPara one.\n\nPara two.\n\n### Fixed\n\n- A bug.\n\n',
  );
  check(
    'an empty line inside a note written by hand is dropped, as before',
    released(
      empty.replaceFirst(
        '### Fixed\n\n',
        '### Fixed\n\n- A note:\n  - nested\n\n  A paragraph of the note.\n\n'
            '- The next note.\n\n',
      ),
      '1.0.1',
    ),
    '## 1.0.1\n\n### Fixed\n\n- A note:\n  - nested\n'
        '  A paragraph of the note.\n- The next note.\n\n',
  );
  for (final (line, naming) in [
    ('* a star', 'CHANGELOG.md:9: "* a star": a note starts with "- "'),
    ('#### Deep', 'CHANGELOG.md:9: unknown header "#### Deep" under'),
  ]) {
    final problems = _validate(withOpening('Para one.\n\n$line')).problems;
    check(
      '"$line" in the opening is refused, as before',
      [
        problems.length,
        problems.join('\n').contains(naming) ? naming : problems.join('\n'),
      ],
      [1, naming],
    );
  }
}

/// Notes that would hide in a release are refused with their file and
/// line: a fragment in a directory under `changelog.d/`, a note without
/// text, a security note whose prefix is not exactly `- Security: `, and
/// a `- Security: ` note among the upgrade notes.
void _hidingNoteChecks(void Function(String, Object?, Object?) check) {
  const top = '### Added\n\n### Changed\n\n$upgradeLabel\n\n';
  String fixed(String note) =>
      _withOlder('## Unreleased\n\n$top### Fixed\n\n$note\n\n');
  // One problem, at [start], saying [naming]; else the problems themselves.
  List<String> seen(List<String> problems, String start, String naming) => [
    for (final problem in problems)
      problem.startsWith(start) && problem.contains(naming)
          ? 'refused'
          : problem,
  ];

  const exactly = 'a security note starts with exactly "- Security: "';
  for (final (name, note, naming) in [
    ('an empty note', '- ', 'the note is empty.'),
    ('a note of spaces', '-    ', 'the note is empty.'),
    ('"security:" in lower case', '- security: a hole.', exactly),
    ('"SECURITY:"', '- SECURITY: a hole.', exactly),
    ('"Security:" without the space', '- Security:a hole.', exactly),
    ('"Security:" and nothing', '- Security:', exactly),
    ('"**Security:**"', '- **Security:** a hole.', exactly),
    ('"**Security**:"', '- **Security**: a hole.', exactly),
    ('"_Security:_"', '- _Security:_ a hole.', exactly),
    ('"Security :"', '- Security : a hole.', exactly),
    ('"Security:" after two spaces', '-  Security: a hole.', exactly),
    (
      '"Security:" and two spaces',
      '- Security:  a hole.',
      'one space follows "Security:"',
    ),
    (
      '"Security: " and nothing',
      '- Security: ',
      'the note has no text after "Security: ".',
    ),
  ]) {
    check(
      '$name by hand under "### Fixed": refused, naming the line',
      seen(
        _validate(fixed(note)).problems,
        'CHANGELOG.md:13: "$note": ',
        naming,
      ),
      ['refused'],
    );
    check(
      '$name by hand under "### Security": refused, naming the line',
      seen(
        _validate(
          _withOlder(
            '## Unreleased\n\n### Security\n\n$note\n\n$top### Fixed\n\n',
          ),
        ).problems,
        'CHANGELOG.md:7: "$note": ',
        naming,
      ),
      ['refused'],
    );
    check(
      '$name in a fragment: refused, naming the line',
      seen(
        fragmentProblems('bad.md', '### Fixed\n\n- A note.\n$note\n'),
        'changelog.d/bad.md:4: "$note": ',
        naming,
      ),
      ['refused'],
    );
  }
  for (final note in [
    '- Security fix: the hole is closed.',
    '- Security of sessions: tighter.',
    '- `Security: ` is the prefix of a security note.',
    '- Insecurity: none.',
    '- A note on security: it matters.',
  ]) {
    check('"$note" is an ordinary note', [
      ..._validate(fixed(note)).problems,
      ...fragmentProblems('ok.md', '### Fixed\n\n$note\n'),
    ], <String>[]);
  }

  // A breaking note is written `- Breaking: ` exactly (#857), so that a
  // patch release can refuse it; any other spelling is refused here, in
  // the pull request, rather than slip into a patch.
  const breakingExactly =
      'a breaking note starts with exactly "- Breaking: " (a capital B, '
      'the colon, one space, no emphasis, no "change") and then its text, '
      'so that a patch release can refuse it; a note about a name that '
      'reads so puts the name in backticks.';
  for (final note in [
    '- Breaking change: `Old` is removed.',
    '- Breaking changes: `Old` is removed.',
    '- **Breaking change:** `Old` is removed.',
    '- BREAKING CHANGE: `Old` is removed.',
    '- **BREAKING** `Old` is removed.',
    '- BREAKING `Old` is removed.',
    '- [Breaking] `Old` is removed.',
    '- (Breaking) `Old` is removed.',
    '- Breaking — `Old` is removed.',
    '- Breaking – `Old` is removed.',
    '- Breaking - `Old` is removed.',
    '- Breaking : `Old` is removed.',
    '- breaking: `Old` is removed.',
    '- BREAKING: `Old` is removed.',
    '- **Breaking:** `Old` is removed.',
    '- **Breaking**: `Old` is removed.',
    '- _Breaking:_ `Old` is removed.',
    '- Breaking:`Old` is removed.',
    '- Breaking:  `Old` is removed.',
    '- Breaking::of() is new.',
    '-  Breaking: `Old` is removed.',
    '- Breaking:',
    '- Breaking: ',
  ]) {
    check(
      '"$note" by hand: refused, naming the line',
      _validate(_withOlder('## Unreleased\n\n$top### Fixed\n\n$note\n\n'))
          .problems,
      ['CHANGELOG.md:13: "$note": $breakingExactly'],
    );
    check(
      '"$note" in a fragment: refused, naming the line',
      fragmentProblems('bad.md', '### Upgrade notes\n\n- A note.\n$note\n'),
      ['changelog.d/bad.md:4: "$note": $breakingExactly'],
    );
  }
  for (final note in [
    '- Breaking: `Old` is removed; use `New`.',
    '- Not breaking: the old name still works.',
    '- Non-breaking: the default stays.',
    '- Breaking out of a loop: `break` inside `each` stops it.',
    '- Breaking changes in 1.31 are listed in the upgrade guide.',
    '- `Breaking:` is the prefix of a breaking note.',
    '- A note on breaking: none here.',
  ]) {
    check('"$note" is an ordinary note', [
      ..._validate(fixed(note)).problems,
      ...fragmentProblems('ok.md', '### Upgrade notes\n\n$note\n'),
    ], <String>[]);
  }

  // Among the upgrade notes a security note would stay: refused.
  const stays = 'a "- Security: " note among the upgrade notes would stay';
  check(
    'a "- Security: " note under the upgrade label by hand: refused',
    seen(
      _validate(
        _withOlder('## Unreleased\n\n$top- Security: a hole.\n\n### Fixed\n\n'),
      ).problems,
      'CHANGELOG.md:11: "- Security: a hole.": ',
      stays,
    ),
    ['refused'],
  );
  check(
    'a "- Security: " note under "### Upgrade notes" of a fragment: refused',
    seen(
      fragmentProblems('bad.md', '### Upgrade notes\n\n- Security: a hole.\n'),
      'changelog.d/bad.md:3: "- Security: a hole.": ',
      stays,
    ),
    ['refused'],
  );
  // Under "### Security" written by hand the prefix is dropped, as from
  // any other section.
  check(
    'a "- Security: " note under "### Security" by hand loses the prefix',
    _assemble(
      _withOlder(
        '## Unreleased\n\n### Security\n\n'
        '- Security: written with the prefix.\n- Written without it.\n\n'
        '$top### Fixed\n\n- Security: from the fixes.\n\n',
      ),
      const [],
    ),
    '### Security\n\n- Written with the prefix.\n- Written without it.\n'
        '- From the fixes.\n\n',
  );

  // A file in a directory under changelog.d/ is read, to be refused.
  check(
    'a fragment in a directory under changelog.d/: refused, naming it',
    fragmentProblems('later/c-lost.md', '### Fixed\n\n- A lost note.\n'),
    [
      'changelog.d/later/c-lost.md: a fragment is a file of changelog.d/ '
          'itself; this one is in a directory under it, where no release '
          'reads it. Move it up.',
    ],
  );
  final directory = Directory.systemTemp.createTempSync('daravel_fragments_');
  try {
    for (final name in [
      'b.md',
      'README.md',
      'later/c-lost.md',
      'later/deep/d.md',
      'a.md',
    ]) {
      File('${directory.path}/$name')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('### Fixed\n\n- From $name.\n');
    }
    final files = readFragmentFiles(directory);
    check(
      'the fragment files: those of the directory by name, README.md left '
      'out, and those under it by their path',
      files.keys.toList(),
      ['a.md', 'b.md', 'later/c-lost.md', 'later/deep/d.md'],
    );
    final problems = <String>[];
    final fragments = readFragments(directory, problems: problems);
    check(
      'reading the fragments: two fragments, two files refused for their '
      'place',
      [
        [for (final f in fragments) f.name],
        [for (final p in problems) p.split(': ').first],
      ],
      [
        ['a', 'b'],
        ['changelog.d/later/c-lost.md', 'changelog.d/later/deep/d.md'],
      ],
    );
  } finally {
    directory.deleteSync(recursive: true);
  }
}

/// The CHANGELOG.md of a package at a release: `## Unreleased` becomes the
/// version and loses its "Not on pub.dev yet:" line, exactly, or the file
/// is refused with its path and line.
void _packageChangelogChecks(void Function(String, Object?, Object?) check) {
  const path = 'packages/extra/CHANGELOG.md';
  const sentence = 'Not on pub.dev yet: first published after 1.0.0.';
  const older =
      '## 1.0.0\n\n'
      'Not on pub.dev yet: a line of an older section, which stays.\n\n'
      '- Version number aligned with 1.0.0.\n';
  // The text, whether it is a first release, and the problems.
  List<Object?> of(String text) {
    final released = releasePackageChangelog(path, text, '1.1.0');
    return [released.text, released.firstRelease, released.problems];
  }

  check(
    'a package not on pub.dev yet: the one line goes, with the empty line '
    'after it; the same line of an older section stays',
    of(
      '# Changelog\n\n## Unreleased\n\n$sentence\n\n'
      '- First [P1].\n- Second [P2].\n\n$older',
    ),
    [
      '# Changelog\n\n## 1.1.0\n\n- First [P1].\n- Second [P2].\n\n$older',
      true,
      <String>[],
    ],
  );
  check(
    'the line right above the first note: only the line goes',
    of('# Changelog\n\n## Unreleased\n\n$sentence\n- First [P1].\n\n$older'),
    ['# Changelog\n\n## 1.1.0\n\n- First [P1].\n\n$older', true, <String>[]],
  );
  check(
    'the unreleased section as the last of the file',
    of('# Changelog\n\n## Unreleased\n\n$sentence\n\n- First [P1].\n'),
    ['# Changelog\n\n## 1.1.0\n\n- First [P1].\n', true, <String>[]],
  );
  check(
    'notes written ahead, without the line: the header alone changes',
    of('# Changelog\n\n## Unreleased\n\n- Ahead [P1].\n\n$older'),
    ['# Changelog\n\n## 1.1.0\n\n- Ahead [P1].\n\n$older', false, <String>[]],
  );
  const hasVersion =
      '# Changelog\n\n## Unreleased\n\n$sentence\n\n- Ahead [P1].\n\n'
      '## 1.1.0\n\n- Written by hand.\n';
  check('the version there already: the file stays as it is', of(hasVersion), [
    hasVersion,
    false,
    <String>[],
  ]);
  check(
    'neither: the entry of the version goes under "# Changelog"',
    of('# Changelog\n\n$older'),
    [
      '# Changelog\n\n## 1.1.0\n\n'
          '- Version aligned with Daravel 1.1.0; see the '
          '[changelog](https://github.com/daravel-dev/daravel/blob/v1.1.0/CHANGELOG.md#110).\n\n'
          '$older',
      false,
      <String>[],
    ],
  );
  check(
    '"## Unreleased" and the line inside a code block of an older note are '
    'text: the entry goes under "# Changelog"',
    (of(
              '# Changelog\n\n## 1.0.0\n\n- An example:\n  ```\n'
              '## Unreleased\n$sentence\n  ```\n',
            )[0]
            as String?)
        ?.startsWith('# Changelog\n\n## 1.1.0\n\n- Version aligned'),
    true,
  );

  // Refused: nothing to write, one problem that names the line.
  const head = '# Changelog\n\n## Unreleased\n\n';
  for (final (name, text, naming) in [
    (
      'a sentence wrapped over two lines',
      '${head}Not on pub.dev yet: first published\nafter 1.0.0.\n\n'
          '- First [P1].\n\n$older',
      '$path:6: "after 1.0.0." goes on with the "Not on pub.dev yet:" '
          'sentence of the line above',
    ),
    (
      'two such lines',
      '$head$sentence\n\nNot on pub.dev yet: once more.\n\n'
          '- First [P1].\n\n$older',
      '$path:7: a second "Not on pub.dev yet:" line under "## Unreleased" '
          '(the first is at line 5)',
    ),
    (
      'the line as all there is',
      '$head$sentence\n\n$older',
      '$path:3: "## Unreleased" has no "- " note besides the '
          '"Not on pub.dev yet:" line: "## 1.1.0" would be an empty section.',
    ),
    (
      'the line and prose, no note',
      '$head$sentence\n\nIt will bring much.\n\n$older',
      '$path:3: "## Unreleased" has no "- " note besides the',
    ),
    (
      'an unreleased section with nothing in it',
      '$head$older',
      '$path:3: "## Unreleased" has no "- " note: "## 1.1.0" would be an '
          'empty section.',
    ),
    (
      'the line inside a code block',
      '$head- First [P1]:\n  ```\n$sentence\n  ```\n\n$older',
      '$path:7: the "Not on pub.dev yet:" line is inside a code block',
    ),
    (
      '"### Unreleased"',
      '# Changelog\n\n### Unreleased\n\n$sentence\n\n- First [P1].\n\n$older',
      '$path:3: "### Unreleased" reads as the header of the unreleased notes',
    ),
    (
      '"## Unreleased " with a space after it',
      '# Changelog\n\n## Unreleased \n\n- First [P1].\n\n$older',
      '$path:3: "## Unreleased " reads as the header of the unreleased notes',
    ),
    (
      '"## [Unreleased]"',
      '# Changelog\n\n## [Unreleased]\n\n- First [P1].\n\n$older',
      '$path:3: "## [Unreleased]" reads as the header of the unreleased notes',
    ),
    (
      '"## unreleased"',
      '# Changelog\n\n## unreleased\n\n- First [P1].\n\n$older',
      '$path:3: "## unreleased" reads as the header of the unreleased notes',
    ),
    (
      '"## Unreleased" twice',
      '$head- First [P1].\n\n## Unreleased\n\n- Second [P2].\n\n$older',
      '$path:7: "## Unreleased" is there twice (the first at line 3)',
    ),
    (
      'CRLF line endings',
      '$head$sentence\n\n- First [P1].\n\n$older'.replaceAll('\n', '\r\n'),
      '$path:1: the file has a carriage return (CRLF line endings, or a '
          'stray one).',
    ),
    (
      'a carriage return inside a line',
      '$head- First [P1].\rmore\n\n$older',
      '$path:5: the file has a carriage return',
    ),
    (
      'no "# Changelog" header',
      'Notes without a header.\n',
      '$path has no "# Changelog" header followed by an empty line',
    ),
  ]) {
    final released = releasePackageChangelog(path, text, '1.1.0');
    final problems = released.problems.join('\n');
    check(
      'a package changelog, $name: refused with one problem that names '
      'the line, nothing to write',
      [
        released.text,
        released.firstRelease,
        released.problems.length,
        problems.startsWith(naming) ? naming : problems,
      ],
      [null, false, 1, naming],
    );
  }

  // The package changelogs of this repository, at the next minor release:
  // none is refused, and each that says "Not on pub.dev yet:" under
  // "## Unreleased" (told here by the text alone) is a first release whose
  // new section no longer says so.
  final current = daravelVersionIn(File(versionFile).readAsStringSync());
  final next = current == null ? null : nextMinorAfter(current);
  final packages = [
    for (final entity in Directory('packages').listSync())
      if (entity is Directory &&
          File('${entity.path}/CHANGELOG.md').existsSync())
        entity.path.replaceAll(r'\', '/'),
  ]..sort();
  final wrong = <String>[];
  var first = 0;
  for (final package in packages) {
    final text = File('$package/CHANGELOG.md').readAsStringSync();
    final unpublished = text.contains('\n## Unreleased\n\n$notOnPubDevYet');
    final released = releasePackageChangelog(
      '$package/CHANGELOG.md',
      text,
      next ?? '',
    );
    final written = released.text;
    if (unpublished) {
      first++;
    }
    if (released.problems.isNotEmpty || written == null) {
      wrong.add('$package: ${released.problems}');
    } else if (released.firstRelease != unpublished) {
      wrong.add('$package: first release ${released.firstRelease}');
    } else if (!written.contains('\n## $next\n') ||
        _sectionOf(written, next ?? '').contains(notOnPubDevYet) ||
        written.contains('## Unreleased')) {
      wrong.add('$package: ${written.substring(0, 200)}');
    }
  }
  check(
    'the package changelogs of this repository (${packages.length}, $first '
    'not on pub.dev yet) are written exactly at $next',
    [next != null && packages.isNotEmpty, wrong],
    [true, <String>[]],
  );
}

/// The command lines: an argument a tool does not know is refused (64),
/// nothing is ignored; the preview refuses a version the release refuses.
Future<void> _commandChecks(
  void Function(String, Object?, Object?) check,
) async {
  final root = _workspace();
  try {
    final before = _snapshot(root);
    (int, String, String) previewOf(List<String> args) {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = previewCommand(args, root: root.path, out: out, err: err);
      return (code, '$out', '$err');
    }

    (int, String) releaseOf(List<String> args) {
      final err = StringBuffer();
      final code = releaseCommand(
        args,
        root: root.path,
        out: StringBuffer(),
        err: err,
      );
      return (code, '$err');
    }

    const patch =
        '## 1.0.1\n\n### Security\n\n- A hole [R3].\n\n'
        '### Fixed\n\n- By hand [R1].\n- Fragment fix [R2].\n\n'
        '### Changed\n\n$upgradeLabel\n\n- New name [R4].\n\n';
    for (final args in [
      ['--preview', '1.0.1'],
      ['1.0.1', '--preview'],
    ]) {
      check(
        'changelog.dart ${args.join(' ')}: the section, exit code 0',
        previewOf(args),
        (0, patch, ''),
      );
    }
    for (final args in [
      ['--preview', '--verbose', '1.0.1'],
      ['--preview', '1.0.1', '--dry-run'],
      ['--preview', '1.0.1', '1.0.2'],
      ['--preview', 'next'],
      ['--preview', '1.0.01'],
      ['--preview', '1.0.1+1'],
      ['--preview=1.0.1'],
      ['1.0.1'],
      <String>[],
    ]) {
      final (code, out, err) = previewOf(args);
      check(
        'changelog.dart ${args.join(' ')}: refused as arguments it cannot '
        'take (64), no section',
        [
          code,
          out,
          err.contains('Usage: dart run tool/changelog.dart --preview'),
        ],
        [64, '', true],
      );
    }
    const backwards =
        '0.9.9 does not come after 1.0.0, the version the workspace is at: '
        'a release goes forward (by the order of Semantic Versioning, in '
        'which a pre-release such as 1.28.0-rc.1 comes before 1.28.0).';
    for (final (version, line) in [
      ('1.0.0', 'The workspace is already at 1.0.0.'),
      ('0.9.9', backwards),
    ]) {
      check(
        'changelog.dart --preview $version: refused as the release is, no '
        'section',
        previewOf(['--preview', version]),
        (1, '', '$line\n'),
      );
      check(
        'release.dart $version: refused with that line',
        releaseOf([version, '--summary=a', '--summary-id=b']),
        (1, 'Fix these before the release:\n- $line\nNo file was changed.\n'),
      );
    }
    for (final args in [
      ['1.0.1', '--summary=a', '--summary-id=b', '--dry-run'],
      ['--dry-run', '1.0.1', '--summary=a', '--summary-id=b'],
      ['1.0.1', '--summary=a', '--summary-id=b', '--force'],
      ['1.0.1', '--summary=a', '--summary-id=b', '--summaryid=c'],
      ['1.0.1', '1.0.2', '--summary=a', '--summary-id=b'],
      ['--summary=a', '--summary-id=b'],
      ['1.0.1', '--summary=a'],
      ['1.0.01', '--summary=a', '--summary-id=b'],
      ['1.0.1+1', '--summary=a', '--summary-id=b'],
      ['v1.0.1', '--summary=a', '--summary-id=b'],
    ]) {
      check(
        'release.dart ${args.join(' ')}: refused as arguments it cannot '
        'take (64)',
        releaseOf(args).$1,
        64,
      );
    }
    check(
      'the command lines that were refused changed no file',
      _snapshot(root) == before,
      true,
    );

    // What git has does not stop a preview: a fragment being written is
    // shown; the release waits for it to be committed.
    final draft = File('${root.path}/changelog.d/c-draft.md')
      ..writeAsStringSync('### Fixed\n\n- Being written [R9].\n');
    final (code, out, _) = previewOf(['--preview', '1.0.1']);
    check(
      'changelog.dart --preview shows a fragment git does not track yet',
      [code, out.contains('- Fragment fix [R2].\n- Being written [R9].\n')],
      [0, true],
    );
    final (releaseCode, releaseErrors) = releaseOf([
      '1.0.1',
      '--summary=a',
      '--summary-id=b',
    ]);
    check(
      'release.dart refuses while that fragment is not tracked',
      [
        releaseCode,
        releaseErrors.contains('changelog.d/c-draft.md is not tracked by git'),
      ],
      [1, true],
    );
    draft.deleteSync();

    // And the command that releases.
    check(
      'release.dart 1.0.1 --summary=... --summary-id=...: released',
      releaseOf(['1.0.1', '--summary=A patch', '--summary-id=Sebuah patch']),
      (0, ''),
    );
    check(
      'release.dart: the section is the one changelog.dart --preview 1.0.1 '
      'printed',
      _sectionOf(File('${root.path}/CHANGELOG.md').readAsStringSync(), '1.0.1'),
      patch,
    );
    check(
      'changelog_check.dart --base=HEAD after the release: in order',
      await checkCommand(
        ['--base=HEAD'],
        root: root.path,
        out: StringBuffer(),
        err: StringBuffer(),
      ),
      0,
    );
  } on Object catch (e) {
    check('the command lines', 'threw $e', 'exit codes');
  } finally {
    _delete(root);
  }
}

/// What git prints is read as UTF-8, like the files: a note with `→` or
/// `é` on the base is the same note in the working tree. With the code
/// page of a Windows console they differed, and both rules that compare
/// the two sides went wrong.
Future<void> _utf8Checks(void Function(String, Object?, Object?) check) async {
  final root = _workspace(
    replace: {
      'CHANGELOG.md':
          '# Changelog\n\n## Unreleased\n\n### Added\n\n### Changed\n\n'
          '$upgradeLabel\n\n- `Naïve` → `Naive`: renamed [R0].\n\n'
          '### Fixed\n\n- By hand: A → B, café [R1].\n\n'
          '## 1.0.0\n\n- First.\n',
      'changelog.d/b-new.md':
          '### Added\n\n- Security: a hole [R3].\n\n'
          '### Upgrade notes\n\n- New name `Ünïcode` → hide it [R4].\n',
      'packages/daravel/lib/daravel.dart':
          "export 'src/foundation/version.dart';\n",
    },
  );
  try {
    Future<String> checked({bool fragmentsOnly = false}) async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await checkChangelog(
        root.path,
        'HEAD~1',
        out,
        err,
        fragmentsOnly: fragmentsOnly,
      );
      return '$code $out|$err';
    }

    File file(String path) => File('${root.path}/$path');
    file('changelog.d/c-more.md')
        .writeAsStringSync('### Fixed\n\n- One more: x → y [R5].\n');
    _commit(root, 'A fragment');
    check(
      'notes with "→" and "é" on the base: a change that adds a fragment '
          'passes --fragments-only',
      await checked(fragmentsOnly: true),
      '0 CHANGELOG.md is in order, 3 fragment(s).\n|',
    );

    file('CHANGELOG.md').writeAsStringSync(
      file('CHANGELOG.md').readAsStringSync().replaceFirst(
        'café [R1].\n',
        'café [R1].\n- One more by hand [R8].\n',
      ),
    );
    _commit(root, 'A note by hand');
    check(
      'notes with "→" and "é" on the base: --fragments-only names the one '
          'note that is new, and no other',
      await checked(fragmentsOnly: true),
      '1 |This change leaves more notes under "## Unreleased" of '
          'CHANGELOG.md than it found. These are new there:\n'
          '  - One more by hand [R8].\n'
          'Write new notes in a fragment, changelog.d/<branch>.md, instead '
          '(changelog.d/README.md); correcting a note that is there is '
          'fine.\n',
    );

    final library = file('packages/daravel/lib/daravel.dart');
    library.writeAsStringSync(
      "${library.readAsStringSync()}export 'src/x.dart';\n",
    );
    _commit(root, 'An export without an upgrade note');
    final withoutNote = await checked();
    check(
      'upgrade notes with "→" on the base: a new export without a new '
          'upgrade note is refused',
      withoutNote.startsWith(
            '1 |This change adds to a package\'s public API:\n'
            "  packages/daravel/lib/daravel.dart: export 'src/x.dart';\n",
          )
          ? 'refused'
          : withoutNote,
      'refused',
    );

    library.writeAsStringSync(
      "${library.readAsStringSync()}export 'src/y.dart';\n",
    );
    file('changelog.d/c-export.md').writeAsStringSync(
      '### Upgrade notes\n\n- New public name `Y` → hide it [R7].\n',
    );
    _commit(root, 'An export with its upgrade note');
    check(
      'upgrade notes with "→" on the base: a new export with its upgrade '
          'note passes',
      await checked(),
      '0 CHANGELOG.md is in order, 4 fragment(s) (1 new export line(s), '
          'upgrade note present).\n|',
    );
  } on Object catch (e) {
    check('text from git as UTF-8', 'threw $e', 'four checks');
  } finally {
    _delete(root);
  }
}

/// The number of times [part] is in [text].
int _count(String text, String part) => part.allMatches(text).length;

/// A changelog with [unreleased] above one released version.
String _withOlder(String unreleased) =>
    '# Changelog\n\n$unreleased## 1.0.0\n\n### Fixed\n\n- Old release [OLD].\n';

/// Hostile input: every line of the notes is in the version's section
/// once, or the input is refused with the file, the line number and the
/// line, by `--preview`, the check and the release alike (they all call
/// [validateReleaseInput]; [releaseChangelog] refuses with the same text).
void _inputChecks(void Function(String, Object?, Object?) check) {
  // Refused: each of [naming] is in the problems, which the release
  // repeats word for word.
  void refused(
    String name,
    String changelog,
    List<String> naming, {
    Map<String, String> fragments = const {},
    String current = '1.0.0',
  }) {
    try {
      final input = _validate(
        changelog,
        fragments: fragments,
        current: current,
      );
      final text = input.problems.join('\n');
      check('$name: refused, naming the line', [
        for (final part in naming)
          if (!text.contains(part)) 'no <$part> in <$text>',
      ], <String>[]);
      if (fragments.isEmpty) {
        String? error;
        try {
          _release(changelog, '9.9.9', current: current);
        } on StateError catch (e) {
          error = e.message;
        }
        check('$name: the release refuses with the same text', error, text);
      }
    } on Object catch (e) {
      check('$name: refused', 'threw $e', 'problems');
    }
  }

  // Accepted: [markers] are in the section once each, in this order, and
  // once each in the released file, with the older release.
  String? accepted(
    String name,
    String changelog,
    List<String> markers, {
    Map<String, String> fragments = const {},
    String current = '1.0.0',
  }) {
    try {
      final input = _validate(
        changelog,
        fragments: fragments,
        current: current,
      );
      check('$name: accepted', input.problems, <String>[]);
      final section = _assemble(
        input.changelog,
        input.fragments,
        current: current,
      );
      check(
        '$name: every note once in the section, in order',
        [
          for (final marker in markers) _count(section, marker),
          for (var i = 1; i < markers.length; i++)
            section.indexOf(markers[i - 1]) < section.indexOf(markers[i]),
        ],
        [
          for (final _ in markers) 1,
          for (var i = 1; i < markers.length; i++) true,
        ],
      );
      final released = _release(
        changelog,
        '9.9.9',
        fragments: input.fragments,
        current: current,
      );
      check(
        '$name: every note once in the released file',
        [
          for (final marker in markers) _count(released, marker),
          _count(released, '[OLD]'),
          released.contains('\r'),
        ],
        [for (final _ in markers) 1, _count(changelog, '[OLD]'), false],
      );
      return section;
    } on Object catch (e) {
      check('$name: accepted', 'threw $e', 'a section');
      return null;
    }
  }

  const rest = '### Added\n\n### Changed\n\n$upgradeLabel\n\n### Fixed\n\n';
  const top = '### Added\n\n### Changed\n\n$upgradeLabel\n\n';

  // Headers the check let through.
  for (final header in [
    '### security',
    '###Security',
    '#### Security',
    '### Security ',
  ]) {
    refused(
      'header "$header"',
      _withOlder('## Unreleased\n\n$header\n\n- A note [N1].\n\n$rest'),
      ['CHANGELOG.md:5: unknown header "$header" under'],
    );
  }
  refused(
    'header "### Removed"',
    _withOlder('## Unreleased\n\n$rest### Removed\n\n- Dropped [N1].\n\n'),
    ['CHANGELOG.md:13: unknown header "### Removed" under'],
  );
  refused(
    'header "### Upgrade notes" in CHANGELOG.md',
    _withOlder(
      '## Unreleased\n\n### Added\n\n### Changed\n\n### Upgrade notes\n\n'
      '- Direct [N1].\n\n$upgradeLabel\n\n### Fixed\n\n',
    ),
    ['CHANGELOG.md:9: unknown header "### Upgrade notes" under'],
  );
  refused(
    'a "# " line at the start of a line of a note',
    _withOlder(
      '## Unreleased\n\n### Added\n\n- First note [N1]\n# comment [N2]\n\n'
      '### Changed\n\n$upgradeLabel\n\n### Fixed\n\n',
    ),
    ['CHANGELOG.md:8: unknown header "# comment [N2]" under'],
  );

  // A known header inside a code block is text of the note.
  final hijack = accepted(
    '"### Added" inside a code block',
    _withOlder(
      '## Unreleased\n\n$top### Fixed\n\n'
      '- Note before [N1]\n\n'
      '  ```markdown\n'
      '### Added\n'
      '  - Inside [N2]\n'
      '\n'
      '\n'
      '  ```\n\n'
      '- Note after [N3]\n\n',
    ),
    ['[N1]', '[N2]', '[N3]'],
  );
  check(
    'the block stays whole under "### Fixed"',
    hijack,
    '### Fixed\n\n- Note before [N1]\n  ```markdown\n### Added\n'
        '  - Inside [N2]\n\n\n  ```\n- Note after [N3]\n\n',
  );

  // Headers inside a code block are not headers. A block
  // that is not indented under its note, after an empty line, belongs to
  // no note: refused, by the line that opens it.
  refused(
    'a code block that belongs to no note',
    _withOlder(
      '## Unreleased\n\n$top### Fixed\n\n- A note [N1]:\n\n'
      '```markdown\n### Custom\n- inside [N2]\n```\n\n',
    ),
    ['CHANGELOG.md:15: "```markdown": text under a sub-header is'],
  );
  accepted(
    '"### Custom" inside a code block of a note',
    _withOlder(
      '## Unreleased\n\n$top### Fixed\n\n- A note [N1]:\n\n'
      '  ```markdown\n### Custom [N2]\n- inside [N3]\n  ```\n\n',
    ),
    ['[N1]', '[N2]', '[N3]'],
  );
  refused(
    'a code block with "## 2.0.0" that belongs to no note',
    _withOlder(
      '## Unreleased\n\n$top### Fixed\n\n- First fix [N1]:\n\n'
      '```markdown\n## 2.0.0\n- Example [N2]\n```\n\n- A fix after [N3]\n\n',
    ),
    ['CHANGELOG.md:15: "```markdown": text under a sub-header is'],
  );
  final fenced = accepted(
    '"## 2.0.0" inside a code block of a note',
    _withOlder(
      '## Unreleased\n\n$top### Fixed\n\n- First fix [N1]:\n'
      '  ```markdown\n## 2.0.0\n- Example [N2]\n  ```\n\n'
      '- A fix after [N3]\n\n',
    ),
    ['[N1]', '[N2]', '[N3]'],
  );
  check(
    '"## 2.0.0" in the block is kept, once',
    _count(fenced ?? '', '\n## 2.0.0\n'),
    1,
  );
  refused(
    'a code block that is never closed',
    _withOlder('## Unreleased\n\n$top### Fixed\n\n- A fix [N1]\n  ```dart\n'),
    ['CHANGELOG.md:14: "  ```dart": this code block is never closed.'],
  );

  // A "## " line that is not a version.
  refused(
    'a "## " line under "## Unreleased"',
    _withOlder(
      '## Unreleased\n\n### Fixed\n\n- Before [N1].\n\n'
      '## Breaking Notes\n\n- Hidden [N2].\n\n$top',
    ),
    ['CHANGELOG.md:9: "## Breaking Notes" under "## Unreleased" is neither'],
  );

  // "* " bullets and loose text.
  refused(
    'a "* " bullet and loose text',
    _withOlder(
      '## Unreleased\n\n### Added\n\n* Star [N1]\n\nLoose text [N2]\n\n'
      '### Changed\n\n$upgradeLabel\n\n* Upgrade star [N3]\n\n'
      '### Fixed\n\n- A fix [N4].\n\n',
    ),
    [
      'CHANGELOG.md:7: "* Star [N1]": a note starts with "- "',
      'CHANGELOG.md:9: "Loose text [N2]": text under a sub-header is',
      'CHANGELOG.md:15: "* Upgrade star [N3]": a note starts with "- "',
    ],
  );
  refused(
    'only a "* " bullet',
    _withOlder('## Unreleased\n\n$top### Fixed\n\n* Only star [N1].\n\n'),
    ['CHANGELOG.md:13: "* Only star [N1].": a note starts with "- "'],
  );
  refused(
    'a "* " bullet under the upgrade label',
    _withOlder(
      '## Unreleased\n\n$top* Upgrade via star [N1].\n\n'
      '### Fixed\n\n- A fix [N2].\n\n',
    ),
    ['CHANGELOG.md:11: "* Upgrade via star [N1].": a note starts with "- "'],
  );
  refused(
    'text under the upgrade label',
    _withOlder(
      '## Unreleased\n\n${top}Upgrade in prose [N1].\n\n'
      '### Fixed\n\n- A fix [N2].\n\n',
    ),
    ['CHANGELOG.md:11: "Upgrade in prose [N1].": text under a sub-header'],
  );
  final labelled = accepted(
    'the upgrade label with a note of several lines',
    _withOlder(
      '## Unreleased\n\n$top- Upgrading [N1]:\n  * nested [N2]\nnext line '
      '[N3]\n\n  after an empty line [N4]\n\n### Fixed\n\n',
    ),
    ['[N1]', '[N2]', '[N3]', '[N4]'],
  );
  check(
    'the label stays above every line under it',
    labelled,
    '### Changed\n\n$upgradeLabel\n\n- Upgrading [N1]:\n  * nested [N2]\n'
        'next line [N3]\n  after an empty line [N4]\n\n',
  );

  // Line endings.
  const endings =
      '## Unreleased\n\n### Security\n\n- Sec [N1].\n\n'
      '### Added\n\n### Changed\n\n$upgradeLabel\n\n### Fixed\n\n- Fix [N2].\n\n';
  accepted('CRLF line endings', _withOlder(endings).replaceAll('\n', '\r\n'), [
    '[N1]',
    '[N2]',
  ]);
  accepted(
    'CRLF on some lines',
    _withOlder(
      endings.replaceFirst(
        '### Security\n\n- Sec [N1].\n',
        '### Security\r\n\r\n- Sec [N1].\r\n',
      ),
    ),
    ['[N1]', '[N2]'],
  );
  refused(
    'a carriage return that is not a line ending',
    _withOlder(endings.replaceFirst('### Security\n\n', '### Security\r\r')),
    [
      'CHANGELOG.md:5: "### Security\\r\\r- Sec [N1]." holds a carriage '
          'return',
    ],
  );

  // "## Unreleased" is the last section of the file.
  const last =
      '# Changelog\n\n## Unreleased\n\n$top### Fixed\n\n- Initial note [N1].';
  for (final (name, text) in [
    ('without a newline at the end', last),
    ('with a newline at the end', '$last\n'),
  ]) {
    accepted('the last section, $name', text, ['[N1]']);
    String? released;
    try {
      released = _release(text, '9.9.9');
    } on StateError catch (e) {
      released = 'refused: ${e.message}';
    }
    check(
      'the last section, $name: released',
      released,
      '# Changelog\n\n$unreleasedTemplate'
          '## 9.9.9\n\n### Fixed\n\n- Initial note [N1].\n',
    );
  }

  // A byte order mark at the start of the text.
  final mark = String.fromCharCode(0xFEFF);
  final marked =
      '$mark## Unreleased\n\n$top### Fixed\n\n- A fix [N1].\n\n'
      '## 1.0.0\n\n- Old [OLD].\n';
  check(
    'a byte order mark: the section is found',
    unreleasedProblems(marked),
    <String>[],
  );
  accepted('a byte order mark', marked, ['[N1]']);

  // A fragment's wrong header is named.
  final empty = _withOlder(unreleasedTemplate);
  for (final header in ['###Fixed', '#### Fixed']) {
    refused(
      'fragment header "$header"',
      empty,
      ['changelog.d/bad.md:1: "$header" is not a fragment section'],
      fragments: {'bad.md': '$header\n\n- A note [N1].\n'},
    );
  }
  refused(
    'a code block in a fragment',
    empty,
    [
      'changelog.d/bad.md:4: "```": a fragment holds only',
      'changelog.d/bad.md:5: "### Added": a fragment holds only',
      'changelog.d/bad.md:6: "```": a fragment holds only',
    ],
    fragments: {'bad.md': '### Fixed\n\n- A note [N1].\n```\n### Added\n```\n'},
  );
  refused(
    'a "* " bullet in a fragment',
    empty,
    ['changelog.d/bad.md:3: "* A note [N1].": a fragment holds only'],
    fragments: {'bad.md': '### Fixed\n\n* A note [N1].\n'},
  );
  accepted(
    'a fragment with a byte order mark and CRLF line endings',
    empty,
    ['[N2]', '[N1]'],
    fragments: {
      'ok.md':
          '$mark### Fixed\r\n\r\n- A fix [N1].\r\n'
          '- Security: a hole [N2].\r\n',
    },
  );

  // Where "## Unreleased" ends: at the header of the version the workspace
  // is at, and at no other line.
  String upTo(String header, String notes) =>
      '# Changelog\n\n## Unreleased\n\n$top### Fixed\n\n$notes$header\n\n'
      '- Old [OLD].\n';
  refused(
    'a section of a later version under "## Unreleased"',
    upTo(
      '## 1.27.7',
      '- A fix [N1].\n\n## 1.27.8\n\n### Security\n\n- A hole [N2].\n\n',
    ),
    [
      'CHANGELOG.md:15: "## 1.27.8" under "## Unreleased" is neither',
      'the header that ends the section, "## 1.27.7" (the version',
    ],
    current: '1.27.7',
  );
  refused(
    'a line of a note that reads as a version header',
    upTo(
      '## 1.27.7',
      '- A fix [N1].\n## 2.0.0 will drop it\n\n- Another [N2].\n\n',
    ),
    ['CHANGELOG.md:14: "## 2.0.0 will drop it" under "## Unreleased" is'],
    current: '1.27.7',
  );
  refused(
    'the header of an older version than the workspace is at',
    upTo('## 1.27.6', '- A fix [N1].\n\n'),
    ['CHANGELOG.md:15: "## 1.27.6" under "## Unreleased" is neither'],
    current: '1.27.7',
  );
  refused(
    'a version that only starts like the one the workspace is at',
    upTo('## 1.27.70', '- A fix [N1].\n\n'),
    ['CHANGELOG.md:15: "## 1.27.70" under "## Unreleased" is neither'],
    current: '1.27.7',
  );
  accepted(
    'the header of the current version, followed by text',
    upTo('## 1.0.0-beta.1 (first release)', '- A fix [N1].\n\n'),
    ['[N1]'],
    current: '1.0.0-beta.1',
  );
  accepted(
    'the header of the current version inside a code block',
    upTo(
      '## 1.27.7',
      '- A fix [N1]:\n  ```\n## 1.27.7\ntext [N2]\n  ```\n- After [N3].\n\n',
    ),
    ['[N1]', '[N2]', '[N3]'],
    current: '1.27.7',
  );

  // Code blocks as CommonMark reads them: backticks or tildes, closed only
  // by a fence of the same character, at least as long, with no text.
  String fixed(String notes) =>
      _withOlder('## Unreleased\n\n$top### Fixed\n\n$notes\n');
  for (final (name, block) in [
    (
      'a block fenced with tildes',
      '~~~\n- Security: inside [N2]\n## 3.0.0\n~~~',
    ),
    (
      'a block of four backticks holding a fence of three',
      '````md\n```\n- Security: in code [N2]\n```\n````',
    ),
    (
      'a closing fence followed by text',
      '```\n``` not a close\n- Security: in code [N2]\n```',
    ),
    (
      'a closing fence longer than the opening one',
      '~~~\n- Security: inside [N2]\n```\n~~~~~',
    ),
  ]) {
    final section = accepted(
      name,
      fixed('- Example [N1]:\n$block\n- After [N3].\n'),
      ['[N1]', '[N2]', '[N3]'],
    );
    check(
      '$name: the block stays whole under its note',
      section,
      '### Fixed\n\n- Example [N1]:\n$block\n- After [N3].\n\n',
    );
  }
  refused(
    'a block that only a shorter fence follows',
    fixed('- Example [N1]:\n````\n```\n'),
    ['CHANGELOG.md:14: "````": this code block is never closed.'],
  );
  accepted(
    '"## Unreleased" inside a code block above the section',
    '# Changelog\n\n````\n```\n## Unreleased\n````\n\n'
        '## Unreleased\n\n$top### Fixed\n\n- A fix [N1].\n\n'
        '## 1.0.0\n\n- Old [OLD].\n',
    ['[N1]'],
  );
  check(
    'a "- " line inside a block of tildes is no note',
    hasNotes('~~~\n- inside\n~~~\n'),
    false,
  );
  refused(
    'a block of tildes in a fragment',
    empty,
    [
      'changelog.d/bad.md:4: "~~~": a fragment holds only',
      'changelog.d/bad.md:5: "### Added": a fragment holds only',
      'changelog.d/bad.md:6: "```": a fragment holds only',
      'changelog.d/bad.md:7: "~~~": a fragment holds only',
    ],
    fragments: {
      'bad.md': '### Fixed\n\n- A note [N1].\n~~~\n### Added\n```\n~~~\n',
    },
  );

  // A "- Security: " note without text, and a stray carriage return.
  refused('a "- Security: " note without text', fixed('- Security: \n'), [
    'CHANGELOG.md:13: "- Security: ": the note has no text after',
  ]);
  refused(
    'a "- Security: " note without text in a fragment',
    empty,
    ['changelog.d/bad.md:3: "- Security: ": the note has no text after'],
    fragments: {'bad.md': '### Fixed\n\n- Security: \n'},
  );
  refused(
    'a carriage return inside a line',
    fixed('- A fix [N1].\r- Another [N2].\n'),
    [
      'CHANGELOG.md:13: "- A fix [N1].\\r- Another [N2]." holds a carriage '
          'return',
    ],
  );
  refused(
    'a carriage return inside a line of a code block',
    fixed('- A fix [N1]:\n  ```\ncode\rmore\n  ```\n'),
    ['CHANGELOG.md:15: "code\\rmore" holds a carriage return'],
  );
  refused(
    'a carriage return inside a line of a fragment',
    empty,
    [
      'changelog.d/bad.md:3: "- A fix [N1].\\r- Another [N2]." holds a '
          'carriage return',
    ],
    fragments: {'bad.md': '### Fixed\n\n- A fix [N1].\r- Another [N2].\n'},
  );
}

/// [validateReleaseInput] at [current], the version the changelogs of
/// these tests end with unless they say otherwise.
ReleaseInput _validate(
  String changelog, {
  Map<String, String> fragments = const {},
  String current = '1.0.0',
}) => validateReleaseInput(
  changelog,
  currentVersion: current,
  fragmentFiles: fragments,
);

/// [assembleRelease] of [version] (a patch unless a test says otherwise)
/// at [current].
String _assemble(
  String changelog,
  List<Fragment> fragments, {
  String current = '1.0.0',
  String version = '9.9.9',
}) => assembleRelease(
  changelog,
  fragments,
  currentVersion: current,
  version: version,
);

/// [releaseChangelog] at [current].
String _release(
  String changelog,
  String version, {
  List<Fragment> fragments = const [],
  String current = '1.0.0',
}) => releaseChangelog(
  changelog,
  version,
  currentVersion: current,
  fragments: fragments,
);

/// Generated input: each note carries a marker, and either every marker is
/// in the section once, in the order of the sections, or the input is
/// refused at exactly the lines generated as wrong.
void _propertyChecks(void Function(String, Object?, Object?) check) {
  final random = Random(438);
  final wrong = <String>[];
  var accepted = 0;
  var refused = 0;
  const runs = 400;
  final located = RegExp(r'^CHANGELOG\.md:(\d+): ');
  final marker = RegExp(r'\[M\d+\]');
  final shapes = {
    for (final shape in const [
      'backtick fence',
      'tilde fence',
      'fence of four backticks holding a shorter fence line',
      '"- Security: " note inside a fence',
      'fence at column 0 right under a note',
      'header of the current version',
      'header of the current version, followed by text',
      'header of another version outside a fence',
      'line of a note that reads as another version',
    ])
      shape: 0,
  };
  for (var run = 0; run < runs; run++) {
    final input = _GeneratedInput(random);
    for (final shape in input.shapes) {
      shapes[shape] = shapes[shape]! + 1;
    }
    void fail(String what) {
      if (wrong.length < 3) {
        wrong.add('run $run: $what\n${input.text}');
      }
    }

    try {
      final read = _validate(input.text, fragments: input.fragments);
      final lines = {
        for (final problem in read.problems)
          int.parse(located.firstMatch(problem)?[1] ?? '-1'),
      };
      String? error;
      String? released;
      try {
        released = _release(input.text, '9.9.9', fragments: read.fragments);
      } on StateError catch (e) {
        error = e.message;
      }
      if (input.wrongLines.isNotEmpty) {
        refused++;
        if ('${lines.toList()..sort()}' !=
            '${input.wrongLines.toList()..sort()}') {
          fail('refused at $lines, expected ${input.wrongLines}');
        } else if (error != read.problems.join('\n')) {
          fail('the release did not refuse with the same text: $error');
        }
        continue;
      }
      accepted++;
      if (read.problems.isNotEmpty) {
        fail('refused: ${read.problems}');
        continue;
      }
      final section = _assemble(read.changelog, read.fragments);
      final found = [for (final m in marker.allMatches(section)) m[0]!];
      // The same notes as a minor: only the order of the sections differs.
      final minor = _assemble(
        read.changelog,
        read.fragments,
        version: '9.10.0',
      );
      final foundMinor = [for (final m in marker.allMatches(minor)) m[0]!];
      if ('$found' != '${input.expected}') {
        fail('markers $found, expected ${input.expected}');
      } else if ('$foundMinor' != '${input.expectedMinor}') {
        fail(
          'as a minor: markers $foundMinor, expected ${input.expectedMinor}',
        );
      } else if (released == null) {
        // Only an opening paragraph, or nothing at all: no note to release.
        if (hasNotes(section)) {
          fail('the release refused: $error');
        }
      } else if (marker.allMatches(released).length != found.length ||
          _count(released, '[OLD]') != _count(input.text, '[OLD]')) {
        fail('the released file does not hold every note once');
      }
    } on Object catch (e) {
      fail('threw $e');
    }
  }
  check(
    'generated input ($runs): every note once in its section, as a patch '
        'and as a minor, or refused at the wrong lines',
    wrong.join('\n'),
    '',
  );
  check(
    'generated input: both outcomes are well represented '
    '($accepted accepted, $refused refused)',
    accepted >= 100 && refused >= 100,
    true,
  );
  for (final MapEntry(key: shape, value: count) in shapes.entries) {
    check('generated input: $shape, in $count of $runs', count >= 15, true);
  }
}

/// One changelog and its fragments from a small grammar: sub-headers known
/// and unknown, `- ` and `* ` bullets, wrapped lines, code blocks holding
/// `#`, `##` and `###` lines, either line ending, with or without an older
/// section.
final class _GeneratedInput {
  _GeneratedInput(Random random) {
    final lines = ['# Changelog', '', '## Unreleased', ''];
    var markers = 0;
    String marker() => '[M${markers++}]';
    final notes = {
      for (final s in ['Intro', 'Security', ...fragmentSections]) s: <String>[],
    };
    bool chance(int percent) => random.nextInt(100) < percent;
    void wrongLine(String line) {
      lines.add(line);
      wrongLines.add(lines.length);
    }

    void codeBlock(String indent, List<String> into) {
      // The fence, and fence lines that do not close it: shorter ones, the
      // other character, or one followed by text.
      final (fence, inner, shape) = switch (random.nextInt(4)) {
        0 => ('```', const ['~~~', '``` not a close'], 'backtick fence'),
        1 => ('~~~', const ['```', '~~~ not a close'], 'tilde fence'),
        2 => (
          '````',
          const ['```', '```dart'],
          'fence of four backticks holding a shorter fence line',
        ),
        _ => ('~~~~~', const ['~~~', '~~~~', '`````'], 'tilde fence'),
      };
      shapes.add(shape);
      lines.add('$indent$fence${chance(50) ? 'markdown' : ''}');
      for (var i = random.nextInt(4) + 1; i > 0; i--) {
        final m = marker();
        into.add(m);
        final kind = i == 1 && fence == '````' ? 8 : random.nextInt(10);
        lines.add(switch (kind) {
          0 => '### Added',
          1 => '## 1.0.0',
          2 => '# comment $m',
          3 => '- inner $m',
          4 => '* star $m',
          5 => '',
          6 => '$upgradeLabel $m',
          7 => '- Security: inner $m',
          8 => inner[random.nextInt(inner.length)],
          _ => '## 2.0.0',
        });
        if (kind == 7) {
          shapes.add('"- Security: " note inside a fence');
        }
        if (!lines.last.contains(m)) {
          lines.add('text $m');
        }
      }
      // A closing fence may be longer than the opening one.
      lines.add('$indent$fence${chance(20) ? fence[0] : ''}');
    }

    if (chance(50)) {
      final m = marker();
      notes['Intro']!.add(m);
      lines.add('An opening paragraph $m');
      if (chance(30)) {
        codeBlock('', notes['Intro']!);
      }
      lines.add('');
    }
    final sections = [
      if (chance(40)) ('### Security', 'Security'),
      ('### Added', 'Added'),
      ('### Changed', 'Changed'),
      (upgradeLabel, 'Upgrade notes'),
      ('### Fixed', 'Fixed'),
    ];
    final unknownAt = chance(15) ? random.nextInt(sections.length + 1) : -1;
    void unknownHeader() {
      wrongLine(
        const [
          '### Removed',
          '#### Fixed',
          '###Added',
          '## Notes',
          '# Top',
          '### fixed',
          '## 2.0.0',
          '## 1.0.1',
          '## 1.0.0-beta.1',
          '## 1.0.00',
        ][random.nextInt(10)],
      );
      if (lines.last.startsWith('## ') && lines.last != '## Notes') {
        shapes.add('header of another version outside a fence');
      }
      lines.addAll(['', '- Under it ${marker()}', '']);
    }

    for (final (i, (header, name)) in sections.indexed) {
      if (i == unknownAt) {
        unknownHeader();
      }
      lines.addAll([header, '']);
      var hasNote = false;
      for (var n = random.nextInt(4); n > 0; n--) {
        final m = marker();
        final moved =
            name != 'Security' && name != 'Upgrade notes' && chance(15);
        final into = notes[moved ? 'Security' : name]!..add(m);
        lines.add(moved ? '- Security: a note $m' : '- A note $m');
        hasNote = true;
        if (chance(12)) {
          shapes.add('fence at column 0 right under a note');
          codeBlock('', into);
        }
        if (chance(25)) {
          final w = marker();
          into.add(w);
          lines.add('  wrapped $w');
        }
        if (chance(15)) {
          final w = marker();
          into.add(w);
          lines.add('not indented, right under it $w');
        }
        if (chance(15)) {
          final w = marker();
          into.add(w);
          lines.add('  * nested $w');
        }
        if (chance(25)) {
          if (chance(50)) {
            lines.add('');
          }
          codeBlock('  ', into);
        }
        if (chance(50)) {
          lines.add('');
        }
      }
      if (chance(5)) {
        wrongLine('* A star bullet ${marker()}');
      }
      if (chance(5)) {
        lines.add('');
        wrongLine('Loose text ${marker()}');
      }
      if (chance(4)) {
        // A code block that belongs to no note: its first line is wrong.
        lines.add('');
        wrongLine('```');
        lines.addAll(['### Fixed', '- inside ${marker()}', '```']);
      }
      if (!hasNote && chance(4)) {
        wrongLine('  indented under no note ${marker()}');
      }
      if (chance(5)) {
        // Reads as the header of another version: what follows it in the
        // section is not judged.
        shapes.add('line of a note that reads as another version');
        wrongLine('## 2.0.0 will drop it ${marker()}');
        lines.add('- The rest of it ${marker()}');
      }
      lines.add('');
    }
    if (unknownAt == sections.length) {
      unknownHeader();
    }
    if (chance(70)) {
      // The header of the version the tests are at ends the section.
      final dated = chance(30);
      shapes.add(
        dated
            ? 'header of the current version, followed by text'
            : 'header of the current version',
      );
      lines.addAll([
        dated ? '## 1.0.0 (2026-01-01)' : '## 1.0.0',
        '',
        '- Old [OLD].',
      ]);
    }
    var all = '${lines.join('\n')}${chance(70) ? '\n' : ''}';
    if (chance(30)) {
      all = all.replaceAll('\n', '\r\n');
    }
    text = chance(15) ? '${String.fromCharCode(0xFEFF)}$all' : all;

    // Fragments, by name: their notes follow the changelog's own.
    for (var f = random.nextInt(3); f > 0; f--) {
      final buffer = StringBuffer();
      for (final name in fragmentSections) {
        if (!chance(50)) {
          continue;
        }
        buffer.write('### $name\n\n');
        for (var n = random.nextInt(2) + 1; n > 0; n--) {
          final m = marker();
          final moved = name != 'Upgrade notes' && chance(20);
          notes[moved ? 'Security' : name]!.add(m);
          buffer.write(moved ? '- Security: fragment $m\n' : '- Fragment $m\n');
        }
        buffer.write('\n');
      }
      if (buffer.isNotEmpty) {
        final file = '$buffer';
        fragments['f${3 - f}.md'] = chance(30)
            ? file.replaceAll('\n', '\r\n')
            : file;
      }
    }
    expected = [
      for (final name in [
        'Intro',
        'Security',
        'Fixed',
        'Added',
        'Changed',
        'Upgrade notes',
      ])
        ...notes[name]!,
    ];
    expectedMinor = [
      for (final name in [
        'Intro',
        'Security',
        'Added',
        'Changed',
        'Upgrade notes',
        'Fixed',
      ])
        ...notes[name]!,
    ];
  }

  /// The text of CHANGELOG.md.
  late final String text;

  /// The fragments, file name → text.
  final Map<String, String> fragments = {};

  /// The 1-based numbers of the lines that must be refused.
  final Set<int> wrongLines = {};

  /// The shapes this input holds, for the count over all inputs.
  final Set<String> shapes = {};

  /// The markers in the order the section of a patch must hold them.
  late final List<String> expected;

  /// The markers in the order the section of a minor or major release must
  /// hold them.
  late final List<String> expectedMinor;
}

/// A release that is refused leaves every file as it was (the release is
/// run on a small workspace of its own, in a temporary git repository).
void _releaseChecks(void Function(String, Object?, Object?) check) {
  // Runs a release of [version] after [prepare]; whether the tree stayed
  // as it was. The preview of that version refuses with the same lines,
  // unless the refusal is about what git has ([previewRefuses] false: a
  // change that is not committed, a fragment that is not tracked).
  void refusedUntouched(
    String name,
    void Function(Directory root) prepare,
    String naming, {
    bool commit = true,
    bool? previewRefuses,
    String version = '1.0.1',
  }) {
    final root = _workspace();
    try {
      prepare(root);
      if (commit) {
        _commit(root, 'A prepared workspace');
      }
      final before = _snapshot(root);
      final errors = StringBuffer();
      final code = release(
        root.path,
        version,
        summary: 'A patch',
        summaryId: 'Sebuah patch',
        out: StringBuffer(),
        err: errors,
      );
      check(
        'release, $name: refused, naming it',
        [code != 0, '$errors'.contains(naming) ? naming : '$errors'],
        [true, naming],
      );
      final shown = StringBuffer();
      final said = StringBuffer();
      final previewCode = preview(root.path, shown, said, version: version);
      if (previewRefuses ?? commit) {
        check(
          'release, $name: the preview of $version refuses with the same '
          'lines and prints no section',
          [
            previewCode,
            '$shown',
            'Fix these before the release:\n'
                '${'$said'.trimRight().split('\n').map((l) => '- $l\n').join()}'
                'No file was changed.\n',
          ],
          [1, '', '$errors'],
        );
      } else {
        check(
          'release, $name: the preview is not refused for what git has',
          [previewCode, '$said'],
          [0, ''],
        );
      }
      check('release, $name: no file changed', _snapshot(root) == before, true);
    } on Object catch (e) {
      check('release, $name: refused', 'threw $e', 'an exit code');
    } finally {
      _delete(root);
    }
  }

  File file(Directory root, String path) => File('${root.path}/$path');
  refusedUntouched(
    'a fragment git does not track',
    (root) => file(
      root,
      'changelog.d/c-untracked.md',
    ).writeAsStringSync('### Fixed\n\n- Not committed [R9].\n'),
    'changelog.d/c-untracked.md is not tracked by git',
    commit: false,
  );
  refusedUntouched(
    'a fragment with a change that is not committed',
    (root) => file(
      root,
      'changelog.d/a-fix.md',
    ).writeAsStringSync('### Fixed\n\n- Fragment fix [R2], edited.\n'),
    '"git rm" would refuse the fragments',
    commit: false,
  );
  // A release runs only on a tree without uncommitted changes: its commit
  // holds what the tool wrote and nothing else.
  refusedUntouched(
    'a tracked file with a change that is not committed',
    (root) => file(
      root,
      'packages/extra/example/main.dart',
    ).writeAsStringSync('void main() {} // edited\n'),
    'commit or stash these first.\n M packages/extra/example/main.dart\n',
    commit: false,
  );
  refusedUntouched(
    'notes in CHANGELOG.md that are not committed',
    (root) => file(root, 'CHANGELOG.md').writeAsStringSync(
      file(root, 'CHANGELOG.md').readAsStringSync().replaceFirst(
        '- By hand [R1].\n',
        '- By hand [R1].\n- Another by hand [R8].\n',
      ),
    ),
    'commit or stash these first.\n M CHANGELOG.md\n',
    commit: false,
  );
  refusedUntouched(
    'a change that is staged',
    (root) {
      file(root, 'notes.txt').writeAsStringSync('Staged.\n');
      _git(root, ['add', 'notes.txt']);
    },
    'commit or stash these first.\nA  notes.txt\n',
    commit: false,
  );
  refusedUntouched(
    'a package changelog without its header',
    (root) => file(
      root,
      'packages/extra/CHANGELOG.md',
    ).writeAsStringSync('Notes without a header.\n'),
    'packages/extra/CHANGELOG.md has no "# Changelog" header',
  );
  refusedUntouched(
    'a missing release page',
    (root) => file(root, 'docs/guide/id/releases.md').deleteSync(),
    'docs/guide/id/releases.md is missing.',
  );
  refusedUntouched(
    'a release page without its table',
    (root) =>
        file(root, 'docs/guide/releases.md').writeAsStringSync('# Releases\n'),
    'docs/guide/releases.md has no release table',
  );
  refusedUntouched(
    'a release translation with a different structure',
    (root) => file(
      root,
      'docs/guide/id/releases.md',
    ).writeAsStringSync('## Extra heading\n', mode: FileMode.append),
    'headings or code blocks differ from releases.md',
  );
  // Stamping the new row refreshes every section: a section whose English
  // changed without its translation must stop the release, not be
  // certified by it.
  refusedUntouched(
    'a release translation behind its English page',
    (root) => file(root, 'docs/guide/releases.md').writeAsStringSync(
      '# Releases, revised\n\n| Version | Summary |\n'
      '| --- | --- |\n| `1.0.0` | First |\n',
    ),
    'docs/guide/id/releases.md is not current (stale translation of the '
        'opening',
  );
  refusedUntouched(
    'a bug report template without the version',
    (root) => file(
      root,
      '.github/ISSUE_TEMPLATE/bug_report.yml',
    ).writeAsStringSync('placeholder: none\n'),
    '.github/ISSUE_TEMPLATE/bug_report.yml does not contain',
  );
  refusedUntouched(
    'a pubspec at another version',
    (root) => file(
      root,
      'packages/extra/pubspec.yaml',
    ).writeAsStringSync('name: extra\nversion: 0.9.0\n'),
    'packages/extra/pubspec.yaml has no "version: 1.0.0" line.',
  );
  refusedUntouched(
    'a missing package changelog',
    (root) => file(root, 'packages/daravel/CHANGELOG.md').deleteSync(),
    'packages/daravel/CHANGELOG.md is missing.',
  );
  const star = '# Changelog\n\n$unreleasedTemplate* A star [R1].\n';
  refusedUntouched(
    'input the check refuses',
    (root) => file(root, 'CHANGELOG.md').writeAsStringSync(star),
    _validate(star).problems.firstOrNull ?? 'a problem',
  );

  // Breaking changes ship in a minor release, never in a patch (#857): a
  // patch, or a pre-release of one, is refused while a fragment or a note
  // by hand under `## Unreleased` holds a `- Breaking: ` note, naming each
  // such line. A minor takes them.
  const breaking =
      '### Changed\n\n- `Old` behaves anew [R5].\n\n'
      '### Upgrade notes\n\n- Breaking: `old()` is removed; use `fresh()` '
      '[R6].\n- Breaking: `Gone` is removed [R7].\n';
  const byHandNote = '- Breaking: `Older` is removed [R10].';
  String withByHand(String changelog) => changelog.replaceFirst(
    '$upgradeLabel\n\n',
    '$upgradeLabel\n\n$byHandNote\n\n',
  );
  String refusal(
    String where,
    String note,
    String version,
    String minor,
    String what,
  ) =>
      '$where: "$note" is a breaking change, and $version is a patch '
      'release: breaking changes ship only in a minor release ($minor) with '
      'their "- Breaking:" upgrade note, never in a patch. Release $minor '
      'instead, or keep this $what out of the patch.';
  for (final version in ['1.0.1', '1.0.1-rc.1']) {
    refusedUntouched(
      'a breaking note of a fragment in a patch ($version)',
      (root) =>
          file(root, 'changelog.d/c-break.md').writeAsStringSync(breaking),
      refusal(
        'changelog.d/c-break.md:7',
        '- Breaking: `old()` is removed; use `fresh()` [R6].',
        version,
        '1.1.0',
        'fragment',
      ),
      version: version,
    );
    refusedUntouched(
      'a breaking note by hand in a patch ($version)',
      (root) => file(root, 'CHANGELOG.md').writeAsStringSync(
        withByHand(file(root, 'CHANGELOG.md').readAsStringSync()),
      ),
      refusal('CHANGELOG.md:11', byHandNote, version, '1.1.0', 'note'),
      version: version,
    );
  }
  refusedUntouched(
    'a breaking note in a patch, its second line named too',
    (root) => file(root, 'changelog.d/c-break.md').writeAsStringSync(breaking),
    refusal(
      'changelog.d/c-break.md:8',
      '- Breaking: `Gone` is removed [R7].',
      '1.0.1',
      '1.1.0',
      'fragment',
    ),
  );
  final both = _validate(
    withByHand(_withOlder(unreleasedTemplate)),
    fragments: {
      'a-fix.md': '### Fixed\n\n- Not breaking: a fix [R2].\n',
      'c-break.md': breaking,
      'd-break.md': '### Upgrade notes\r\n\r\n- Breaking: `X` [R8].\r\n',
    },
  );
  check(
    'a patch with breaking notes: valid input, one problem per line',
    [both.problems, breakingNoteProblems('1.0.1', both)],
    [
      <String>[],
      [
        refusal('CHANGELOG.md:11', byHandNote, '1.0.1', '1.1.0', 'note'),
        refusal(
          'changelog.d/c-break.md:7',
          '- Breaking: `old()` is removed; use `fresh()` [R6].',
          '1.0.1',
          '1.1.0',
          'fragment',
        ),
        refusal(
          'changelog.d/c-break.md:8',
          '- Breaking: `Gone` is removed [R7].',
          '1.0.1',
          '1.1.0',
          'fragment',
        ),
        refusal(
          'changelog.d/d-break.md:3',
          '- Breaking: `X` [R8].',
          '1.0.1',
          '1.1.0',
          'fragment',
        ),
      ],
    ],
  );
  check(
    'a minor or major release with breaking notes has no such problem',
    [
      breakingNoteProblems('1.1.0', both),
      breakingNoteProblems('1.1.0-rc.1', both),
      breakingNoteProblems('2.0.0', both),
    ],
    [<String>[], <String>[], <String>[]],
  );
  check(
    'a patch after a pre-release of a minor suggests that minor',
    breakingNoteProblems(
      '1.28.1',
      _validate(
        _withOlder(unreleasedTemplate),
        fragments: {'c-break.md': breaking},
        current: '1.28.0-rc.1',
      ),
    ).first,
    refusal(
      'changelog.d/c-break.md:7',
      '- Breaking: `old()` is removed; use `fresh()` [R6].',
      '1.28.1',
      '1.28.0',
      'fragment',
    ),
  );
  final minorRoot = _workspace(replace: {'changelog.d/c-break.md': breaking});
  try {
    File('${minorRoot.path}/CHANGELOG.md').writeAsStringSync(
      withByHand(File('${minorRoot.path}/CHANGELOG.md').readAsStringSync()),
    );
    _commit(minorRoot, 'A breaking note by hand');
    final errors = StringBuffer();
    final code = release(
      minorRoot.path,
      '1.1.0',
      summary: 'A minor',
      summaryId: 'Sebuah minor',
      out: StringBuffer(),
      err: errors,
    );
    final written = File('${minorRoot.path}/CHANGELOG.md').readAsStringSync();
    check(
      'release: a minor release takes breaking notes',
      [
        '$code $errors',
        written.contains('- Breaking: `Gone` is removed [R7].\n'),
        written.contains('$byHandNote\n'),
      ],
      ['0 ', true, true],
    );
  } on Object catch (e) {
    check('release: a minor release takes breaking notes', 'threw $e', '0');
  } finally {
    _delete(minorRoot);
  }

  // No note at all: nothing to release, and nothing to preview. A list in
  // the opening paragraphs is no note.
  const noNotes =
      'CHANGELOG.md has no notes under "## Unreleased" and changelog.d/ no '
      'fragment; write them first.';
  for (final (name, unreleased) in [
    ('no note at all', unreleasedTemplate),
    (
      'an opening with a list and no note',
      '## Unreleased\n\nA release:\n\n- point one\n- point two\n\n'
          '### Added\n\n### Changed\n\n$upgradeLabel\n\n### Fixed\n\n',
    ),
  ]) {
    refusedUntouched(name, (root) {
      file(root, 'changelog.d/a-fix.md').deleteSync();
      file(root, 'changelog.d/b-new.md').deleteSync();
      file(
        root,
        'CHANGELOG.md',
      ).writeAsStringSync('# Changelog\n\n$unreleased## 1.0.0\n\n- First.\n');
    }, noNotes);
  }

  // A release goes forward, to a version of Semantic Versioning.
  for (final (name, version, naming) in [
    (
      'the version the workspace is at',
      '1.0.0',
      'The workspace is already at 1.0.0.',
    ),
    (
      'a version before the one the workspace is at',
      '0.9.9',
      '0.9.9 does not come after 1.0.0, the version the workspace is at',
    ),
    (
      'a pre-release of the version the workspace is at',
      '1.0.0-rc.1',
      '1.0.0-rc.1 does not come after 1.0.0, the version the workspace is',
    ),
    ('a version with a leading zero', '1.0.01', '"1.0.01" is $notAVersion.'),
    ('a version with build metadata', '1.0.1+1', '"1.0.1+1" is $notAVersion.'),
  ]) {
    refusedUntouched(
      name,
      (_) {},
      naming,
      commit: false,
      previewRefuses: true,
      version: version,
    );
  }

  // A package changelog the release could not write exactly.
  for (final (name, text, naming) in [
    (
      'whose "Not on pub.dev yet:" sentence is wrapped',
      '# Changelog\n\n## Unreleased\n\nNot on pub.dev yet: first published\n'
          'with the next release.\n\n- First [P1].\n\n## 1.0.0\n\n- First.\n',
      'packages/extra/CHANGELOG.md:6: "with the next release." goes on with',
    ),
    (
      'with that line as all its unreleased content',
      '# Changelog\n\n## Unreleased\n\nNot on pub.dev yet: later.\n\n'
          '## 1.0.0\n\n- First.\n',
      'packages/extra/CHANGELOG.md:3: "## Unreleased" has no "- " note '
          'besides the "Not on pub.dev yet:" line',
    ),
    (
      'with "### Unreleased"',
      '# Changelog\n\n### Unreleased\n\n- First [P1].\n\n'
          '## 1.0.0\n\n- First.\n',
      'packages/extra/CHANGELOG.md:3: "### Unreleased" reads as the header',
    ),
    (
      'with CRLF line endings',
      '# Changelog\r\n\r\n## 1.0.0\r\n\r\n- First.\r\n',
      'packages/extra/CHANGELOG.md:1: the file has a carriage return (CRLF '
          'line endings',
    ),
  ]) {
    refusedUntouched(
      'a package changelog $name',
      (root) =>
          file(root, 'packages/extra/CHANGELOG.md').writeAsStringSync(text),
      naming,
    );
  }

  // And one that goes through, from the first check to the last file. A
  // file git does not track is no change to a tracked one.
  final root = _workspace();
  try {
    file(root, 'untracked.txt').writeAsStringSync('Not a fragment.\n');
    final errors = StringBuffer();
    final code = release(
      root.path,
      '1.0.1',
      summary: 'A patch',
      summaryId: 'Sebuah patch',
      out: StringBuffer(),
      err: errors,
    );
    check('release: a valid workspace is released', '$code $errors', '0 ');
    String read(String path) {
      final f = file(root, path);
      return f.existsSync() ? f.readAsStringSync() : '(missing)';
    }

    check(
      'release: the notes, once each, under the version',
      read('CHANGELOG.md'),
      '# Changelog\n\n$unreleasedTemplate'
          '## 1.0.1\n\n'
          '### Security\n\n- A hole [R3].\n\n'
          '### Fixed\n\n- By hand [R1].\n- Fragment fix [R2].\n\n'
          '### Changed\n\n$upgradeLabel\n\n- New name [R4].\n\n'
          '## 1.0.0\n\n- First.\n',
    );
    check(
      'release: versions, constraints and the release tables',
      [
        read('packages/daravel/lib/src/foundation/version.dart')
            .contains("'1.0.1'"),
        read('packages/daravel/pubspec.yaml').contains('version: 1.0.1'),
        read('packages/extra/pubspec.yaml').contains('daravel: ^1.0.1'),
        read('apps/demo/pubspec.yaml').contains('version: 1.0.1'),
        read('.github/ISSUE_TEMPLATE/bug_report.yml').contains('1.0.1'),
        read('packages/daravel/CHANGELOG.md').contains('## 1.0.1\n'),
        read('packages/extra/CHANGELOG.md').contains('## 1.0.1\n'),
        read('docs/guide/releases.md').contains('| `1.0.1` | A patch |\n'),
        read('docs/guide/id/releases.md')
            .contains('| `1.0.1` | Sebuah patch |\n'),
      ],
      [true, true, true, true, true, true, true, true, true],
    );
    final translated = read('docs/guide/id/releases.md');
    check(
      'release: the Indonesian page is stamped for the new table',
      translated,
      stampedTranslation(
        'releases.md',
        read('docs/guide/releases.md'),
        translated,
      ),
    );
    final status = _git(root, ['status', '--porcelain', '--', 'changelog.d']);
    check(
      'release: the fragments are removed with git rm',
      status.replaceAll('\r', ''),
      'D  changelog.d/a-fix.md\nD  changelog.d/b-new.md\n',
    );
    final before = _snapshot(root);
    final again = release(
      root.path,
      '1.0.1',
      summary: 'A patch',
      summaryId: 'Sebuah patch',
      out: StringBuffer(),
      err: StringBuffer(),
    );
    check(
      'release: a second run is refused and changes nothing',
      [again != 0, _snapshot(root) == before],
      [true, true],
    );
  } on Object catch (e) {
    check('release: a valid workspace is released', 'threw $e', 'released');
  } finally {
    _delete(root);
  }
}

/// The three entry points refuse the same input with the same text: the
/// preview, the check and the release, each run on a workspace whose
/// committed CHANGELOG.md holds a header of another version under
/// `## Unreleased`.
Future<void> _entryPointChecks(
  void Function(String, Object?, Object?) check,
) async {
  const top =
      '# Changelog\n\n## Unreleased\n\n### Added\n\n### Changed\n\n'
      '$upgradeLabel\n\n### Fixed\n\n';
  for (final (name, replace, naming) in [
    (
      'a section of a later version under "## Unreleased"',
      {
        'CHANGELOG.md':
            '$top- By hand [R1].\n\n## 1.0.1\n\n### Security\n\n'
            '- A hole [R5].\n\n## 1.0.0\n\n- First.\n',
      },
      'CHANGELOG.md:15: "## 1.0.1" under "## Unreleased" is neither',
    ),
    (
      'a line of a note that reads as a version header',
      {
        'CHANGELOG.md':
            '$top- By hand [R1].\n## 2.0.0 will drop it\n\n- Another [R5].\n\n'
            '## 1.0.0\n\n- First.\n',
      },
      'CHANGELOG.md:14: "## 2.0.0 will drop it" under "## Unreleased" is',
    ),
    // Notes that would hide: lost, empty, or left out of "### Security".
    (
      'a fragment in a directory under changelog.d/',
      {'changelog.d/later/c-lost.md': '### Fixed\n\n- A lost note [R9].\n'},
      'changelog.d/later/c-lost.md: a fragment is a file of changelog.d/ '
          'itself',
    ),
    (
      'a note without text in a fragment',
      {'changelog.d/c-empty.md': '### Fixed\n\n- A note [R9].\n- \n'},
      'changelog.d/c-empty.md:4: "- ": the note is empty.',
    ),
    (
      'a security note with a misspelt prefix in a fragment',
      {'changelog.d/c-hole.md': '### Fixed\n\n- security: a hole [R9].\n'},
      'changelog.d/c-hole.md:3: "- security: a hole [R9].": a security '
          'note starts with exactly "- Security: "',
    ),
    (
      'a security note with emphasis by hand',
      {
        'CHANGELOG.md':
            '$top- **Security:** a hole [R9].\n\n## 1.0.0\n\n- First.\n',
      },
      'CHANGELOG.md:13: "- **Security:** a hole [R9].": a security note '
          'starts with exactly "- Security: "',
    ),
    (
      'a "- Security: " note among the upgrade notes of a fragment',
      {
        'changelog.d/c-hole.md':
            '### Upgrade notes\n\n- Security: a hole [R9].\n',
      },
      'changelog.d/c-hole.md:3: "- Security: a hole [R9].": a '
          '"- Security: " note among the upgrade notes would stay there.',
    ),
  ]) {
    final root = _workspace(replace: replace);
    try {
      final problems = _validate(
        File('${root.path}/CHANGELOG.md').readAsStringSync(),
        fragments: readFragmentFiles(Directory('${root.path}/changelog.d')),
      ).problems;
      final text = problems.map((p) => '$p\n').join();
      final before = _snapshot(root);
      final previewErrors = StringBuffer();
      final previewCode = preview(root.path, StringBuffer(), previewErrors);
      final checkErrors = StringBuffer();
      final checkCode = await checkChangelog(
        root.path,
        'HEAD',
        StringBuffer(),
        checkErrors,
      );
      final releaseErrors = StringBuffer();
      final releaseCode = release(
        root.path,
        '1.0.1',
        summary: 'A patch',
        summaryId: 'Sebuah patch',
        out: StringBuffer(),
        err: releaseErrors,
      );
      check(
        'entry points, $name: the input is refused, naming the line',
        [problems.length, text.contains(naming) ? naming : text],
        [1, naming],
      );
      check(
        'entry points, $name: the preview refuses with that text',
        '$previewCode $previewErrors',
        '1 $text',
      );
      check(
        'entry points, $name: the check refuses with that text',
        '$checkCode $checkErrors',
        '1 $text',
      );
      check(
        'entry points, $name: the release refuses with that text',
        '$releaseCode $releaseErrors',
        '1 Fix these before the release:\n'
            '${problems.map((p) => '- $p\n').join()}'
            'No file was changed.\n',
      );
      check(
        'entry points, $name: no file changed',
        _snapshot(root) == before,
        true,
      );
    } on Object catch (e) {
      check('entry points, $name: refused', 'threw $e', 'three refusals');
    } finally {
      _delete(root);
    }
  }
}

/// Commits everything under [root] as [message].
void _commit(Directory root, String message) {
  _git(root, ['add', '-A']);
  _git(root, [
    '-c',
    'user.name=Self-test',
    '-c',
    'user.email=selftest@example.com',
    '-c',
    'commit.gpgsign=false',
    'commit',
    '-q',
    '-m',
    message,
  ]);
}

/// A workspace of two packages and an application at 1.0.0, with a note
/// by hand and two fragments, committed in a git repository of its own;
/// [replace] gives other texts for some of its files.
Directory _workspace({Map<String, String> replace = const {}}) {
  final root = Directory.systemTemp.createTempSync('daravel_release_');
  const files = {
    'pubspec.yaml':
        'name: workspace\nworkspace:\n  - packages/daravel\n'
        '  - packages/extra\n  - apps/demo\n',
    'packages/daravel/pubspec.yaml': 'name: daravel\nversion: 1.0.0\n',
    'packages/daravel/lib/src/foundation/version.dart':
        "const String daravelVersion = '1.0.0';\n",
    'packages/daravel/CHANGELOG.md': '# Changelog\n\n## 1.0.0\n\n- First.\n',
    'packages/daravel/example/main.dart': 'void main() {}\n',
    'packages/extra/pubspec.yaml':
        'name: extra\nversion: 1.0.0\ndependencies:\n  daravel: ^1.0.0\n',
    'packages/extra/CHANGELOG.md': '# Changelog\n\n## 1.0.0\n\n- First.\n',
    'packages/extra/example/main.dart': 'void main() {}\n',
    'apps/demo/pubspec.yaml':
        'name: demo\nversion: 1.0.0\npublish_to: none\n'
        'dependencies:\n  daravel: ^1.0.0\n',
    '.github/ISSUE_TEMPLATE/bug_report.yml': '      placeholder: 1.0.0\n',
    '.github/workflows/publish.yml':
        'jobs:\n  publish:\n    steps:\n'
        '      - run: dart pub publish --force\n'
        '        working-directory: packages/daravel\n'
        '      - run: dart pub publish --force\n'
        '        working-directory: packages/extra\n',
    'CHANGELOG.md':
        '# Changelog\n\n## Unreleased\n\n### Added\n\n### Changed\n\n'
        '$upgradeLabel\n\n### Fixed\n\n- By hand [R1].\n\n'
        '## 1.0.0\n\n- First.\n',
    'changelog.d/a-fix.md': '### Fixed\n\n- Fragment fix [R2].\n',
    'changelog.d/b-new.md':
        '### Added\n\n- Security: a hole [R3].\n\n'
        '### Upgrade notes\n\n- New name [R4].\n',
    'docs/guide/releases.md':
        '# Releases\n\n| Version | Summary |\n| --- | --- |\n'
        '| `1.0.0` | First |\n',
    'docs/guide/id/releases.md':
        '<!-- source: releases.md -->\n<!-- sha256:000000000000 -->\n# Rilis\n\n'
        '| Versi | Ringkasan |\n| --- | --- |\n| `1.0.0` | Pertama |\n',
  };
  for (final MapEntry(key: path, value: text) in {
    ...files,
    ...replace,
  }.entries) {
    File('${root.path}/$path')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text);
  }
  // A current translation, as the release requires: stamped from the
  // English page unless a test supplies its own.
  final english = File('${root.path}/docs/guide/releases.md');
  final translation = File('${root.path}/docs/guide/id/releases.md');
  if (!replace.containsKey('docs/guide/id/releases.md') &&
      english.existsSync() &&
      translation.existsSync()) {
    translation.writeAsStringSync(
      stampedTranslation(
        'releases.md',
        english.readAsStringSync(),
        translation.readAsStringSync(),
      ),
    );
  }
  _git(root, ['init', '-q']);
  _git(root, ['config', 'core.autocrlf', 'false']);
  _commit(root, 'A workspace at 1.0.0');
  return root;
}

String _git(Directory root, List<String> args) {
  final result = Process.runSync(
    'git',
    args,
    workingDirectory: root.path,
    stdoutEncoding: gitText,
    stderrEncoding: gitMessage,
  );
  if (result.exitCode != 0) {
    throw StateError('git ${args.join(' ')} failed: ${result.stderr}');
  }
  return result.stdout as String;
}

/// Every file under [root] with its text, and what git says of the tree.
String _snapshot(Directory root) {
  final files = [
    for (final entity in root.listSync(recursive: true))
      if (entity is File &&
          !entity.path.replaceAll(r'\', '/').contains('/.git/'))
        entity,
  ]..sort((a, b) => a.path.compareTo(b.path));
  return [
    for (final file in files) '${file.path}\n${file.readAsStringSync()}',
    _git(root, ['status', '--porcelain']),
  ].join('\n--\n');
}

/// Removes [root]; git's object files are read-only on Windows.
void _delete(Directory root) {
  try {
    if (Platform.isWindows) {
      Process.runSync('attrib', ['-R', '${root.path}\\*', '/S', '/D']);
    }
    root.deleteSync(recursive: true);
  } on FileSystemException {
    // A leftover temporary directory fails no check.
  }
}
