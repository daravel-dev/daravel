import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show Env, ServeOptions;

import 'generator.dart' show ProjectPaths;

import 'package:path/path.dart' as p;

import 'project_commands.dart' show dartExecutable;

/// The packages released together under one version: every published
/// member of the workspace (a test keeps the two equal).
const List<String> daravelPackages = [
  'daravel',
  'dartisan_cli',
  'daravel_test',
  'daravel_lints',
  'daravel_lints_plugin',
  'daravel_session',
  'daravel_horizon',
  'daravel_reverb',
  'daravel_reverb_client',
  'daravel_mcp',
  'daravel_mysql',
  'daravel_sqlite',
  'daravel_postgres',
  'daravel_permission',
  'daravel_activitylog',
  'daravel_excel',
  'daravel_log_viewer',
  'daravel_pulse',
  'daravel_payments',
  'daravel_medialibrary',
  'daravel_redis',
  'daravel_teorion',
  'daravel_livekit',
  'daravel_google',
  'daravel_teobiefy',
  'daravel_s3',
  'daravel_scout',
];

/// Reads the latest stable `daravel` version from pub.dev.
typedef LatestVersion = Future<String> Function();

/// Whether [package] is on pub.dev at [version].
typedef PublishedVersion = Future<bool> Function(
  String package,
  String version,
);

/// Runs `dart <args>` in a directory and returns its exit code.
typedef DartRunner = Future<int> Function(
  List<String> args, {
  String? workingDirectory,
});

/// Whether pub.dev has [package] at [version]: `true` for 200, `false`
/// for 404, an error for anything else. The request carries the package
/// name and version in its path and nothing about the project: a fixed
/// `User-Agent`, no cookies, no body. Connecting is bounded by 5 s and the
/// answer by 10 s.
Future<bool> pubDevHasVersion(String package, String version) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..userAgent = 'dartisan-upgrade';
  try {
    final request = await client.getUrl(
      Uri.parse('https://pub.dev/api/packages/$package/versions/$version'),
    );
    request.headers.set('accept', 'application/vnd.pub.v2+json');
    final response = await request.close().timeout(const Duration(seconds: 10));
    await response.drain<void>();
    return switch (response.statusCode) {
      200 => true,
      404 => false,
      final status => throw HttpException('pub.dev answered $status.'),
    };
  } finally {
    client.close(force: true);
  }
}

/// The latest version of `daravel` on pub.dev.
Future<String> pubDevLatest() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final request = await client.getUrl(
      Uri.parse('https://pub.dev/api/packages/daravel'),
    );
    request.headers.set('accept', 'application/vnd.pub.v2+json');
    final response = await request.close().timeout(const Duration(seconds: 10));
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode != 200) {
      throw HttpException('pub.dev answered ${response.statusCode}.');
    }
    final latest =
        (jsonDecode(body) as Map<String, Object?>)['latest']!
            as Map<String, Object?>;
    return latest['version']! as String;
  } finally {
    client.close(force: true);
  }
}

/// Runs `dart` with [args] and returns its exit code.
Future<int> runDart(List<String> args, {String? workingDirectory}) async {
  final process = await Process.start(
    dartExecutable(),
    args,
    workingDirectory: workingDirectory,
    mode: ProcessStartMode.inheritStdio,
  );
  return process.exitCode;
}

/// The result of [rewriteConstraints].
typedef ConstraintRewrite = ({
  String pubspec,
  List<String> updated,
  List<String> local,
});

