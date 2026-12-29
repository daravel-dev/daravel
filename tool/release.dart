import 'dart:io';

import 'changelog.dart';
import 'docs/i18n.dart';
import 'publish_checks.dart';

/// Prepares a release: one version for every package of the workspace
/// (Blueprint #12, part B).
///
/// ```bash
/// dart run tool/release.dart 1.9.0 \
///   --summary="Mail and notifications, DB_URL, ..." \
///   --summary-id="Mail dan notifikasi, DB_URL, ..."
/// ```
///
/// It sets the version of every workspace pubspec and their constraints on
/// each other, `daravelVersion`, the bug report template, turns
/// `## Unreleased` of CHANGELOG.md into `## <version>`, does the same in
/// each package's CHANGELOG.md or else adds the version there (unless it
/// already has an entry), and adds
/// the summary to the release table of the guide in both languages. The
/// release notes themselves are written by hand under `## Unreleased`, or
/// one fragment per pull request in `changelog.d/` (assembled into the
/// version and removed with `git rm`), before; the tool refuses to run
/// without them. The version's notes start with the opening paragraphs
/// (text above the first sub-header of `## Unreleased`, written by hand;
/// `--summary` is only the release table's line), then `### Security`
/// (notes that start with `Security: `). The other sections follow in the
/// order of the kind of release (`releaseSections` in tool/changelog.dart):
/// a patch (`1.27.9`) has `### Fixed`, `### Added`, `### Changed`, as
/// 1.27.5 to 1.27.8; a minor or major release (`1.28.0`) has `### Added`,
/// `### Changed`, `### Fixed`, as 1.24.0 to 1.27.0. Sub-headers left empty
/// are dropped, and a fresh empty `## Unreleased` (tool/changelog.dart)
/// goes back on top.
///
/// The version is one of Semantic Versioning (`1.28.0`, `1.28.0-rc.1`; no
/// leading zeros, no `+build`) and comes after the version the workspace
/// is at. A pre-release takes every note and fragment there is, like any
/// release: `1.28.0` after `1.28.0-rc.1` has only what was written since.
/// Breaking changes ship only in a minor release, with a `- Breaking:`
/// upgrade note: a patch (or a pre-release of one) is refused while a
/// fragment or a note by hand under `## Unreleased` holds such a note,
/// each named by file and line.
///
/// A package that was not on pub.dev yet says so under `## Unreleased` of
/// its own CHANGELOG.md (a line that starts with `Not on pub.dev yet:`);
/// the release that turns that section into the version removes the line
/// (`releasePackageChangelog`).
///
/// Everything is checked before the first file is written ([planRelease]):
/// a release that is refused leaves the tree as it was. An option the tool
/// does not know is refused as well (exit code 64): there is no dry run
/// but `dart run tool/changelog.dart --preview <version>`, which refuses
/// what this would refuse and prints the notes.
///
/// Afterwards: review `git diff`, commit `Release <version>`, push, wait for
/// CI, then `git tag -a v<version>` and push the tag (publish.yml).
void main(List<String> args) {
  exitCode = releaseCommand(args);
}

const String _releaseUsage =
    'Usage: dart run tool/release.dart <version> '
    '--summary="..." --summary-id="..."';

/// `dart run tool/release.dart` with [args], in the workspace under [root]
/// (the current directory by default); the exit code. 64 for arguments it
/// cannot take: an option other than `--summary=` and `--summary-id=`
/// (nothing is ignored: `--dry-run` would otherwise release), no version
/// or more than one, a version that is not one, a summary missing.
int releaseCommand(
  List<String> args, {
  String? root,
  StringSink? out,
  StringSink? err,
}) {
  final errors = err ?? stderr;
  String? option(String name) => args
      .where((a) => a.startsWith('--$name='))
      .map((a) => a.substring(name.length + 3))
      .firstOrNull;
  final unknown = [
    for (final a in args)
      if (a.startsWith('--') &&
          !a.startsWith('--summary=') &&
          !a.startsWith('--summary-id='))
        a,
  ];
  if (unknown.isNotEmpty) {
    errors.writeln(
      'Unknown option ${unknown.join(', ')}: nothing was done.\n'
      '$_releaseUsage',
    );
    return 64;
  }
  final versions = args.where((a) => !a.startsWith('--')).toList();
  if (versions.length != 1 || !releaseVersion.hasMatch(versions.single)) {
    errors.writeln(
      '${versions.length == 1 ? '"${versions.single}" is $notAVersion.\n' : ''}'
      '$_releaseUsage',
    );
    return 64;
  }
  final summary = option('summary');
  final summaryId = option('summary-id');
  if (summary == null || summaryId == null) {
    errors.writeln(
      'Give --summary and --summary-id: one line for the release table of '
      'docs/guide/releases.md and docs/guide/id/releases.md.',
    );
    return 64;
  }
  return release(
    root ?? Directory.current.path,
    versions.single,
    summary: summary,
    summaryId: summaryId,
    out: out,
    err: err,
  );
}

