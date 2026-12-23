import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../dartisan_cli.dart';
import 'api_breaking.dart';

typedef _Json = Map<String, Object?>;

/// Why there is no comparison: exit code 2.
final class _NotCompared implements Exception {
  const _NotCompared(this.message);
  final String message;
}

/// How long each program of the old version may run. `dart pub get` and the
/// first compilation can take minutes on a CI machine.
@visibleForTesting
Duration apiBreakingLimit = const Duration(minutes: 10);

/// `api:breaking --against=<ref or file> [--allow=<file>] [--strict] [--json]`:
/// what breaks a client built for an older version of the API.
///
/// The old OpenAPI document is a file, the `openapi.json` committed at the
/// git ref, or else what the application of that ref generates in a
/// temporary worktree. Exit code 0: nothing breaks; 1: something does (with
/// `--strict`, a warning or an unknown too); 2: it could not compare.
final class ApiBreakingCommand extends DaravelCommand {
  /// The `dartisan api:breaking` command.
  ApiBreakingCommand(super.createApp) {
    argParser
      ..addOption(
        'against',
        help:
            'The old API: a git ref (v1.2.0) or an OpenAPI JSON file. Give '
            'only a ref you trust, never the branch of a stranger\'s pull '
            'request in CI: without an openapi.json committed there, its '
            'code runs, with a copy of your .env files.',
      )
      ..addOption(
        'allow',
        help: 'Accepted findings, as printed, each under a `# reason` line.',
      )
      ..addFlag('strict', negatable: false, help: 'Exit 1 on any finding.')
      ..addFlag('json', negatable: false, help: 'Print the result as JSON.');
  }

  @override
  String get name => 'api:breaking';

  @override
  String get description =>
      'List the API changes that break clients of an older version (exit 1 '
      'when there are any, 2 when it could not compare).';

  @override
  Future<int> run() async {
    final against = argResults!['against'] as String? ?? '';
    if (against.isEmpty) {
      usageException('Give --against=<git ref> or --against=<file.json>.');
    }
    try {
      return await _compare(against, argResults!['allow'] as String?);
    } on _NotCompared catch (error) {
      stderr.writeln('api:breaking: ${error.message}');
    } on ProcessException catch (error) {
      stderr.writeln('api:breaking: ${error.executable} could not be started.');
    } on FileSystemException catch (error) {
      stderr.writeln('api:breaking: ${error.message}: ${error.path}');
    }
    return 2;
  }

  Future<int> _compare(String against, String? allow) async {
    late final String root;
    late final _Json now;
    try {
      await withApp((app) {
        root = app.basePath;
        now = jsonDecode(jsonEncode(buildOpenApi(app.router.routes))) as _Json;
        return 0;
      });
    } on Object catch (error) {
      throw _NotCompared('the application did not boot: $error');
    }
    final reasons = allow == null
        ? const <String, String>{}
        : _reasons(allow, _read(File(p.join(root, allow)), allow));
    final file = File(p.join(root, against));
    final (old, source) = file.existsSync()
        ? _document(_read(file, against), 'the file $against')
        : await _Checkout(root, against).document();

    final ({List<ApiFinding> findings, List<String> unseen}) result;
    try {
      result = compareApis(old, now);
    } on FormatException catch (error) {
      throw _NotCompared(
        'one of the two documents is malformed: ${error.message}',
      );
    }
    final (:findings, :unseen) = result;
    final left = findings.where((f) => !reasons.containsKey(f.key)).toList();
    final failed =
        left.any((f) => f.risk == .breaking) ||
        argResults!['strict'] == true && left.isNotEmpty;
    if (argResults!['json'] == true) {
      final json = {
        'against': source,
        'failed': failed,
        'findings': [
          for (final f in findings)
            {
              'risk': f.risk.name,
              'method': f.method,
              'path': f.path,
              'action': f.action,
              'message': f.message,
              'accepted': reasons[f.key],
            },
        ],
        'unseen': unseen,
      };
      stdout.writeln(const JsonEncoder.withIndent('  ').convert(json));
      return failed ? 1 : 0;
    }
    left.forEach(stdout.writeln);
    final counts = [
      for (final risk in ApiRisk.values)
        '${left.where((f) => f.risk == risk).length} ${risk.name}',
      if (allow != null) '${findings.length - left.length} accepted in $allow',
    ];
    stdout.writeln('${counts.join(', ')} (against $source)');
    final requests = unseen.where((u) => u.endsWith('request body')).length;
    final responses = unseen.length - requests;
    final silent = [
      if (responses > 0)
        '$responses response${responses == 1 ? ' declares' : 's declare'} '
            'no body',
      if (requests > 0)
        '$requests request${requests == 1 ? ' declares' : 's declare'} no rules',
    ];
    if (silent.isNotEmpty) {
      stdout.writeln('${silent.join(', ')}; a change there is not seen');
    }
    return failed ? 1 : 0;
  }

