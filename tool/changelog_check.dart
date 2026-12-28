import 'dart:io';

import 'changelog.dart';

/// Checks CHANGELOG.md and `changelog.d/` for a change:
///
/// - `## Unreleased` is there with `### Added`, `### Changed` (and its
///   upgrade label) and `### Fixed`, and a release can place every line
///   under it: no other header, no `* ` bullet, no text that is not part
///   of a `- ` note (`validateReleaseInput`, the check that `--preview`
///   and `tool/release.dart` make as well);
/// - every fragment in `changelog.d/` is valid (its name, its sections,
///   notes only);
/// - a change that adds an `export` to a package's top-level library
///   (`packages/<pkg>/lib/*.dart`) also adds an upgrade note, under the
///   upgrade label or under `### Upgrade notes` of a fragment, since a new
///   public name can break an application that declares the same name. A
///   change to a release that has no tag yet adds it under that version, and
///   one for the release after it in a fragment, as ever;
/// - every name that `api/<package>.txt` lists as exported (its `lib` lines)
///   and did not at the last release is in backticks in an upgrade note
///   written since: this sees a name added to a file that is exported
///   whole too, and a note about another name does not do. The last release
///   is the tag `v<version>` of the version the base is at. The files are as
///   fresh as `tool/api/surface.dart --check` keeps them;
/// - with `--fragments-only`, the change leaves no more notes written by
///   hand under `## Unreleased` of CHANGELOG.md than the base has: new
///   notes go in `changelog.d/`. Correcting or removing a note there is
///   allowed, and so is the opening paragraph (`addedUnreleasedNotes`).
///
/// ```bash
/// dart run tool/changelog_check.dart               # against origin/main
/// dart run tool/changelog_check.dart --base=HEAD^1 # CI: the PR merge commit
/// dart run tool/changelog_check.dart --fragments-only
/// dart run tool/changelog_check.dart --fetch-release
/// ```
///
/// `--fetch-release` is for CI, whose checkout has neither tags nor history:
/// it fetches the commit of the last release's tag from `origin` when the
/// tag is not there. In a full clone use `git fetch --tags`: this fetch is
/// shallow. Without the tag (between the merge of a release and its tag, say)
/// the names are not compared, and the last line says so.
///
/// On Windows, through the `fvm` shim (a batch file), write `--base=HEAD~1`:
/// the caret of `HEAD^1` is the shell's escape character there and never
/// reaches the tool.
///
/// Exits 1 with the problems, 0 when there are none, 2 when git fails, and
/// 64 for an argument it does not know (nothing is ignored).
Future<void> main(List<String> args) async {
  exitCode = await checkCommand(args);
}

/// `dart run tool/changelog_check.dart` with [args], in the repository
/// under [root]; the exit code. 64 for an argument other than
/// `--base=<commit>`, `--fragments-only` and `--fetch-release`.
Future<int> checkCommand(
  List<String> args, {
  String root = '.',
  StringSink? out,
  StringSink? err,
}) async {
  final errors = err ?? stderr;
  final unknown = [
    for (final a in args)
      if (a != '--fragments-only' &&
          a != '--fetch-release' &&
          !(a.startsWith('--base=') && a.length > '--base='.length))
        a,
  ];
  if (unknown.isNotEmpty) {
    errors.writeln(
      'Unknown argument ${unknown.join(', ')}.\n'
      'Usage: dart run tool/changelog_check.dart [--base=<commit>] '
      '[--fragments-only] [--fetch-release]',
    );
    return 64;
  }
  return checkChangelog(
    root,
    args
        .where((a) => a.startsWith('--base='))
        .map((a) => a.substring(7))
        .firstOrNull,
    out ?? stdout,
    errors,
    fragmentsOnly: args.contains('--fragments-only'),
    fetchRelease: args.contains('--fetch-release'),
  );
}

/// The check of the repository under [root] against commit [base] (the
/// merge base with `origin/main` when null): what is in order to [out],
/// the problems to [err]. The exit code: 1 with problems, 2 when git
/// fails. With [fragmentsOnly], a change that leaves more notes by hand
/// under `## Unreleased` of CHANGELOG.md than [base] has is a problem.
/// With [fetchRelease], the tag of the last release is fetched when it is
/// not there.
Future<int> checkChangelog(
  String root,
  String? base,
  StringSink out,
  StringSink err, {
  bool fragmentsOnly = false,
  bool fetchRelease = false,
}) async {
  try {
    final problems = <String>[];
    final summary = await _check(
      root,
      base ?? (await _git(root, ['merge-base', 'origin/main', 'HEAD'])).trim(),
      problems,
      fragmentsOnly: fragmentsOnly,
      fetchRelease: fetchRelease,
    );
    if (problems.isEmpty) {
      out.writeln(summary);
      return 0;
    }
    for (final problem in problems) {
      err.writeln(problem);
    }
    return 1;
  } on _GitFailure catch (e) {
    err.writeln(e.message);
    return 2;
  }
}