const String _bugReport = '.github/ISSUE_TEMPLATE/bug_report.yml';
const String _releases = 'docs/guide/releases.md';
const String _releasesId = 'docs/guide/id/releases.md';

/// What a release of the workspace under a root directory would do,
/// worked out without writing anything ([planRelease]).
final class ReleasePlan {
  /// A plan from [current] with [writes] and [fragments], or [problems].
  const ReleasePlan({
    required this.current,
    required this.version,
    required this.members,
    required this.writes,
    required this.notes,
    required this.fragments,
    required this.firstReleases,
    required this.problems,
  });

  /// The version the workspace is at (null when it could not be read).
  final String? current;

  /// The version the plan releases (null when it could not be decided).
  final String? version;

  /// The workspace members, as the root pubspec lists them.
  final List<String> members;

  /// The files to write, path (from the root) → new text.
  final Map<String, String> writes;

  /// The notes of [version] as CHANGELOG.md gets them under
  /// `## <version>` (null when they were refused): what `--preview` prints.
  final String? notes;

  /// The fragments to remove with `git rm`, paths from the root.
  final List<String> fragments;

  /// The package changelogs (paths from the root) whose `## Unreleased`
  /// becomes the version and loses its [notOnPubDevYet] line: the packages
  /// this release publishes for the first time.
  final List<String> firstReleases;

  /// Why the release cannot run. Nothing is written unless it is empty.
  final List<String> problems;
}

/// Checks everything a release of [version] under [root] relies on and
/// works out every file it writes, without changing a file:
///
/// - [version] is a version (`releaseVersion`): its kind, patch or not,
///   decides the order of the notes;
/// - `daravelVersion` is declared, is a version too, and [version] comes
///   after it (`compareReleaseVersions`): a release goes forward;
/// - no tracked file has a change that is not committed: the release
///   commit contains only what the tool writes;
/// - CHANGELOG.md and the fragments pass `validateReleaseInput` and hold a
///   note;
/// - a patch release ([version] `x.y.z` with `z > 0`, or a pre-release of
///   one) has no `- Breaking: ` note, in a fragment or by hand
///   (`breakingNoteProblems`): breaking changes ship in a minor release;
/// - every fragment is tracked by git and `git rm` would take it (no
///   uncommitted change);
/// - every workspace pubspec is there with its `name:` and the current
///   `version:` line; the bug report template has its placeholder;
/// - every package's CHANGELOG.md is there and `releasePackageChangelog`
///   can do exactly what it is asked: `## Unreleased` becomes the version
///   without its [notOnPubDevYet] line ([ReleasePlan.firstReleases]), the
///   version is there already, or the entry goes under `# Changelog`;
/// - both release pages of the guide are there with a row in their table.
ReleasePlan planRelease(
  String root,
  String version, {
  required String summary,
  required String summaryId,
}) => _plan(
  root,
  version,
  summary: summary,
  summaryId: summaryId,
  committed: true,
);