  static final RegExp _finding = RegExp(
    r'^(?:(?:BREAKING|WARNING|UNKNOWN) )?([A-Z]+ \S+)(?: \([^)]*\))?(: .+)$',
  );

  /// The reason of each accepted finding (its [ApiFinding.key]) in [text]:
  /// the `#` lines above it, which count up to the next empty line.
  static Map<String, String> _reasons(String file, String text) {
    final reasons = <String, String>{};
    var reason = '';
    var used = false;
    for (final (index, raw) in const LineSplitter().convert(text).indexed) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) {
        final more = line.replaceFirst('#', '').trim();
        reason = line.isEmpty || used ? more : '$reason $more'.trim();
        used = false;
        continue;
      }
      final match = _finding.firstMatch(line);
      if (match == null || reason.isEmpty) {
        final why = match == null ? 'not a finding as printed' : 'no reason';
        throw _NotCompared('$file, line ${index + 1}: $why.');
      }
      reasons['${match[1]}${match[2]}'] = reason;
      used = true;
    }
    return reasons;
  }
}

String _read(File file, String name) {
  try {
    return file.readAsStringSync();
  } on FileSystemException {
    throw _NotCompared('$name cannot be read.');
  }
}

/// The OpenAPI document in [text], and [source], which names it.
(_Json, String) _document(String text, String source) {
  Object? document;
  try {
    document = jsonDecode(text);
  } on FormatException {
    // Not its message, which quotes the file.
  }
  if (document case {'openapi': final String version, 'paths': _Json()}
      when version.startsWith('3.')) {
    return (document as _Json, source);
  }
  throw _NotCompared('$source is not an OpenAPI 3 document in JSON.');
}

/// The project at [root] as the git ref [ref] has it.
final class _Checkout {
  _Checkout(this.root, this.ref);

  final String root;
  final String ref;
  Process? _running;
  Timer? _force;
  bool _stopped = false;

  static final RegExp _sha = RegExp(r'^[0-9a-f]{40,}$');

  Future<ProcessResult> _git(List<String> args) => Process.run(
    'git',
    args,
    workingDirectory: root,
    stdoutEncoding: const Utf8Codec(allowMalformed: true),
  );

  Future<(_Json, String)> document() async {
    final parsed = await _git(['rev-parse', '-q', '--verify', '$ref^{commit}']);
    final commit = '${parsed.stdout}'.trim();
    // git also resolves `^v1`, to `^3f32102…`.
    if (parsed.exitCode != 0 || !_sha.hasMatch(commit)) {
      throw _NotCompared(await _missing());
    }
    final at = '$ref, ${commit.substring(0, 7)}';
    final committed = await _git(['show', '$commit:./openapi.json']);
    return committed.exitCode == 0
        ? _document('${committed.stdout}', 'openapi.json committed at $at')
        : _document(
            await _generated(commit),
            'the document generated from $at',
          );
  }

  Future<String> _missing() async {
    final shallow = await _git(['rev-parse', '--is-shallow-repository']);
    if (shallow.exitCode != 0) {
      return '"$ref" is not a file, and git says ${shallow.stderr}'.trim();
    }
    final missing = '"$ref" is neither a file nor a commit of this repository';
    if ('${shallow.stdout}'.trim() != 'true') {
      return '$missing. For a tag made elsewhere: git fetch --tags';
    }
    return '$missing, which is a shallow clone. Fetch a tag with\n'
        '  git fetch --depth=1 origin tag $ref\n'
        'and anything else with\n'
        '  git fetch --unshallow --tags';
  }

