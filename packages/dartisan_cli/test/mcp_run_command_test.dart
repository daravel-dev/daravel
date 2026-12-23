import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/runner_environment.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

final class CreateNotes extends Migration {
  const CreateNotes();

  @override
  String get name => '2026_01_01_000000_create_notes';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('notes', (t) {
    t.id();
    t.string('text');
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('notes');
}

final class NoteSeeder extends Seeder {
  const NoteSeeder();

  @override
  Future<void> run() => DB.table('notes').insert({'text': 'seeded'});
}

/// A project's own command, with an alias; records each run.
final class ProbeCommand extends Command<int> {
  ProbeCommand() {
    argParser.addFlag('loud', negatable: false);
  }

  static final List<List<String>> runs = [];

  @override
  String get name => 'probe';

  @override
  List<String> get aliases => const ['probe-alias'];

  @override
  String get description => 'Records that it ran.';

  @override
  Future<int> run() async {
    runs.add([name, ...argResults!.arguments]);
    return 0;
  }
}

/// `run_command` decides on the command dartisan's own parser reads, offers
/// a fixed list (more with `mcp:serve --allow-command`), and refuses the
/// rest: global flags in front, `--`, aliases and `migrate --seed` cannot
/// reach a command it would refuse by name.
void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mcp_run_command');
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    ProbeCommand.runs.clear();
  });
  tearDown(() => deleteTempDirectory(root));

  Application project({String env = 'production'}) =>
      Application.configure(basePath: root.path)
          .withEnv({
            'APP_ENV': env,
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': p.join(root.path, 'database.sqlite'),
          })
          .withLogLevel(LogLevel.critical)
          .withMigrations(const [CreateNotes()])
          .withSeeders(const [NoteSeeder()])
          .create();

  DartisanRunner runnerFor(String env) => DartisanRunner(
    () => project(env: env),
    commands: [(_) => ProbeCommand()],
  );

  /// The command line `run_command` handed on.
  final List<List<String>> handed = [];

  Future<McpServer> server({
    String env = 'production',
    bool withRunner = true,
    Set<String> allowed = const {},
    bool execute = false,
  }) async {
    final app = project(env: env);
    await app.boot();
    addTearDown(app.shutdown);
    final runner = runnerFor(env);
    return McpServer(
      app,
      allowWrite: true,
      runner: withRunner ? runner : null,
      allowedCommands: allowed,
      runCommand: (command, arguments) async {
        handed.add([command, ...arguments]);
        if (!execute) {
          return (exitCode: 0, stdout: '', stderr: '');
        }
        // What the child process does with the same command line.
        final code = await IOOverrides.runZoned(
          () => runnerFor(env).execute([command, ...arguments]),
          getCurrentDirectory: () => root,
        );
        return (exitCode: code, stdout: '', stderr: '');
      },
    );
  }

  Future<Object?> run(McpServer s, String command, [List<String>? args]) =>
      s.handle({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'run_command',
          'arguments': {'command': command, 'arguments': ?args},
        },
      });

  /// Whether the call came back as a refusal (a tool error) and handed
  /// nothing on.
  Future<bool> refused(
    McpServer s,
    String command, [
    List<String>? args,
  ]) async {
    final before = handed.length;
    final response = (await run(s, command, args))! as Map<String, Object?>;
    final result = response['result'] as Map<String, Object?>?;
    final error = response['error'] != null || result?['isError'] == true;
    return error && handed.length == before;
  }

  setUp(handed.clear);

  // Each form an earlier version let through, or a neighbour of one.
  final production = <(String, List<String>)>[
    ('--no-color', ['migrate:fresh', '--force']),
    ('--ansi', ['migrate:fresh', '--force']),
    ('--no-color', ['tinker', 'File("x").writeAsStringSync("1")']),
    ('--ansi', ['env:decrypt', '--force']),
    ('-V', ['migrate:fresh']),
    ('--', ['migrate:fresh', '--force']),
    ('migrate', ['--seed', '--force']),
    ('migrate', ['--force', '--seed']),
    ('db:restore', ['backup.sql', '--force']),
    ('db:seed', ['--force']),
    ('migrate:fresh', ['--force']),
    ('queue:clear', ['--force']),
    ('cache:clear', []),
    ('down', []),
    ('tinker', []),
    ('serve', []),
    ('db:transfer', []),
    ('pub:add', ['http']),
    ('self-update', []),
    ('test', []),
    ('route:diff', ['--laravel=../laravel-app']),
    ('security:audit', ['--target=http://192.168.0.1']),
    ('probe', []),
    ('probe-alias', []),
    ('migrate', ['--no-such-option']),
    ('no:such-command', []),
  ];

  for (final (command, args) in production) {
    test('production: "$command ${args.join(' ')}" is refused', () async {
      expect(await refused(await server(), command, args), isTrue);
    });
  }

  test(
    'production: offered commands are handed on as the parser read them',
    () async {
      final s = await server();
      for (final (command, args) in [
        ('make:model', ['Post']),
        ('migrate', ['--force']),
        ('migrate', <String>[]),
        ('route:list', <String>[]),
        ('help', ['migrate:fresh']),
      ]) {
        expect(await refused(s, command, args), isFalse, reason: command);
      }
      expect(handed, [
        ['make:model', '--', 'Post'],
        ['migrate', '--force'],
        ['migrate'],
        ['route:list'],
        ['help', '--', 'migrate:fresh'],
      ]);
    },
  );

  test('outside production: migrate:fresh, db:seed, cache:clear and '
      'migrate --seed are offered; db:transfer and project commands are '
      'not', () async {
    final s = await server(env: 'local');
    for (final command in ['migrate:fresh', 'db:seed', 'cache:clear', 'test']) {
      expect(await refused(s, command), isFalse, reason: command);
    }
    expect(await refused(s, 'migrate', ['--seed']), isFalse);
    expect(await refused(s, '--no-color', ['migrate:fresh']), isTrue);
    expect(await refused(s, 'db:transfer'), isTrue);
    expect(await refused(s, 'probe'), isTrue);
  });

  test(
    '--allow-command opens a project command, under its alias too, but '
    'not a long-running one or, in production, one that changes data',
    () async {
      final local = await server(
        env: 'local',
        allowed: {'probe', 'tinker', 'db:restore', 'schema:diff'},
      );
      expect(await refused(local, 'schema:diff'), isFalse);
      expect(await refused(local, 'probe', ['--loud']), isFalse);
      expect(await refused(local, 'probe-alias'), isFalse);
      expect(await refused(local, 'db:restore'), isFalse);
      expect(await refused(local, 'tinker'), isTrue);

      final prod = await server(
        allowed: {
          'probe',
          'db:restore',
          'migrate:fresh',
          'queue:prune-batches',
          'queue:prune-failed',
          // It creates a database on the server it compares with.
          'schema:diff',
        },
      );
      expect(await refused(prod, 'schema:diff'), isTrue);
      expect(await refused(prod, 'probe'), isFalse);
      expect(await refused(prod, 'db:restore', ['--force']), isTrue);
      expect(await refused(prod, 'migrate:fresh', ['--force']), isTrue);
      expect(await refused(prod, 'queue:prune-batches'), isTrue);
      expect(await refused(prod, 'queue:prune-failed', ['--hours=1']), isTrue);
    },
  );

  test('options that take an offered command outside the project are '
      'refused; paths inside it are handed on', () async {
    final s = await server(env: 'local');
    final outside = p.join(p.dirname(root.path), 'elsewhere.json');
    for (final (command, args) in [
      ('route:diff', ['--laravel=.']),
      ('route:diff', ['--laravel-json=../routes.json']),
      ('route:diff', ['--laravel-json=$outside']),
      ('openapi:generate', ['--output=../openapi.json']),
      ('openapi:generate', ['--output=$outside']),
      ('openapi:generate', ['--output=docs/../../openapi.json']),
      ('security:audit', ['--target=https://example.com']),
      ('security:audit', ['--output=../report.json']),
    ]) {
      expect(await refused(s, command, args), isTrue, reason: '$args');
    }
    for (final (command, args) in [
      ('route:diff', ['--laravel-json=routes.json']),
      ('openapi:generate', ['--output=docs/openapi.json']),
      ('openapi:generate', <String>[]),
      ('security:audit', ['--output=build/report.json']),
      ('security:audit', <String>[]),
    ]) {
      expect(await refused(s, command, args), isFalse, reason: '$args');
    }
  });

  test('without the runner, run_command refuses every command', () async {
    final s = await server(env: 'local', withRunner: false);
    expect(await refused(s, 'make:model', ['Post']), isTrue);
    expect(await refused(s, 'about'), isTrue);
  });

  test('the tool description lists what is offered here', () async {
    final s = await server(allowed: {'probe'});
    final response = (await s.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/list',
    }))!;
    final tools = (response['result']! as Map)['tools'] as List<Object?>;
    final description =
        (tools.firstWhere((t) => (t! as Map)['name'] == 'run_command')!
                as Map)['description']!
            as String;
    expect(description, contains('make:*'));
    expect(description, contains('probe'));
    expect(description, contains('migrate'));
    expect(description, isNot(contains('migrate:fresh')));
  });

  group('end to end, with the command line dartisan really runs', () {
    Future<List<String>> tables() async {
      final app = project();
      await app.boot();
      try {
        return await app.run(
          () async => [
            for (final row in await DB.select(
              "SELECT name FROM sqlite_master WHERE type = 'table' "
              "AND name NOT LIKE 'sqlite_%' ORDER BY name",
            ))
              '${row['name']}',
          ],
        );
      } finally {
        await app.shutdown();
      }
    }

    Future<int> rows() async {
      final app = project();
      await app.boot();
      try {
        return await app.run(() => DB.table('notes').count());
      } finally {
        await app.shutdown();
      }
    }

    test('production: migrate runs; the forms above change nothing', () async {
      final s = await server(execute: true);
      expect(await refused(s, 'migrate', ['--force']), isFalse);
      expect(await tables(), containsAll(['migrations', 'notes']));
      for (final (command, args) in production) {
        expect(
          await refused(s, command, args),
          isTrue,
          reason: '$command $args',
        );
      }
      expect(await tables(), containsAll(['migrations', 'notes']));
      expect(await rows(), 0);
      expect(ProbeCommand.runs, isEmpty);
    });

    test('an opened project command runs as the parser read it, under its '
        'alias too', () async {
      final s = await server(env: 'local', allowed: {'probe'}, execute: true);
      expect(await refused(s, 'probe', ['--loud']), isFalse);
      expect(await refused(s, 'probe-alias'), isFalse);
      expect(ProbeCommand.runs, [
        ['probe', '--loud'],
        ['probe'],
      ]);
    });
  });

  group('the dartisan process run_command starts checks its own '
      'configuration', () {
    /// The project as `.env` says, as the dartisan process reads it.
    Application fromDotEnv() => Application.configure(basePath: root.path)
        .withEnv({
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': p.join(root.path, 'database.sqlite'),
        })
        .withLogLevel(LogLevel.critical)
        .withMigrations(const [CreateNotes()])
        .withSeeders(const [NoteSeeder()])
        .create();

    void dotEnv(String env) =>
        File(p.join(root.path, '.env')).writeAsStringSync('APP_ENV=$env\n');

    /// Runs [args] as the dartisan process would: [marked] with
    /// mcpRunCommandVariable set. Exit code and stderr.
    Future<(int, String)> child(List<String> args, {bool marked = true}) async {
      // ignore: close_sinks (stderr of the zone, never opened)
      final err = _Capture();
      final code = await IOOverrides.runZoned(
        () => DartisanRunner(
          fromDotEnv,
          environment: {if (marked) mcpRunCommandVariable: '1'},
        ).execute(args),
        getCurrentDirectory: () => root,
        stdout: () => _Capture(),
        stderr: () => err,
      );
      return (code, '${err.buffer}'.trim());
    }

    Future<List<String>> tables() async {
      final app = fromDotEnv();
      await app.boot();
      try {
        return await app.run(
          () async => [
            for (final row in await DB.select(
              "SELECT name FROM sqlite_master WHERE type = 'table' "
              "AND name NOT LIKE 'sqlite_%'",
            ))
              '${row['name']}',
          ],
        );
      } finally {
        await app.shutdown();
      }
    }

    test('booted local, .env changed to production afterwards: '
        'migrate:fresh --force is refused by the dartisan process, with the '
        "server's words, and the tables stay", () async {
      dotEnv('local');
      expect((await child(['migrate'])).$1, 0);
      final app = fromDotEnv();
      await app.boot();
      addTearDown(app.shutdown);
      final stderrs = <String>[];
      final server = McpServer(
        app,
        allowWrite: true,
        runner: DartisanRunner(fromDotEnv),
        runCommand: (command, arguments) async {
          final (code, err) = await child([command, ...arguments]);
          stderrs.add(err);
          return (exitCode: code, stdout: '', stderr: err);
        },
      );
      dotEnv('production');
      final response = (await server.handle({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'run_command',
          'arguments': {
            'command': 'migrate:fresh',
            'arguments': ['--force'],
          },
        },
      }))!;
      final content = (response['result']! as Map)['content'] as List;
      expect('${(content.single as Map)['text']}', contains('"exitCode": 1'));
      expect(stderrs, [
        'migrate:fresh is refused when APP_ENV=production; run it in a '
            'terminal.',
      ]);
      expect(await tables(), containsAll(['migrations', 'notes']));
    });

    test('in production, the dartisan process refuses migrate --seed and '
        'test too; local, and without the variable, they run', () async {
      dotEnv('production');
      expect(await child(['migrate', '--seed', '--force']), (
        1,
        'migrate --seed is refused when APP_ENV=production; run it in a '
            'terminal.',
      ));
      expect(await tables(), isNot(contains('notes')));
      expect((await child(['test'])).$1, 1);
      // Plain migrate is not refused.
      expect((await child(['migrate', '--force'])).$1, 0);
      expect(await tables(), contains('notes'));
      // Without the variable (a terminal), the CLI's own guard applies.
      expect((await child(['migrate:fresh', '--force'], marked: false)).$1, 0);
      dotEnv('local');
      expect((await child(['migrate:fresh'])).$1, 0);
    });

    test('dartisan test starts dart test without the MCP variables', () {
      expect(
        TestCommand.testEnvironment({
          'PATH': '/bin',
          mcpRunCommandVariable: '1',
          mcpBuildLockVariable: '/app/.dart_tool/dartisan_mcp/build-1/.lock',
          'APP_ENV': 'local',
        }),
        {'PATH': '/bin', 'APP_ENV': 'local'},
      );
    });

    test('the runner offers the environment it was given, read-only', () {
      final given = {mcpRunCommandVariable: '1'};
      final environment = runnerEnvironment(
        DartisanRunner(() => project(), environment: given),
      );
      expect(environment, given);
      expect(() => environment['X'] = 'y', throwsUnsupportedError);
      expect(given, {mcpRunCommandVariable: '1'});
    });

    test('without an environment given, the runner reads the process\'s', () {
      expect(
        runnerEnvironment(DartisanRunner(() => project())),
        same(Platform.environment),
      );
      expect(
        runnerEnvironment(CommandRunner<int>('x', 'y')),
        same(Platform.environment),
      );
      expect(runnerEnvironment(null), same(Platform.environment));
    });
  });

  group('mcp:serve --allow-command', () {
    Future<int> serve(List<String> args) => IOOverrides.runZoned(
      () => runnerFor('local').execute(['mcp:serve', ...args]),
      getCurrentDirectory: () => root,
      stderr: () => _Silent(),
    );

    for (final args in [
      ['--allow-command=probe'],
      ['--allow-write', '--allow-command=tinker'],
      ['--allow-write', '--allow-command=serve'],
      ['--allow-write', '--allow-command=probe-alias'],
      ['--allow-write', '--allow-command=no:such-command'],
    ]) {
      test('${args.join(' ')} is a usage error', () async {
        expect(await serve(args), 64);
      });
    }
  });

  group('mcp:serve under the launcher', () {
    /// A script that takes a lock on the file `args[0]` in a separate
    /// process (on POSIX a process does not conflict with its own locks):
    /// `shared`, `exclusive`, or `hold` (exclusive, kept until its stdin
    /// closes). It says `locked` or `busy`.
    String probe() {
      final probe = File(p.join(root.path, 'lock_probe.dart'));
      if (!probe.existsSync()) {
        probe.writeAsStringSync('''
import 'dart:io';

Future<void> main(List<String> args) async {
  final shared = args[1] == 'shared';
  final file = File(
    args[0],
  ).openSync(mode: shared ? FileMode.read : FileMode.append);
  try {
    file.lockSync(shared ? FileLock.shared : FileLock.exclusive);
    stdout.write('locked');
  } on FileSystemException {
    stdout.write('busy');
  }
  await stdout.flush();
  if (args[1] == 'hold') {
    await stdin.drain<void>();
  }
  file.closeSync();
}
''');
      }
      return probe.path;
    }

    /// Whether a separate process could take an exclusive lock on [path],
    /// or a shared one when [shared].
    Future<bool> unlocked(String path, {bool shared = false}) async {
      final run = await Process.run(Platform.resolvedExecutable, [
        probe(),
        path,
        if (shared) 'shared' else 'exclusive',
      ]);
      expect(run.stdout, anyOf('locked', 'busy'), reason: '${run.stderr}');
      return run.stdout == 'locked';
    }

    /// Runs `mcp:serve` with [environment] until [input] closes; its
    /// protocol output goes to [output].
    Future<int> serve(
      Map<String, String> environment,
      Stream<List<int>> input,
      _Protocol output,
    ) => IOOverrides.runZoned(
      () => DartisanRunner(
        () => project(env: 'local'),
        environment: environment,
      ).execute(['mcp:serve']),
      getCurrentDirectory: () => root,
      stdin: () => _Input(input),
      stdout: () => output,
      stderr: () => _Silent(),
    );

    /// Sends a ping and waits for its answer: the server is serving.
    Future<void> ping(
      StreamController<List<int>> input,
      _Protocol output,
    ) async {
      input.add(utf8.encode('{"jsonrpc":"2.0","id":1,"method":"ping"}\n'));
      for (var i = 0; i < 500 && output.buffer.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect('${output.buffer}', contains('"id":1'));
    }

    test('holds the build lock file the launcher names while it serves, '
        'shared: beside the launcher\'s own lock, never against it', () async {
      final lock = File(p.join(root.path, '.lock'))..createSync();
      final input = StreamController<List<int>>();
      final output = _Protocol();
      final served = serve(
        {mcpBuildLockVariable: lock.path},
        input.stream,
        output,
      );
      await ping(input, output);
      // Only a shared lock lets the launcher, which already holds one,
      // and the server hold the build together.
      expect(await unlocked(lock.path, shared: true), isTrue);
      expect(await unlocked(lock.path), isFalse);
      await input.close();
      expect(await served, 0);
      expect(await unlocked(lock.path), isTrue);
    }, timeout: const Timeout(Duration(minutes: 2)));

    /// Whether this process has [path] open (Linux, where /proc/self/fd
    /// lists the open files).
    bool openHere(String path) {
      final target = File(path).resolveSymbolicLinksSync();
      // Not followed: an entry can be a directory open for a moment.
      return Directory('/proc/self/fd').listSync(followLinks: false).any((fd) {
        try {
          return Link(fd.path).targetSync() == target;
        } on FileSystemException {
          return false;
        }
      });
    }

    test('starts all the same when another process holds that file '
        'exclusively, and keeps it neither open nor locked', () async {
      final lock = File(p.join(root.path, '.lock'))..createSync();
      final holder = await Process.start(Platform.resolvedExecutable, [
        probe(),
        lock.path,
        'hold',
      ]);
      addTearDown(holder.kill);
      unawaited(holder.stderr.drain<void>());
      expect(await holder.stdout.transform(utf8.decoder).first, 'locked');
      final input = StreamController<List<int>>();
      final output = _Protocol();
      final served = serve(
        {mcpBuildLockVariable: lock.path},
        input.stream,
        output,
      );
      await ping(input, output);
      await holder.stdin.close();
      expect(await holder.exitCode, 0);
      if (Platform.isLinux) {
        expect(openHere(lock.path), isFalse, reason: 'its handle is closed');
      }
      expect(await unlocked(lock.path), isTrue, reason: 'it holds no lock');
      await input.close();
      expect(await served, 0);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('starts all the same when that file cannot be opened', () async {
      final input = StreamController<List<int>>();
      final output = _Protocol();
      final served = serve(
        {mcpBuildLockVariable: p.join(root.path, 'gone', '.lock')},
        input.stream,
        output,
      );
      await ping(input, output);
      await input.close();
      expect(await served, 0);
    });
  });
}

final class _Silent implements Stdout {
  @override
  void write(Object? object) {}

  @override
  void writeln([Object? object = '']) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The process's stdin, as [stream].
final class _Input extends Stream<List<int>> implements Stdin {
  _Input(this.stream);

  final Stream<List<int>> stream;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// The protocol channel of `mcp:serve`: what it writes, flushed at once.
final class _Protocol implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