/// [planRelease]; without [version], of the next minor release after the
/// version the workspace is at. Without [committed] the two checks of what
/// git has are left out (a change that is not committed, a fragment git
/// does not track or would not remove): a preview shows the notes of a
/// fragment while it is being written.
ReleasePlan _plan(
  String root,
  String? version, {
  required String summary,
  required String summaryId,
  required bool committed,
}) {
  final problems = <String>[];
  final writes = <String, String>{};
  final firstReleases = <String>[];
  String? read(String path) {
    final file = File('$root/$path');
    if (!file.existsSync()) {
      problems.add('$path is missing.');
      return null;
    }
    return file.readAsStringSync();
  }

  ReleasePlan plan({
    String? current,
    String? target,
    String? notes,
    List<String> members = const [],
    List<String> fragments = const [],
  }) => ReleasePlan(
    current: current,
    version: target,
    members: members,
    writes: writes,
    notes: notes,
    fragments: fragments,
    firstReleases: firstReleases,
    problems: problems,
  );

  if (version != null && !releaseVersion.hasMatch(version)) {
    problems.add('"$version" is $notAVersion.');
    return plan();
  }
  final versionSource = read(versionFile);
  final current = versionSource == null
      ? null
      : daravelVersionIn(versionSource);
  if (current == null) {
    if (versionSource != null) {
      problems.add('$versionFile does not declare daravelVersion.');
    }
    return plan();
  }
  if (!releaseVersion.hasMatch(current)) {
    problems.add(
      '$versionFile declares daravelVersion as "$current", which is '
      '$notAVersion: a release must know that it comes after it.',
    );
    return plan();
  }
  final target = version ?? nextMinorAfter(current)!;
  final order = compareReleaseVersions(target, current);
  if (order == 0) {
    problems.add('The workspace is already at $target.');
    return plan(current: current, target: target);
  }
  if (order < 0) {
    problems.add(
      '$target does not come after $current, the version the workspace is '
      'at: a release goes forward (by the order of Semantic Versioning, in '
      'which a pre-release such as 1.28.0-rc.1 comes before 1.28.0).',
    );
    return plan(current: current, target: target);
  }

  if (committed) {
    problems.addAll(_uncommittedChanges(root));
  }

  // The notes: CHANGELOG.md and one fragment per pull request, in the
  // order of the version's kind (patch, or minor and major).
  String? changelog;
  String? notes;
  var fragments = const <String>[];
  if (File('$root/CHANGELOG.md').existsSync()) {
    final input = readReleaseInput(root: root);
    problems.addAll(input.problems);
    // Breaking changes ship in a minor release, never in a patch.
    problems.addAll(breakingNoteProblems(target, input));
    if (input.problems.isEmpty) {
      try {
        changelog = releaseChangelog(
          input.changelog,
          target,
          currentVersion: current,
          fragments: input.fragments,
        );
        notes = assembleRelease(
          input.changelog,
          input.fragments,
          currentVersion: current,
          version: target,
        );
      } on StateError catch (e) {
        problems.add(e.message);
      }
      fragments = [
        for (final f in input.fragments) '$fragmentsDirectory/${f.name}.md',
      ];
      if (committed) {
        problems.addAll(_fragmentRemovalProblems(root, fragments));
      }
    }
  } else {
    problems.add('CHANGELOG.md is missing.');
  }

  final members = _workspace(read('pubspec.yaml') ?? '');
  if (members.isEmpty) {
    problems.add('pubspec.yaml lists no workspace member under "workspace:".');
  }
  final pubspecs = <String, String>{};
  final names = <String>[];
  for (final member in members) {
    final path = '$member/pubspec.yaml';
    final text = read(path);
    if (text == null) {
      continue;
    }
    final name = RegExp(r'^name: (\S+)', multiLine: true).firstMatch(text)?[1];
    if (name == null) {
      problems.add('$path has no "name:" line.');
      continue;
    }
    pubspecs[path] = text;
    names.add(name);
  }
  final ownVersion = RegExp(
    '^version: ${RegExp.escape(current)}\$',
    multiLine: true,
  );
  final dependency = RegExp(
    '^(\\s+(?:${names.map(RegExp.escape).join('|')})): '
    '\\^${RegExp.escape(current)}\$',
    multiLine: true,
  );
  for (final MapEntry(key: path, value: text) in pubspecs.entries) {
    if (!ownVersion.hasMatch(text)) {
      problems.add('$path has no "version: $current" line.');
      continue;
    }
    writes[path] = text
        .replaceFirst(ownVersion, 'version: $target')
        .replaceAllMapped(dependency, (m) => '${m[1]}: ^$target');
  }
  writes[versionFile] = versionSource!.replaceFirst("'$current'", "'$target'");
  // A package that names its own version (daravel_native, for `dartisan
  // doctor`, and daravel_reverb_client, for the server) declares it as
  // daravel does.
  for (final member in members.where((m) => m.startsWith('packages/'))) {
    final path = '$member/lib/src/version.dart';
    if (!File('$root/$path').existsSync()) {
      continue;
    }
    final text = read(path)!;
    if (text.contains("'$current'")) {
      writes[path] = text.replaceFirst("'$current'", "'$target'");
    } else {
      problems.add('$path does not declare the version "$current".');
    }
  }
  final bugReport = read(_bugReport);
  if (bugReport != null) {
    if (bugReport.contains('placeholder: $current')) {
      writes[_bugReport] = bugReport.replaceFirst(
        'placeholder: $current',
        'placeholder: $target',
      );
    } else {
      problems.add('$_bugReport does not contain "placeholder: $current".');
    }
  }
  // The notes become the version's; an empty `## Unreleased` stays on top.
  if (changelog != null) {
    writes['CHANGELOG.md'] = changelog;
  }

  for (final member in members.where((m) => m.startsWith('packages/'))) {
    final path = '$member/CHANGELOG.md';
    final text = read(path);
    if (text == null) {
      continue;
    }
    // Notes written ahead under `## Unreleased` become the version's, a
    // package not yet on pub.dev stops saying so, or the version gets an
    // entry: whatever cannot be done exactly is a problem instead.
    final released = releasePackageChangelog(path, text, target);
    problems.addAll(released.problems);
    final written = released.text;
    if (written != null) {
      writes[path] = written;
      if (released.firstRelease) {
        firstReleases.add(path);
      }
    }
  }

  final row = RegExp(r'^\| `[^`]+` \|', multiLine: true);
  for (final (path, text) in [(_releases, summary), (_releasesId, summaryId)]) {
    final page = read(path);
    if (page == null) {
      continue;
    }
    final first = row.firstMatch(page);
    if (first == null) {
      problems.add('$path has no release table (a "| `1.2.3` | ... |" row).');
      continue;
    }
    writes[path] = page.replaceRange(
      first.start,
      first.start,
      '| `$target` | $text |\n',
    );
  }
  // The translation must be current before the release adds its row: the
  // stamps refreshed below cover every section, and would otherwise
  // certify one whose English changed without it.
  final englishNow = File('$root/$_releases');
  final translationNow = File('$root/$_releasesId');
  if (englishNow.existsSync() && translationNow.existsSync()) {
    for (final (:message, :restamp) in translationProblems(
      'releases.md',
      englishNow.readAsStringSync(),
      translationNow.readAsStringSync(),
    )) {
      problems.add(
        restamp
            ? '$_releasesId is not current ($message): update it and run '
                  '`dart run tool/docs/generate.dart --stamp=id/releases.md` '
                  'first.'
            : '$_releasesId: $message. Fix it by hand first.',
      );
    }
  }
  // Refuse mismatched sections before removing any fragments or writing files.
  final english = writes[_releases];
  final translation = writes[_releasesId];
  if (english != null && translation != null) {
    try {
      writes[_releasesId] = stampedTranslation(
        'releases.md',
        english,
        translation,
      );
    } on StateError catch (error) {
      problems.add('$_releasesId: ${error.message}');
    }
  }
  return plan(
    current: current,
    target: target,
    notes: notes,
    members: members,
    fragments: fragments,
  );
}

