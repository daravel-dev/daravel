import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show Env, ServeOptions;

import 'generator.dart' show ProjectPaths;

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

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
  'daravel_native',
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

/// Where `dart pub` takes hosted packages from, and so what `dartisan
/// upgrade` asks: `PUB_HOSTED_URL` of [environment] (that of the process),
/// else pub.dev. Ends in `/`. A value that is not a http(s) URL is a
/// [FormatException], as pub refuses it.
Uri pubHost([Map<String, String>? environment]) {
  final given = (environment ?? Platform.environment)['PUB_HOSTED_URL'];
  if (given == null || given.isEmpty) {
    return Uri.parse('https://pub.dev/');
  }
  final url = Uri.tryParse(given);
  if (url == null ||
      !(url.isScheme('http') || url.isScheme('https')) ||
      url.host.isEmpty) {
    throw const FormatException('PUB_HOSTED_URL is not a http(s) URL');
  }
  return url.path.endsWith('/') ? url : url.replace(path: '${url.path}/');
}

/// Whether [pubHost] has [package] at [version]: `true` for 200, `false`
/// for 404, an error for anything else. The request carries the package
/// name and version in its path and nothing about the project: a fixed
/// `User-Agent`, no cookies, no body. Connecting is bounded by 5 s and the
/// answer by 10 s.
Future<bool> pubDevHasVersion(
  String package,
  String version, {
  Map<String, String>? environment,
}) async {
  final host = pubHost(environment);
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..userAgent = 'dartisan-upgrade';
  try {
    final request = await client.getUrl(
      host.resolve('api/packages/$package/versions/$version'),
    );
    request.headers.set('accept', 'application/vnd.pub.v2+json');
    final response = await request.close().timeout(const Duration(seconds: 10));
    await response.drain<void>();
    return switch (response.statusCode) {
      200 => true,
      404 => false,
      final status => throw HttpException('${host.host} answered $status.'),
    };
  } finally {
    client.close(force: true);
  }
}