  /// What `openapi:generate` of [commit] writes in a temporary worktree.
  /// That is code of [commit], with a copy of the `.env` files. The worktree
  /// is removed also after an error or a stop signal, not when this process
  /// is killed; [_remove] names one that cannot be.
  Future<String> _generated(String commit) async {
    final inside = await _git(['rev-parse', '--show-prefix']);
    final signals = [
      for (final signal in <ProcessSignal>[
        .sigint,
        if (!Platform.isWindows) ...[.sigterm, .sighup],
      ])
        signal.watch().listen((_) {
          _stopped = true;
          _end(_running);
        }),
    ];
    Directory? box;
    try {
      // Made with mode 0700.
      box = Directory.systemTemp.createTempSync('api_breaking_');
      final tree = p.join(box.path, 'tree');
      await _run('git worktree add', root, 'git', [
        // Without the project's post-checkout hook.
        '-c', 'core.hooksPath=${p.join(box.path, 'none')}', //
        'worktree', 'add', '--detach', '--quiet', tree, commit,
      ]);
      final app = p.normalize(p.join(tree, '${inside.stdout}'.trim()));
      if (!File(p.join(app, 'bin', 'dartisan.dart')).existsSync()) {
        throw _NotCompared('there is no bin/dartisan.dart at $ref.');
      }
      await _run('dart pub get', app, dartExecutable(), ['pub', 'get']);
      // After it, so that what the programs above print can be shown.
      for (final file in Directory(root).listSync().whereType<File>()) {
        final name = p.basename(file.path);
        if (name == '.env' || name.startsWith('.env.')) {
          file.copySync(p.join(app, name));
        }
      }
      const generate = ['run', 'bin/dartisan.dart', 'openapi:generate'];
      final command = 'dart ${generate.join(' ')}';
      await _run(command, app, dartExecutable(), generate, secret: true);
      return _read(
        File(p.join(app, 'openapi.json')),
        'the openapi.json of `$command` at $ref',
      );
    } finally {
      if (box != null) {
        await _remove(box, p.join(box.path, 'tree'));
      }
      for (final signal in signals) {
        await signal.cancel();
      }
    }
  }

  /// Asks [process] to end, and makes it when it does not.
  void _end(Process? process) {
    if (process == null) {
      return;
    }
    process.kill();
    _force ??= Timer(
      const Duration(seconds: 5),
      () => process.kill(ProcessSignal.sigkill),
    );
  }

  /// Runs [program], which a stop signal or the time limit ends, and throws
  /// when it fails: with what it wrote to stderr, unless that may hold a
  /// [secret].
  Future<void> _run(
    String name,
    String at,
    String program,
    List<String> args, {
    bool secret = false,
  }) async {
    var code = 0;
    var overdue = false;
    final error = StringBuffer();
    if (!_stopped) {
      final process = _running = await Process.start(
        program,
        args,
        workingDirectory: at,
      );
      if (_stopped) {
        _end(process);
      }
      // A program that asks something gets no answer, and does not wait.
      process.stdin.close().ignore();
      final output = [
        process.stdout.listen(null),
        process.stderr
            .transform(const Utf8Decoder(allowMalformed: true))
            .listen(error.write),
      ];
      final read = [for (final each in output) each.asFuture<void>()].wait;
      final limit = Timer(apiBreakingLimit, () {
        overdue = true;
        _end(process);
      });
      code = await process.exitCode;
      _running = null;
      limit.cancel();
      _force?.cancel();
      _force = null;
      // What it started and left behind can hold the pipes open.
      await read.timeout(const Duration(seconds: 2), onTimeout: () => const []);
      for (final each in output) {
        await each.cancel();
      }
    }
    if (_stopped) {
      throw const _NotCompared('Stopped.');
    }
    if (overdue) {
      throw _NotCompared(
        '`$name` at $ref did not end within ${apiBreakingLimit.inMinutes} '
        'minutes and was stopped. Does it wait for a service that the current '
        '.env names? A document written elsewhere can be given as a file: '
        '--against=<file.json>.',
      );
    }
    if (code != 0) {
      throw _NotCompared(
        '`$name` failed at $ref (exit code $code). '
        '${secret ? 'What it printed can hold values of the .env, so it is not shown: run it in a checkout of $ref.' : '$error'.trim()}',
      );
    }
  }

  Future<void> _remove(Directory box, String tree) async {
    // A second Ctrl-C reaches git too: once more then.
    for (var i = 0; i < 3; i++) {
      final remove = ['worktree', 'remove', '--force', tree];
      if ((await _git(remove)).exitCode == 0) {
        break;
      }
    }
    try {
      box.deleteSync(recursive: true);
    } on FileSystemException {
      stderr.writeln(
        'api:breaking: delete ${box.path} yourself: it could not be removed '
        'and can hold a copy of the .env.',
      );
    }
  }
}