/// Sets the hosted constraint of every Daravel package in `dependencies`
/// and `dev_dependencies` to `^version`, on one line or in a map (also
/// an inline one). Packages from `git:` or `path:` are listed in `local`
/// and left alone, and so is `dependency_overrides`.
ConstraintRewrite rewriteConstraints(String pubspec, String version) {
  final lines = const LineSplitter().convert(pubspec);
  final updated = <String>[];
  final local = <String>[];
  String? section;
  final entry = RegExp(r'^(\s+)([a-z_][a-z0-9_]*):\s*(.*?)\s*$');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.isNotEmpty && !line.startsWith(' ') && !line.startsWith('#')) {
      section = line.split(':').first.trim();
      continue;
    }
    if (section != 'dependencies' && section != 'dev_dependencies') {
      continue;
    }
    final match = entry.firstMatch(line);
    if (match == null || !daravelPackages.contains(match[2])) {
      continue;
    }
    final indent = match[1]!;
    // A comment after the key starts a map on the next lines.
    final value = match[3]!.startsWith('#') ? '' : match[3]!;
    if (value.startsWith('{')) {
      // An inline map: `{path: ...}` or `{git: ...}` is a local copy,
      // `{version: ...}` gets the new constraint.
      if (RegExp(r'[{,]\s*(path|git)\s*:').hasMatch(value)) {
        local.add(match[2]!);
        continue;
      }
      final inlineVersion = RegExp(r'(version\s*:\s*)("[^"]*"|[^,}]*)');
      if (inlineVersion.hasMatch(value)) {
        lines[i] =
            '$indent${match[2]}: '
            '${value.replaceFirstMapped(inlineVersion, (m) => '${m[1]}^$version')}';
        updated.add(match[2]!);
      }
      continue;
    }
    if (value.isNotEmpty) {
      lines[i] = '$indent${match[2]}: ^$version';
      updated.add(match[2]!);
      continue;
    }
    // A map: `version:` is rewritten, `git:` or `path:` is a local copy.
    var j = i + 1;
    int? versionLine;
    var isLocal = false;
    while (j < lines.length &&
        (lines[j].trim().isEmpty ||
            lines[j].length - lines[j].trimLeft().length > indent.length)) {
      final key = lines[j].trim().split(':').first;
      if (key == 'git' || key == 'path') {
        isLocal = true;
      } else if (key == 'version') {
        versionLine = j;
      }
      j++;
    }
    if (isLocal) {
      local.add(match[2]!);
    } else if (versionLine != null) {
      final own = lines[versionLine];
      lines[versionLine] =
          '${own.substring(0, own.length - own.trimLeft().length)}'
          'version: ^$version';
      updated.add(match[2]!);
    }
  }
  final ending = pubspec.endsWith('\n') ? '\n' : '';
  return (
    pubspec: '${lines.join('\n')}$ending',
    updated: updated,
    local: local,
  );
}

/// The `daravel` version in `pubspec.lock`, or null.
String? lockedVersion(String lock) => RegExp(
  r'^  daravel:\n(?:    .*\n)*?    version: "([^"]+)"',
  multiLine: true,
).firstMatch(lock.replaceAll('\r\n', '\n'))?[1];

/// `dartisan upgrade`: moves a project, and the global CLI, to a Daravel
/// release (BLUEPRINT #12).
final class UpgradeCommand extends Command<int> {
  /// The `dartisan upgrade` command.
  UpgradeCommand({
    LatestVersion? latest,
    DartRunner? dart,
    PublishedVersion? published,
    this.checkDeadline = const Duration(seconds: 30),
  }) : _latest = latest ?? pubDevLatest,
       _dart = dart ?? runDart,
       _published = published ?? pubDevHasVersion {
    argParser
      ..addFlag(
        'check',
        negatable: false,
        help: 'Show the installed and the latest version; change nothing.',
      )
      ..addOption('to', help: 'The version to move to (default: the latest).')
      ..addFlag(
        'global',
        defaultsTo: true,
        help: 'Also activate the same version of the global dartisan.',
      )
      ..addFlag('get', defaultsTo: true, help: 'Run `dart pub upgrade`.');
  }

  final LatestVersion _latest;
  final DartRunner _dart;
  final PublishedVersion _published;

  /// The most pub.dev requests the version check makes at once.
  static const int checkBatch = 8;

  /// How long the whole version check may take (30 s).
  final Duration checkDeadline;

  @override
  String get name => 'upgrade';

  @override
  String get description =>
      'Upgrade the project to the latest Daravel release (all packages).';