/// Adds what is wrong to [problems]; what to say when nothing is.
Future<String> _check(
  String root,
  String base,
  List<String> problems, {
  required bool fragmentsOnly,
  required bool fetchRelease,
}) async {
  // What `--preview` and tool/release.dart refuse, this refuses too.
  final input = readReleaseInput(root: root);
  final head = input.changelog;
  problems.addAll(input.problems);
  final headFragments = input.fragments;

  if (fragmentsOnly) {
    // Each `## Unreleased` ends at the version its side is at.
    final added = addedUnreleasedNotes(
      await _git(root, ['show', '$base:CHANGELOG.md']),
      head,
      baseVersion: daravelVersionIn(
        await _git(root, ['show', '$base:$versionFile']),
      ),
      headVersion: input.currentVersion,
    );
    if (added.isNotEmpty) {
      problems.add(
        'This change leaves more notes under "## Unreleased" of '
        'CHANGELOG.md than it found. These are new there:\n'
        '${added.map((l) => '  ${l.length > 100 ? '${l.substring(0, 100)}...' : l}').join('\n')}\n'
        'Write new notes in a fragment, changelog.d/<branch>.md, instead '
        '(changelog.d/README.md); correcting a note that is there is fine.',
      );
    }
  }

  final diff = await _git(root, [
    'diff',
    '--unified=0',
    base,
    '--',
    'packages/*/lib/*.dart',
  ]);
  // Only a package's top-level libraries are its public API.
  final topLevel = RegExp(r'^packages/[^/]+/lib/[^/]+\.dart:');
  final exports = [
    for (final e in addedExportsIn(diff))
      if (topLevel.hasMatch(e)) e,
  ];
  if (exports.isNotEmpty) {
    final before = await _git(root, ['show', '$base:CHANGELOG.md']);
    // A release commit (tool/release.dart) moves the notes under the new
    // version and leaves `## Unreleased` empty, above the new version's
    // header: the section ends at the version the workspace is at now. The
    // note of a later change to that release stands there too, until its tag.
    final version = input.currentVersion;
    final baseVersion = daravelVersionIn(
      await _git(root, ['show', '$base:$versionFile']),
    );
    final released =
        version != null &&
        !hasNotes(unreleasedBody(head, currentVersion: version) ?? '') &&
        (version != baseVersion ||
            !await _isTagged(root, version, fetchRelease: fetchRelease));
    problems.addAll(
      upgradeNoteProblems(
        baseChangelog: before,
        headChangelog: head,
        addedExports: exports,
        releasedVersion: released ? version : null,
        baseFragments: await _fragmentsAt(root, base),
        headFragments: headFragments,
        baseVersion: baseVersion,
        headVersion: version,
      ),
    );
  }
  final names = await _checkNewNames(
    root,
    base,
    input,
    problems,
    fetchRelease: fetchRelease,
  );
  return 'CHANGELOG.md is in order'
      '${headFragments.isEmpty ? '' : ', ${headFragments.length} fragment(s)'}'
      '${exports.isEmpty ? '' : ' (${exports.length} new export line(s), upgrade note present)'}$names.';
}