/// The problem when a tracked file under [root] has a change that is not
/// committed (staged or not): the release commit holds only what the tool
/// writes, and the commands printed after a failure half-way restore
/// files to their committed state, which must then be the state the
/// release started from. Files git does not track do not count (a
/// fragment among them is refused by [_fragmentRemovalProblems]).
List<String> _uncommittedChanges(String root) {
  final status = Process.runSync(
    'git',
    ['status', '--porcelain', '--untracked-files=no'],
    workingDirectory: root,
    stdoutEncoding: gitText,
    stderrEncoding: gitMessage,
  );
  if (status.exitCode != 0) {
    return [
      '"git status" failed, so the tree cannot be checked for changes that '
          'are not committed:\n${'${status.stderr}'.trimRight()}',
    ];
  }
  final changes = '${status.stdout}'.trimRight();
  return [
    if (changes.isNotEmpty)
      'The tree has changes that are not committed. The release commit '
          'must contain only what the tool writes: commit or stash these '
          'first.\n$changes',
  ];
}

/// Why `git rm` would not remove [fragments] (paths under [root]): one
/// that git does not track, or one with a change that is not committed.
List<String> _fragmentRemovalProblems(String root, List<String> fragments) {
  final problems = <String>[];
  for (final path in fragments) {
    final tracked = Process.runSync(
      'git',
      ['ls-files', '--error-unmatch', '--', path],
      workingDirectory: root,
      stdoutEncoding: gitText,
      stderrEncoding: gitMessage,
    );
    if (tracked.exitCode != 0) {
      problems.add(
        '$path is not tracked by git: commit it first (the release removes '
        'the fragments with "git rm").',
      );
    }
  }
  if (problems.isEmpty && fragments.isNotEmpty) {
    final removable = Process.runSync(
      'git',
      ['rm', '--dry-run', '-q', '--', ...fragments],
      workingDirectory: root,
      stdoutEncoding: gitText,
      stderrEncoding: gitMessage,
    );
    if (removable.exitCode != 0) {
      problems.add(
        '"git rm" would refuse the fragments; commit or discard their '
        'changes first:\n${'${removable.stderr}'.trimRight()}',
      );
    }
  }
  return problems;
}