  @override
  Future<int> run() async {
    final root = ProjectPaths.locate().root;
    final pubspecFile = File(p.join(root, 'pubspec.yaml'));
    final lock = _lockFile(root);
    final current = lock == null
        ? null
        : lockedVersion(lock.readAsStringSync());
    final String target;
    try {
      target = argResults!['to'] as String? ?? await _latest();
    } on Object catch (error) {
      stderr.writeln(
        'Could not read the latest version from pub.dev ($error). '
        'Pass --to=<version> to choose one.',
      );
      return 1;
    }
    if (!RegExp(r'^\d+\.\d+\.\d+(-[\w.]+)?$').hasMatch(target)) {
      stderr.writeln('"$target" is not a version such as 1.9.0.');
      return 64;
    }
    stdout.writeln('Installed: ${current ?? 'unknown'}   Latest: $target');
    if (argResults!['check'] as bool) {
      return 0;
    }

    final original = pubspecFile.readAsStringSync();
    final rewrite = rewriteConstraints(original, target);
    if (rewrite.local.isNotEmpty) {
      stdout.writeln(
        'From git or a path, not changed: ${rewrite.local.join(', ')}.',
      );
    }
    // Every package a release moves comes out one after the other: until
    // the last is on pub.dev, a project naming one not there yet cannot
    // resolve. Nothing is written before they all are.
    final global = argResults!['global'] as bool;
    final asked = [
      ...{...rewrite.updated, if (global) 'dartisan_cli'},
    ];
    final List<String> missing;
    try {
      // At most [checkBatch] requests at once (a project names a few
      // dozen packages at most), and the whole check within
      // [checkDeadline], so a bad network ends in a message, not a hang.
      final found = <bool>[];
      final deadline = DateTime.now().add(checkDeadline);
      for (var i = 0; i < asked.length; i += checkBatch) {
        final left = deadline.difference(DateTime.now());
        if (left <= Duration.zero) {
          throw TimeoutException('pub.dev did not answer', checkDeadline);
        }
        found.addAll(
          await Future.wait([
            for (final package in asked.skip(i).take(checkBatch))
              _published(package, target),
          ]).timeout(left),
        );
      }
      missing = [
        for (var i = 0; i < asked.length; i++)
          if (!found[i]) asked[i],
      ];
    } on Object catch (error) {
      stderr.writeln(
        'Could not ask pub.dev which packages are at $target ($error); '
        'nothing changed.',
      );
      return 1;
    }
    if (missing.isNotEmpty) {
      stderr.writeln(
        'Not on pub.dev at $target yet: ${missing.join(', ')}. A release '
        'reaches pub.dev package by package; try again later. Nothing '
        'changed. `dart pub upgrade daravel` takes what is there now.',
      );
      return 1;
    }
    final lockText = lock?.readAsStringSync();
    if (rewrite.updated.isNotEmpty) {
      pubspecFile.writeAsStringSync(rewrite.pubspec);
      stdout.writeln('pubspec.yaml: ${rewrite.updated.join(', ')} → ^$target');
    }
    if (argResults!['get'] as bool) {
      final code = await _dart(['pub', 'upgrade'], workingDirectory: root);
      if (code != 0) {
        // Leave the project as it was, not half moved.
        pubspecFile.writeAsStringSync(original);
        if (lock != null && lockText != null) {
          lock.writeAsStringSync(lockText);
        }
        stderr.writeln(
          '`dart pub upgrade` failed; pubspec.yaml'
          '${lock != null ? ' and pubspec.lock' : ''} restored.',
        );
        return code;
      }
    }
    // The project is upgraded: what to check before a deploy is said even
    // when the global CLI fails below. What pub resolved: ^target may
    // take a later patch than target.
    String? resolved;
    final after = _lockFile(root);
    if (argResults!['get'] as bool && after != null) {
      try {
        resolved = lockedVersion(after.readAsStringSync());
      } on Exception {
        // The target, then.
      }
    }
    final notes = upgradeNotes(root, from: current, to: resolved ?? target);
    void printNotes() {
      if (notes.isNotEmpty) {
        stdout.writeln('Before you deploy (see the upgrade guide):');
        for (final note in notes) {
          stdout.writeln('  - $note');
        }
      }
    }

    if (argResults!['global'] as bool) {
      final code = await _dart([
        'pub',
        'global',
        'activate',
        'dartisan_cli',
        target,
      ]);
      if (code != 0) {
        stderr.writeln(
          'The project is upgraded; the global dartisan is not '
          '(dart pub global activate dartisan_cli $target).',
        );
        printNotes();
        return code;
      }
    }
    stdout.writeln(
      'Upgraded to Daravel $target. See the changelog: '
      'https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md',
    );
    printNotes();
    return 0;
  }
}