/// Adds to [problems] the public names that are new since the last release
/// ([newPublicNames]) and in no upgrade note ([namesInUpgradeNotes]); what to
/// add to the summary.
///
/// The last release is the version the workspace is at in [base]: a release
/// commit changes the version, and its names are new since the one before.
Future<String> _checkNewNames(
  String root,
  String base,
  ReleaseInput input,
  List<String> problems, {
  required bool fetchRelease,
}) async {
  final directory = Directory('$root/$_surfaceDirectory');
  final version = daravelVersionIn(
    await _git(root, ['show', '$base:$versionFile']),
  );
  if (!directory.existsSync() || version == null) {
    return '';
  }
  if (!await _isTagged(root, version, fetchRelease: fetchRelease)) {
    return '; public names not compared: there is no tag v$version'
        '${fetchRelease ? '' : ' here (git fetch --tags)'}';
  }
  final tag = 'refs/tags/v$version';
  // Read once: the files of the tag, none before `api/` existed.
  final atRelease = {
    for (final path in (await _git(root, [
      'ls-tree',
      '--name-only',
      tag,
      '$_surfaceDirectory/',
    ])).split('\n'))
      if (path.endsWith('.txt')) path.split('/').last,
  };
  if (atRelease.isEmpty) {
    return '; public names not compared: v$version has no $_surfaceDirectory/';
  }
  final named = namesInUpgradeNotes(
    input.changelog,
    input.fragments,
    releasedVersion: version,
  );
  var count = 0;
  final missing = <String>[];
  final files = [
    for (final file in directory.listSync().whereType<File>())
      if (atRelease.contains(file.uri.pathSegments.last)) file,
  ]..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    final name = file.uri.pathSegments.last;
    final package = name.substring(0, name.length - '.txt'.length);
    for (final (library, publicName) in newPublicNames(
      await _git(root, ['show', '$tag:$_surfaceDirectory/$name']),
      file.readAsStringSync(),
    )) {
      count++;
      if (!named.contains(publicName)) {
        missing.add('  $publicName (package:$package/$library)');
      }
    }
  }
  if (missing.isNotEmpty) {
    problems.add(
      'These public names are new since v$version, and no upgrade note names '
      'them:\n${missing.join('\n')}\n'
      'Name each in backticks under "### Upgrade notes" of your fragment in '
      '$fragmentsDirectory/, so an application with a class of the same name '
      'knows to hide it in the import (see docs/guide/releases.md).',
    );
  }
  return count == 0 ? '' : ' ($count new public name(s) since v$version)';
}

/// Where tool/api/surface.dart writes the public API of each package.
const String _surfaceDirectory = 'api';

/// Whether the tag of the release [version] is here; with [fetchRelease] it
/// is fetched when only `origin` has it.
Future<bool> _isTagged(
  String root,
  String version, {
  required bool fetchRelease,
}) async {
  final tag = 'refs/tags/v$version';
  return await _hasCommit(root, tag) ||
      fetchRelease && await _fetchTag(root, tag);
}

/// Whether [ref] is a commit of the repository under [root].
Future<bool> _hasCommit(String root, String ref) async {
  final result = await Process.run('git', [
    'rev-parse',
    '--quiet',
    '--verify',
    '$ref^{commit}',
  ], workingDirectory: root);
  return result.exitCode == 0;
}

/// Fetches the commit of [tag] from `origin`, without its history; false when
/// `origin` has no such tag. Any other failure is one of the check: it must
/// not pass because the network did not answer.
Future<bool> _fetchTag(String root, String tag) async {
  final listed = await _git(root, ['ls-remote', '--tags', 'origin', tag]);
  if (listed.trim().isEmpty) {
    return false;
  }
  await _git(root, [
    'fetch',
    '--quiet',
    '--no-tags',
    '--depth=1',
    'origin',
    '$tag:$tag',
  ]);
  return true;
}

/// The valid fragments of `changelog.d/` at commit [ref] (none before the
/// directory existed).
Future<List<Fragment>> _fragmentsAt(String root, String ref) async {
  final listing = await Process.run(
    'git',
    ['ls-tree', '--name-only', ref, '$fragmentsDirectory/'],
    workingDirectory: root,
    stdoutEncoding: gitText,
    stderrEncoding: gitMessage,
  );
  if (listing.exitCode != 0) {
    return const [];
  }
  final fragments = <Fragment>[];
  for (final path in (listing.stdout as String).split('\n')) {
    final name = path.split('/').last;
    if (!name.endsWith('.md') || name == 'README.md') {
      continue;
    }
    final text = await _git(root, ['show', '$ref:$path']);
    if (fragmentProblems(name, text).isEmpty) {
      fragments.add(parseFragment(name.substring(0, name.length - 3), text));
    }
  }
  return fragments;
}

/// A git command that failed: the check cannot tell (exit code 2).
final class _GitFailure implements Exception {
  _GitFailure(this.message);

  final String message;
}

/// What git prints for [args] under [root], read as UTF-8 like the files
/// it is compared with (`gitText`): a note with `→` in a commit is then
/// the same note as in the working tree, on Windows too.
Future<String> _git(String root, List<String> args) async {
  final result = await Process.run(
    'git',
    args,
    workingDirectory: root,
    stdoutEncoding: gitText,
    stderrEncoding: gitMessage,
  );
  if (result.exitCode != 0) {
    throw _GitFailure('git ${args.join(' ')} failed: ${result.stderr}');
  }
  return result.stdout as String;
}