/// The latest version of `daravel` on [pubHost].
Future<String> pubDevLatest({Map<String, String>? environment}) async {
  final host = pubHost(environment);
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final request = await client.getUrl(host.resolve('api/packages/daravel'));
    request.headers.set('accept', 'application/vnd.pub.v2+json');
    final response = await request.close().timeout(const Duration(seconds: 10));
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode != 200) {
      throw HttpException('${host.host} answered ${response.statusCode}.');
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
/// and `dev_dependencies` to [version], whether it is written on one line
/// or as a map with `version:` (inline or over several lines). It keeps
/// the kind of constraint: one that pub reads as a single version
/// (`1.28.1`, also `>=1.28.1 <=1.28.1`) becomes `version`, anything else
/// (a caret, a range, `any`) becomes `^version`. It reads the YAML and replaces only
/// the text of each constraint, inside its quotes when it has them, so
/// comments, quoting and line endings stay as they were. What it cannot
/// change safely is listed in `local` and left alone: a package from
/// `git:`, `path:` or an SDK, a node shared through an anchor and an
/// alias, a block scalar, and `dependency_overrides`. A package without a
/// constraint (`daravel:`) keeps none, and a pubspec that is not valid
/// YAML comes back as it was.
ConstraintRewrite rewriteConstraints(String pubspec, String version) =>
    _rewriteConstraints(pubspec, version).rewrite;

/// [rewriteConstraints], with, for each entry of `updated`, whether pub
/// reads its constraint as one version, so that it stays pinned.
({ConstraintRewrite rewrite, List<bool> pinned}) _rewriteConstraints(
  String pubspec,
  String version,
) {
  final updated = <String>[];
  final local = <String>[];
  final pinned = <bool>[];
  // A byte order mark is not part of the YAML: spans count from after it.
  final bom = pubspec.startsWith('\uFEFF') ? 1 : 0;
  final YamlNode root;
  try {
    root = loadYamlNode(pubspec.substring(bom));
  } on YamlException {
    return (
      rewrite: (pubspec: pubspec, updated: updated, local: local),
      pinned: pinned,
    );
  }
  // A node reached twice is written once and shared through an alias:
  // changing its text would change every place that uses it.
  final seen = Set<YamlNode>.identity();
  final shared = Set<YamlNode>.identity();
  void walk(YamlNode node) {
    if (!seen.add(node)) {
      shared.add(node);
      return;
    }
    if (node is YamlMap) {
      for (final MapEntry(:key, :value) in node.nodes.entries) {
        walk(key as YamlNode);
        walk(value);
      }
    } else if (node is YamlList) {
      node.nodes.forEach(walk);
    }
  }

  walk(root);
  final edits = <({int start, int end, String text})>[];
  if (root is YamlMap) {
    for (final section in const ['dependencies', 'dev_dependencies']) {
      final dependencies = root.nodes[section];
      if (dependencies is! YamlMap) {
        continue;
      }
      if (shared.contains(dependencies)) {
        // Shared with another section through an alias: named, not changed.
        for (final key in dependencies.keys) {
          if (key is String && daravelPackages.contains(key)) {
            local.add(key);
          }
        }
        continue;
      }
      for (final MapEntry(:key, :value) in dependencies.nodes.entries) {
        final name = (key as YamlNode).value;
        if (name is! String || !daravelPackages.contains(name)) {
          continue;
        }
        YamlNode? constraint = value;
        if (value is YamlMap) {
          if (shared.contains(value) ||
              value.containsKey('path') ||
              value.containsKey('git') ||
              value.containsKey('sdk')) {
            local.add(name);
            continue;
          }
          constraint = value.nodes['version'];
        }
        if (constraint is! YamlScalar || constraint.value == null) {
          continue;
        }
        if (shared.contains(constraint) ||
            constraint.style == ScalarStyle.LITERAL ||
            constraint.style == ScalarStyle.FOLDED) {
          local.add(name);
          continue;
        }
        // An exact pin stays exact: an application that keeps pubspec.lock
        // out of git relies on it to deploy the version it tested.
        final exact = _isExactVersion('${constraint.value}');
        // Inside the quotes: text right after a closing quote (`"1.2.3"#x`)
        // stays outside the scalar.
        final quote = switch (constraint.style) {
          ScalarStyle.SINGLE_QUOTED => "'",
          ScalarStyle.DOUBLE_QUOTED => '"',
          _ => '',
        };
        edits.add((
          start: bom + constraint.span.start.offset,
          end: bom + constraint.span.end.offset,
          text: '$quote${exact ? version : '^$version'}$quote',
        ));
        updated.add(name);
        pinned.add(exact);
      }
    }
  }
  edits.sort((a, b) => b.start.compareTo(a.start));
  var result = pubspec;
  for (final edit in edits) {
    result = result.replaceRange(edit.start, edit.end, edit.text);
  }
  return (
    rewrite: (pubspec: result, updated: updated, local: local),
    pinned: pinned,
  );
}

/// Whether [constraint] allows one version only, as pub reads it
/// (`1.28.1`, `1.29.0-rc.3`, `>=1.28.1 <=1.28.1`).
bool _isExactVersion(String constraint) {
  try {
    return VersionConstraint.parse(constraint.trim()) is Version;
  } on FormatException {
    return false;
  } on ArgumentError {
    // A part too large to step past (`^9223372036854775807.0.0`).
    return false;
  }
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

  /// What the messages call [pubHost].
  static String get _host {
    try {
      return pubHost().host;
    } on FormatException {
      return 'PUB_HOSTED_URL';
    }
  }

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
        'Could not read the latest version from $_host ($error). '
        'Pass --to=<version> to choose one.',
      );
      return 1;
    }
    // What pub takes as a version: build metadata (`1.29.0+build`) and a
    // hyphen in a pre-release (`1.29.0-beta-1`) are, `_` and an empty
    // identifier (`1.29.0-rc_1`, `1.29.0-rc.`) are not.
    try {
      Version.parse(target);
    } on FormatException {
      stderr.writeln('"$target" is not a version such as 1.9.0.');
      return 64;
    }
    stdout.writeln('Installed: ${current ?? 'unknown'}   Latest: $target');
    if (argResults!['check'] as bool) {
      return 0;
    }

    // The bytes as they were, to put back exactly if pub fails.
    final originalBytes = pubspecFile.readAsBytesSync();
    // utf8.decode drops a byte order mark: keep it in the text, so the
    // file written back has it too.
    final bom =
        originalBytes.length >= 3 &&
        originalBytes[0] == 0xEF &&
        originalBytes[1] == 0xBB &&
        originalBytes[2] == 0xBF;
    final original =
        '${bom ? '\uFEFF' : ''}${utf8.decode(bom ? originalBytes.sublist(3) : originalBytes)}';
    final (:rewrite, :pinned) = _rewriteConstraints(original, target);
    // A package can be in both sections: each name is said once a line.
    final carets = {
      for (var i = 0; i < pinned.length; i++)
        if (!pinned[i]) rewrite.updated[i],
    };
    final exact = {
      for (var i = 0; i < pinned.length; i++)
        if (pinned[i]) rewrite.updated[i],
    };
    if (rewrite.local.isNotEmpty) {
      stdout.writeln(
        'Not changed (git, a path, an alias or a block scalar): '
        '${rewrite.local.join(', ')}.',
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
          throw TimeoutException('$_host did not answer', checkDeadline);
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
        'Could not ask $_host which packages are at $target ($error); '
        'nothing changed.',
      );
      return 1;
    }
    if (missing.isNotEmpty) {
      stderr.writeln(
        'Not on $_host at $target yet: ${missing.join(', ')}. A release '
        'reaches pub.dev package by package; try again later. Nothing '
        'changed.',
      );
      return 1;
    }
    final lockBytes = lock?.readAsBytesSync();
    if (rewrite.updated.isNotEmpty) {
      pubspecFile.writeAsStringSync(rewrite.pubspec);
      if (carets.isNotEmpty) {
        stdout.writeln('pubspec.yaml: ${carets.join(', ')} → ^$target');
      }
      if (exact.isNotEmpty) {
        stdout.writeln(
          'pubspec.yaml: ${exact.join(', ')} → $target '
          '(pinned exactly, as before)',
        );
      }
    }
    if (argResults!['get'] as bool) {
      // Leave the project as it was, not half moved.
      void restore() {
        pubspecFile.writeAsBytesSync(originalBytes);
        if (lock != null && lockBytes != null) {
          lock.writeAsBytesSync(lockBytes);
        }
        stderr.writeln(
          '`dart pub upgrade` failed; pubspec.yaml'
          '${lock != null ? ' and pubspec.lock' : ''} restored.',
        );
      }

      final int code;
      try {
        code = await _dart(['pub', 'upgrade'], workingDirectory: root);
      } catch (_) {
        restore();
        rethrow;
      }
      if (code != 0) {
        restore();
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
/// also counts queries waiting for a pooled connection), a Dart file that
/// names an API or a command 1.31 removed when the move crosses 1.31, the
/// files that register singletons when it crosses 1.33, those whose SQL may end
/// a transaction when it crosses 1.34, those that empty a table with
/// `truncate()`, the migrations whose keys were passed over and the scripts
/// with `migrate:rollback --step` when it crosses 1.37, the queued mailables
/// that name their queue, what runs `dartisan down` and what sets up a server
/// with a launcher when it crosses 1.38, and a test under `test/` that names [from] beside `daravelVersion`
/// (it may pin it) when [to] is another version.
///
/// The notes are advice after an upgrade that is done: a file it cannot
/// read or parse is left out, and links are not followed, into `test/` or
/// any other directory.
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

  /// Whether [version] is of 1.[release] or later, a pre-release of it
  /// included.
  bool reaches(String version, int release) {
    final numbers = RegExp(r'^(\d+)\.(\d+)\.').firstMatch(version);
    // A number too large for an int is a later version too.
    final major = int.tryParse(numbers?.group(1) ?? '0');
    final minor = int.tryParse(numbers?.group(2) ?? '0');
    return major == null ||
        major > 1 ||
        (major == 1 && (minor == null || minor >= release));
  }

  if (reaches(to, 29)) {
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
  if (reaches(to, 31) && (from == null || !reaches(from, 31))) {
    for (final file in _dartFiles(root)) {
      final String text;
      try {
        text = file.readAsStringSync();
      } on Exception {
        continue;
      }
      for (final (pattern, note) in _removedIn131) {
        if (pattern.hasMatch(text)) {
          notes.add('${p.relative(file.path, from: root)}: $note');
        }
      }
    }
  }
  final testsPath = p.join(root, 'test');
  if (reaches(to, 33) && (from == null || !reaches(from, 33))) {
    final singletons = <String>[];
    for (final file in _dartFiles(root)) {
      try {
        if (!p.isWithin(testsPath, file.path) &&
            _singleton.hasMatch(file.readAsStringSync())) {
          singletons.add(p.relative(file.path, from: root));
        }
      } on Exception {
        continue;
      }
    }
    if (singletons.isNotEmpty) {
      notes.add(
        '${(singletons..sort()).join(', ')}: registers singletons. One that '
        'takes what belongs to a request (a scoped service, the user, '
        'Request.current) is an error from 1.33 on: `dartisan doctor` names '
        'each, with its line.',
      );
    }
  }
  if (reaches(to, 34) && (from == null || !reaches(from, 34))) {
    final ends = <String>[];
    for (final file in _dartFiles(root)) {
      try {
        if (!p.isWithin(testsPath, file.path) &&
            // A migration may end its transaction, as before.
            p.basename(p.dirname(file.path)) != 'migrations' &&
            _transactionEnd.hasMatch(file.readAsStringSync())) {
          ends.add(p.relative(file.path, from: root));
        }
      } on Exception {
        continue;
      }
    }
    if (ends.isNotEmpty) {
      notes.add(
        '${(ends..sort()).join(', ')}: may end a transaction with SQL '
        '(COMMIT, ROLLBACK, or a CALL or EXECUTE that does). In the body of '
        'DB.transaction a ROLLBACK is a StateError from 1.34 on, no longer a '
        'success: throw in the body to roll back.',
      );
    }
  }
  if (reaches(to, 37) && (from == null || !reaches(from, 37))) {
    final truncates = <String>[];
    final keys = <String>[];
    for (final file in _dartFiles(root)) {
      try {
        if (p.isWithin(testsPath, file.path)) {
          continue;
        }
        final text = file.readAsStringSync();
        final path = p.relative(file.path, from: root);
        if (_truncate.hasMatch(text)) {
          truncates.add(path);
        }
        if (p.basename(p.dirname(file.path)) == 'migrations' &&
            _keyPassedOver.hasMatch(text)) {
          keys.add(path);
        }
      } on Exception {
        continue;
      }
    }
    if (truncates.isNotEmpty) {
      notes.add(
        '${(truncates..sort()).join(', ')}: calls truncate(). On PostgreSQL it '
        'emptied the tables that refer to this one as well; from 1.37 on it is '
        'refused for such a table. Write truncate(cascade: true) where they '
        'are meant too.',
      );
    }
    if (keys.isNotEmpty) {
      notes.add(
        '${(keys..sort()).join(', ')}: may name a key that was not made before '
        '1.37 (.unique().change(), .index().change(), table.primary([...]) in '
        'schema.table). `dartisan schema:diff` names those that the database '
        'lacks: make them in a new migration.',
      );
    }
    final steps = _naming(root, _scripts(root), _rollbackSteps.hasMatch);
    if (steps.isNotEmpty) {
      notes.add(
        '${steps.join(', ')}: runs `migrate:rollback --step`. From 1.37 on it '
        'takes back that many migrations, as in Laravel, and no longer that '
        'many batches.',
      );
    }
  }
  if (reaches(to, 38) && (from == null || !reaches(from, 38))) {
    final mails = _naming(root, _dartFiles(root), _namesItsQueue);
    if (mails.isNotEmpty) {
      notes.add(
        '${mails.join(', ')}: a queued mailable with a queue, a connection or a '
        'delay of its own. Mail.to(...).queue(mail) and .later(...) go by it '
        'from 1.38 on, as send did: see that a worker takes that queue '
        '(`queue:work --queue=default,mail`), or the mail is not sent.',
      );
    }
    final scripts = _scripts(root);
    final downs = _naming(root, [
      ..._dartFiles(root),
      ...scripts,
    ], _down.hasMatch);
    if (downs.isNotEmpty) {
      notes.add(
        '${downs.join(', ')}: runs `dartisan down`. From 1.38 on it holds the '
        'queue workers and the scheduler too: a `queue:work '
        '--stop-when-empty` behind it ends without a job. What has to go on '
        'needs `queue:work --force`, or evenInMaintenanceMode() on the task.',
      );
    }
    final launchers = _naming(root, scripts, _launcher.hasMatch);
    if (launchers.isNotEmpty) {
      notes.add(
        '${launchers.join(', ')}: a server with APP_PROCESSES above 1 or '
        'SERVER_SWAP=true. From 1.38 on a second one beside it ends after 2 '
        'seconds: a script stops the old server before it starts the new one, '
        'or uses `serve:swap`.',
      );
    }
  }
  if (from != null &&
      from != to &&
      FileSystemEntity.isDirectorySync(testsPath) &&
      !FileSystemEntity.isLinkSync(testsPath)) {
    final files = _dartFiles(testsPath);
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

/// Those of [files] outside `test/` whose text [names] it, by their path
/// from [root]. One of a megabyte or more is a program or data, not a source.
List<String> _naming(
  String root,
  List<File> files,
  bool Function(String text) names,
) {
  final found = <String>[];
  for (final file in files) {
    try {
      if (!p.isWithin(p.join(root, 'test'), file.path) &&
          file.lengthSync() < 1 << 20 &&
          names(file.readAsStringSync())) {
        found.add(p.relative(file.path, from: root));
      }
    } on Exception {
      continue; // Unreadable, or no text.
    }
  }
  return found..sort();
}

/// Whether [text] declares a mailable that is queued by itself and names its
/// `queue`, `connection` or `delay`. A notification went by them before.
bool _namesItsQueue(String text) => _queuedClass.allMatches(text).any((match) {
  final end = text.indexOf('\n}', match.end);
  return _ownQueue.hasMatch(
    text.substring(match.end, end < 0 ? text.length : end),
  );
});

final RegExp _queuedClass = RegExp(
  r'\bclass\s+\w+[^{};]*?\bextends\s+(?!Notification\b)[^{]*\bShouldQueue\b'
  r'[^{]*\{',
);

/// A getter, or a field: one with less than the indent of a method's body.
final RegExp _ownQueue = RegExp(
  r'\b(?:get|final\s+(?:String|Duration)\??)\s+(?:queue|connection|delay)\b|'
  r'^[ \t]{0,3}(?:@\w+\s+)*(?:late\s+)?(?:(?:final|var)\s+)?'
  r'(?!(?:static|const|return)\b)(?:[\w.<>]+\??\s+)?'
  r'(?:queue|connection|delay)\s*[=;]',
  multiLine: true,
);

/// `migrate:rollback` with a number of steps.
final RegExp _rollbackSteps = RegExp(r'\bmigrate:rollback\b[^\n;&|]*--step\b');

/// `dartisan down` in a script, or `schedule.command('down')`.
final RegExp _down = RegExp(
  r'''\bdartisan(?:\.dart)?["']?[\s,]+["']?down\b|'''
  r'''\bcommand\(\s*["']down\b''',
);

/// `APP_PROCESSES` above 1, `SERVER_SWAP=true` or `--processes` above 1, also as
/// Kubernetes has a variable (`name:` and `value:`); not in a comment.
final RegExp _launcher = RegExp(
  r'''^(?![^\S\r\n]*(?:#|//)).*?(?:\bAPP_PROCESSES["']?(?:\s*[=:]|\s+value:)|'''
  r'''--processes["']?[=,\s])\s*["']?(?:[2-9]|[1-9]\d)|'''
  r'''^(?![^\S\r\n]*(?:#|//)).*?\bSERVER_SWAP["']?(?:\s*[=:]|\s+value:)\s*["']?true\b''',
  multiLine: true,
  caseSensitive: false,
);

/// A singleton that the project registers.
final RegExp _singleton = RegExp(r'\.singleton\s*[<(]');

/// SQL in a Dart file that ends a transaction, or may: `COMMIT`, `ROLLBACK`
/// (not `ROLLBACK TO`), `ABORT` and `END` where a statement begins, and
/// `CALL` and `EXECUTE`, whose end no text shows. Neither the `END` of a `CASE`
/// nor a name such as `json['end']`.
final RegExp _transactionEnd = RegExp(
  r'''(?:(?:['"]|;|^)\s*(?:commit|rollback|abort)|(?:\(\s*['"]|;\s*)end)'''
  r'''(?=\s*(?:;|$|and\s+(?:no\s+)?chain\b|'''
  r'''(?:work|transaction)\b(?!\s+to\b)|['"](?!\s*[:\]])))'''
  r'''|(?:['"]|;|^)\s*(?:call\s+[\w.`]+\s*[(;]|'''
  r'''execute\s+(?:immediate\b|[\w`]+\s*(?:;|$|using\b|['"])))''',
  caseSensitive: false,
  multiLine: true,
);

/// A `truncate()` of a query that does not name `cascade`.
final RegExp _truncate = RegExp(r'\.truncate\(\s*\)');

/// A key that a migration of an existing table names, and that was passed over
/// before 1.37: on a column that ends in `change()`, or a `primary([...])` in
/// `schema.table`.
final RegExp _keyPassedOver = RegExp(
  r'\.(?:unique|index|primary)\(\)(?:\s*\.\w+\([^()]*\))*\s*\.change\('
  r'|\.table\((?:(?!\.create\()[^])*?\.primary\(\s*\[',
);

/// What 1.31 removed, as a Dart file names it, and what to do about it.
/// Only names no application is likely to have of its own; the analyzer
/// finds the rest.
final List<(RegExp, String)> _removedIn131 = [
  (
    RegExp(r'\bAuthManager\([^;]*\bonWarning\s*:'),
    'may pass onWarning: to AuthManager, which 1.31 removed; '
        '`dart fix --apply` drops the argument.',
  ),
  (
    RegExp(r'\bAuthScope\s*\.\s*state\(\)\s*\.{1,2}\s*token\b'),
    'AuthState.token is removed in 1.31; ask the guard '
        '(TokenGuard.currentAccessToken, JwtGuard.claims), or use '
        'setToken(name, token) and tokenOf(name).',
  ),
  (
    RegExp(r'\bDistinctRule\s*\.\s*distinctKeyDepth\b'),
    'DistinctRule.distinctKeyDepth is removed in 1.31; nothing read it.',
  ),
  (
    RegExp(r'\bmcpRefusedCommands\b'),
    'mcpRefusedCommands is removed in 1.31; `dart fix --apply` writes '
        'mcpNeverOffered, but not behind an import prefix or in a `show`.',
  ),
  (
    RegExp(r'\bmcpProductionRefused\b'),
    'mcpProductionRefused is removed in 1.31; use '
        'mcpProductionOnlyInTerminal, which names more commands.',
  ),
  (
    RegExp(
      r'\b(?:DaragicExportCommand|buildDam|damLock|damSections|'
      r'damUnsupported|damVersion)\b|\bdaragic:export\b',
    ),
    '`dartisan daragic:export` and its library are removed in 1.31; the '
        '`routes`, `schema` and `models` tools of `dartisan mcp:serve` '
        'answer the same questions.',
  ),
  (
    RegExp(
      r'\bQueueLockKeys\s*\.\s*(?:legacyKeys|legacyWindow|legacyTtl|'
      r'legacyUnique|legacyOverlap|legacyDebounce|uniqueKeysOf)\b|'
      r'\bJobProcessor\s*\.\s*legacyDebounceKey\b',
    ),
    'the lock names of 1.27 and earlier (QueueLockKeys.legacy*, uniqueKeysOf, '
        'JobProcessor.legacyDebounceKey) are removed in 1.31; '
        'QueueLockKeys.unique, overlap and debounce build the names in use.',
  ),
  (
    RegExp(r'\btypedef Page<T> = ApiPage<T>;'),
    'the client `dartisan client:flutter` writes from 1.31 on has no Page; '
        'use ApiPage.',
  ),
];

/// The Dart files under [path], by path. Links are not followed, and
/// hidden directories, `build`, `node_modules` and a pub cache hold no
/// source of the project.
List<File> _dartFiles(String path) =>
    _files(path, (name) => name.endsWith('.dart'));

/// What deploys and starts the application at [root], by path: shell scripts,
/// CI and container files, units and `.env` files.
List<File> _scripts(String root) => _files(
  root,
  (name) =>
      _scriptName.hasMatch(name) ||
      name.startsWith('.env') && !name.endsWith('.encrypted'),
  hidden: const {'.github', '.gitlab', '.gitea', '.forgejo', '.circleci'},
);

/// Also a name without a dot (`Makefile`, `Procfile`, `deploy`).
final RegExp _scriptName = RegExp(
  r'^[^.]+$|\.(?:sh|bash|zsh|ps1|cmd|bat|ya?ml|toml|service|conf|mk)$|'
  r'^(?:Docker|Container)file\.|\.dockerfile$',
  caseSensitive: false,
);

/// The files under [path] whose name [takes] takes, as [_dartFiles] walks
/// them; the [hidden] directories are entered too. An `.env` that is a link is
/// read: a deploy often shares one.
List<File> _files(
  String path,
  bool Function(String name) takes, {
  Set<String> hidden = const {},
}) {
  // Directory by directory, so one it cannot list leaves the others.
  final files = <File>[];
  final directories = [Directory(path)];
  while (directories.isNotEmpty) {
    final directory = directories.removeLast();
    final List<FileSystemEntity> entries;
    try {
      // CI often sets PUB_CACHE to a directory of the project.
      if (Directory(p.join(directory.path, 'hosted', 'pub.dev')).existsSync()) {
        continue;
      }
      entries = directory.listSync(followLinks: false);
    } on FileSystemException {
      continue;
    }
    for (final entry in entries) {
      if (entry is Directory) {
        final name = p.basename(entry.path);
        if ((!name.startsWith('.') || hidden.contains(name)) &&
            name != 'build' &&
            name != 'node_modules') {
          directories.add(entry);
        }
      } else if ((entry is File ||
              entry is Link && p.basename(entry.path).startsWith('.env')) &&
          takes(p.basename(entry.path)) &&
          // Listed as a File too, a named pipe or a socket would block
          // the read of the file.
          FileSystemEntity.typeSync(entry.path, followLinks: entry is Link) ==
              FileSystemEntityType.file) {
        files.add(File(entry.path));
      }
    }
  }
  return files..sort((a, b) => a.path.compareTo(b.path));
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