/// What the publish checks say of the workspace under [root]: a package
/// without an example or a publish step, or published before its
/// dependencies, loses pub points (Blueprint #55). Not asked when [plan]
/// could not read the version the workspace is at.
List<String> _publishProblemsFor(String root, ReleasePlan plan) =>
    plan.current == null ? const [] : publishProblems(root);

/// Releases [version] in the workspace under [root]; the exit code. What
/// it says goes to [out] and [err] (stdout and stderr by default).
///
/// Nothing is written unless [planRelease] and the publish checks find no
/// problem. The fragments are removed first, so a `git rm` that still
/// fails leaves every file as it was; should a write fail after that, the
/// message lists what was modified and how to restore it. The release
/// starts from a tree without uncommitted changes to tracked files
/// ([planRelease]), so those commands discard only what the tool wrote,
/// never an edit of the user's.
int release(
  String root,
  String version, {
  required String summary,
  required String summaryId,
  StringSink? out,
  StringSink? err,
}) {
  final errors = err ?? stderr;
  final plan = planRelease(
    root,
    version,
    summary: summary,
    summaryId: summaryId,
  );
  final publish = _publishProblemsFor(root, plan);
  if (publish.isNotEmpty) {
    errors.writeln(
      'Fix these before the release (dart run tool/publish_checks.dart):',
    );
    for (final problem in publish) {
      errors.writeln('- $problem');
    }
  }
  if (plan.problems.isNotEmpty) {
    errors.writeln('Fix these before the release:');
    for (final problem in plan.problems) {
      errors.writeln('- $problem');
    }
  }
  if (publish.isNotEmpty || plan.problems.isNotEmpty) {
    errors.writeln('No file was changed.');
    return 1;
  }

  // The fragments are now the version's notes: they leave with the release
  // commit.
  const restoreFragments =
      'git restore --staged --worktree -- $fragmentsDirectory';
  if (plan.fragments.isNotEmpty) {
    final removed = Process.runSync(
      'git',
      ['rm', '-q', '--', ...plan.fragments],
      workingDirectory: root,
      stdoutEncoding: gitText,
      stderrEncoding: gitMessage,
    );
    if (removed.exitCode != 0) {
      errors.writeln(
        'git rm of the fragments failed: ${removed.stderr}\n'
        'No other file was changed. If "git status" shows fragments as '
        'deleted, bring them back with:\n'
        '  $restoreFragments',
      );
      return 1;
    }
  }
  final written = <String>[];
  try {
    for (final MapEntry(key: path, value: text) in plan.writes.entries) {
      written.add(path);
      File('$root/$path').writeAsStringSync(text);
    }
  } on Object catch (e) {
    errors.writeln(
      'The release stopped half-way: $e\n'
      'Files were modified (${written.length} of ${plan.writes.length})'
      '${plan.fragments.isEmpty ? '' : ' and the fragments removed'}. '
      'Restore the tree with:\n'
      '${plan.fragments.isEmpty ? '' : '  $restoreFragments\n'}'
      '  git restore -- ${written.join(' ')}',
    );
    return 1;
  }

  final first = plan.firstReleases.isEmpty
      ? ''
      : 'First release, the "$notOnPubDevYet" line removed from:\n'
            '${plan.firstReleases.map((path) => '  $path\n').join()}';
  (out ?? stdout).writeln('''
Prepared ${plan.current} → $version in ${plan.members.length} packages.
${first}Next:
  dart run tool/docs/generate.dart        # refresh the generated docs
  git diff                                # review, then:
  git commit -am "Release $version"
  git push                                # wait for CI, then:
  git tag -a v$version -m "Daravel $version" && git push origin v$version''');
  return 0;
}