/// What the move from [from] to [to] may need in the project at [root]
/// besides its constraints, one line each: an `HTTP_MAX_QUEUE_DELAY`
/// below the 500ms default in an `.env` or `.env.*` file (from 1.29 on it
/// also counts queries waiting for a pooled connection), and a test under
/// `test/` that names [from] beside `daravelVersion` (it may pin it) when
/// [to] is another version.
///
/// The notes are advice after an upgrade that is done: a file it cannot
/// read or parse is left out, and links are not followed into `test/`.
/// An `.env` that is a link (a deploy often shares one) is read.
///
/// The `${VAR}` of an .env file are expanded as `Env.load` expands them:
/// [environment] (the process's, unless given) before what `.env` defines
/// for `.env`, over it for the other files.
List<String> upgradeNotes(
  String root, {
  String? from,
  required String to,
  Map<String, String>? environment,
}) {
  final platform = environment ?? Platform.environment;
  final notes = <String>[];
  final target = RegExp(r'^(\d+)\.(\d+)\.').firstMatch(to);
  // A number too large for an int is a version past 1.29 too.
  final major = int.tryParse(target?.group(1) ?? '0');
  final minor = int.tryParse(target?.group(2) ?? '0');
  if (major == null ||
      major > 1 ||
      (major == 1 && (minor == null || minor >= 29))) {
    final envFiles = <File>[];
    try {
      for (final entry in Directory(root).listSync(followLinks: false)) {
        final name = p.basename(entry.path);
        if ((name == '.env' || name.startsWith('.env.')) &&
            !name.endsWith('.encrypted') &&
            FileSystemEntity.isFileSync(entry.path)) {
          envFiles.add(File(entry.path));
        }
      }
    } on FileSystemException {
      // No .env notes then.
    }
    envFiles.sort((a, b) => a.path.compareTo(b.path));
    // An .env.* file is read over .env, as Env.load reads .env.<APP_ENV>:
    // its ${VAR} can name what .env defines, and what the process sets
    // wins over that.
    var base = const <String, String>{};
    for (final file in envFiles) {
      if (p.basename(file.path) == '.env') {
        try {
          base = Env.parse(file.readAsStringSync(), context: platform);
        } on Exception {
          // Read without it.
        }
      }
    }
    for (final file in envFiles) {
      final String? raw;
      final Duration? delay;
      try {
        // As the application reads it: the last assignment counts.
        raw = Env.parse(
          file.readAsStringSync(),
          context: p.basename(file.path) == '.env'
              ? platform
              : {...base, ...platform},
        )['HTTP_MAX_QUEUE_DELAY']?.trim();
        delay = raw == null || raw.isEmpty
            ? null
            : ServeOptions.parseMaxQueueDelay(raw);
      } on Exception {
        // Unreadable, not UTF-8, or not a dotenv file the application
        // could start with.
        continue;
      }
      if (delay != null && delay < ServeOptions.defaultMaxQueueDelay) {
        notes.add(
          '${p.basename(file.path)}: HTTP_MAX_QUEUE_DELAY=$raw is below '
          'the 500ms default; it now also counts queries waiting for a '
          'pooled database connection, so bursts can answer 503.',
        );
      }
    }
  }
  final testsPath = p.join(root, 'test');
  if (from != null &&
      from != to &&
      FileSystemEntity.isDirectorySync(testsPath) &&
      !FileSystemEntity.isLinkSync(testsPath)) {
    // Directory by directory, so one it cannot list leaves the others.
    final files = <File>[];
    final directories = [Directory(testsPath)];
    while (directories.isNotEmpty) {
      final List<FileSystemEntity> entries;
      try {
        entries = directories.removeLast().listSync(followLinks: false);
      } on FileSystemException {
        continue;
      }
      for (final entry in entries) {
        if (entry is Directory) {
          directories.add(entry);
        } else if (entry is File &&
            entry.path.endsWith('.dart') &&
            // Listed as a File too, a named pipe or a socket would block
            // the read below.
            FileSystemEntity.typeSync(entry.path, followLinks: false) ==
                FileSystemEntityType.file) {
          files.add(entry);
        }
      }
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      final String text;
      try {
        text = file.readAsStringSync();
      } on Exception {
        continue;
      }
      if (text.contains('daravelVersion') &&
          (text.contains("'$from'") || text.contains('"$from"'))) {
        notes.add(
          '${p.relative(file.path, from: root)}: names $from beside '
          'daravelVersion; check that it does not pin the version you '
          'leave.',
        );
      }
    }
  }
  return notes;
}

/// The project's `pubspec.lock`, or its pub workspace's.
File? _lockFile(String root) {
  var dir = Directory(root).absolute;
  while (true) {
    final lock = File(p.join(dir.path, 'pubspec.lock'));
    if (lock.existsSync()) {
      return lock;
    }
    if (dir.parent.path == dir.path) {
      return null;
    }
    dir = dir.parent;
  }
}

/// `dartisan self-update`: activates the latest (or `--to`) global
/// `dartisan_cli`.
final class SelfUpdateCommand extends Command<int> {
  /// The `dartisan self-update` command.
  SelfUpdateCommand({DartRunner? dart}) : _dart = dart ?? runDart {
    argParser.addOption('to', help: 'The version to activate.');
  }

  final DartRunner _dart;

  @override
  String get name => 'self-update';

  @override
  String get description => 'Update the global dartisan.';

  @override
  Future<int> run() => _dart([
    'pub',
    'global',
    'activate',
    'dartisan_cli',
    if (argResults!['to'] case final String version) version,
  ]);
}