const String _previewUsage =
    'Usage: dart run tool/changelog.dart --preview [<version>]\n'
    'The version (1.28.0, 1.27.9) decides the order of the sections; '
    'without one, the next minor release is shown.';

/// `dart run tool/changelog.dart` with [args], in the workspace under
/// [root]; the exit code. 64 for arguments it cannot take: no `--preview`,
/// any other option (nothing is ignored), more than one version, a version
/// that is not one.
int previewCommand(
  List<String> args, {
  String root = '.',
  StringSink? out,
  StringSink? err,
}) {
  final errors = err ?? stderr;
  final unknown = [
    for (final a in args)
      if (a.startsWith('--') && a != '--preview') a,
  ];
  final versions = args.where((a) => !a.startsWith('--')).toList();
  if (unknown.isNotEmpty) {
    errors.writeln('Unknown option ${unknown.join(', ')}.\n$_previewUsage');
    return 64;
  }
  if (!args.contains('--preview') ||
      versions.length > 1 ||
      versions.any((v) => !releaseVersion.hasMatch(v))) {
    errors.writeln(
      '${versions.length == 1 && !releaseVersion.hasMatch(versions.single) ? '"${versions.single}" is $notAVersion.\n' : ''}'
      '$_previewUsage',
    );
    return 64;
  }
  return preview(root, out ?? stdout, errors, version: versions.firstOrNull);
}

/// The preview of the repository under [root], to [out]: the section of
/// [version] as a release writes it, under `## <version>`; the exit code.
///
/// It refuses what `tool/release.dart` would refuse for that version, with
/// the same lines to [err] and exit code 1: the plan of the release is
/// made ([planRelease]) and the publish checks are asked, only nothing is
/// written. So a version that does not come after the one the workspace is
/// at, input that is refused, no note at all, a package changelog the
/// release could not write: none of them prints a section. The one
/// difference is what git has: a change that is not committed and a
/// fragment that is not tracked yet are no problem here, since a preview
/// is for notes while they are written.
///
/// Without [version] the next minor release after the version the
/// workspace is at is shown, and [err] receives one line that names it and
/// says how to see a patch.
int preview(String root, StringSink out, StringSink err, {String? version}) {
  final plan = _plan(
    root,
    version,
    summary: '',
    summaryId: '',
    committed: false,
  );
  final problems = [...plan.problems, ..._publishProblemsFor(root, plan)];
  for (final problem in problems) {
    err.writeln(problem);
  }
  final shown = plan.version;
  final notes = plan.notes;
  if (problems.isNotEmpty || shown == null || notes == null) {
    return 1;
  }
  out.write('## $shown\n\n$notes');
  if (version == null) {
    err.writeln(
      'Shown as $shown, the next minor release after ${plan.current} '
      '(sections: ${releaseSections(shown).join(', ')}). A patch has '
      'another order: dart run tool/changelog.dart --preview <version>.',
    );
  }
  return 0;
}

List<String> _workspace(String pubspec) {
  final lines = pubspec.split('\n');
  final start = lines.indexOf('workspace:');
  if (start == -1) {
    return const [];
  }
  return [
    for (final line
        in lines.skip(start + 1).takeWhile((l) => l.startsWith('  - ')))
      line.substring(4).trim(),
  ];
}
