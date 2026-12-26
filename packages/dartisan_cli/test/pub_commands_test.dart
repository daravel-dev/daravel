import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show daravelVersion;
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// Answers the questions `pub:add` asks.
final class FakePrompter implements Prompter {
  FakePrompter({
    this.interactive = true,
    this.picks = const [],
    this.yes = false,
  });

  @override
  final bool interactive;
  final List<int> picks;
  final bool yes;
  final List<String> asked = [];

  @override
  Future<List<int>> pick(
    String title,
    List<String> options, {
    bool many = false,
  }) async {
    asked.add(title);
    return picks;
  }

  @override
  Future<bool> confirm(String question) async {
    asked.add(question);
    return yes;
  }
}

/// Collects what a command prints.
final class Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  group('helpers', () {
    test('a setting the .env.example has already is not set again', () {
      final permission = officialPackages.firstWhere(
        (manifest) => manifest.package == 'daravel_permission',
      );
      expect(
        addPackageEnv('APP_NAME=shop\n', permission),
        contains('(dartisan pub:add permission)\nPERMISSION_GUARD=web\n'),
      );
      for (final existing in [
        'PERMISSION_GUARD=jwt\n',
        'export PERMISSION_GUARD=jwt\n',
        '  PERMISSION_GUARD = jwt\n',
      ]) {
        final written = addPackageEnv(existing, permission);
        expect(
          RegExp('PERMISSION_GUARD *=').allMatches(written),
          hasLength(1),
          reason: existing,
        );
        expect(written, contains('\n# PERMISSION_CACHE_TTL=5m'));
      }
      // A commented one is no setting.
      expect(
        addPackageEnv('# PERMISSION_GUARD=jwt\n', permission),
        contains('\nPERMISSION_GUARD=web\n'),
      );
    });

    test('installed packages, hosted, path and git', () {
      const pubspec = '''
name: shop
dependencies:
  daravel: ^1.14.0
  daravel_permission:
    path: ../daravel_permission
  uuid: any
dev_dependencies:
  daravel_test: ^1.14.0
  daravel_lints:
    git:
      url: https://github.com/daravel-dev/daravel
dependency_overrides:
  daravel_s3: ^1.0.0
''';
      expect(installedPackages(pubspec), {
        'daravel': '^1.14.0',
        'daravel_permission': 'path',
        'uuid': 'any',
        'daravel_test': '^1.14.0',
        'daravel_lints': 'git',
      });
      const local =
          'name: x\ndependencies:\n  daravel:\n    path: ../repo/packages/daravel\n';
      expect(daravelPath(local), '../repo/packages/daravel');
      expect(daravelPath(pubspec), isNull);
      expect(
        addPathDependency(local, 'daravel_s3', daravelPath(local)!),
        contains('  daravel_s3:\n    path: ../repo/packages/daravel_s3\n'),
      );
      expect(
        addDevDependency('name: x\n', 'daravel_test', '^1.0.0'),
        'name: x\n\ndev_dependencies:\n  daravel_test: ^1.0.0\n',
      );
    });

    test('numbered picks', () {
      expect(parsePicks('2', 3), [1]);
      expect(parsePicks('1, 3', 3, many: true), [0, 2]);
      expect(parsePicks('1,3', 3), isEmpty, reason: 'one only');
      expect(parsePicks('4', 3), isEmpty);
      expect(parsePicks('x', 3), isEmpty);
      expect(parsePicks('', 3), isEmpty);
    });

    test('the interactive selector: filter, move, tick, confirm, quit', () {
      final state = SelectorState([
        'daravel_s3 storage',
        'daravel_permission roles',
        'daravel_google calendar',
      ]);
      for (final c in 'ro'.codeUnits) {
        state.type(c);
      }
      expect(state.visible, [1], reason: '"ro" is in "roles" only');
      state
        ..type(0x08)
        ..type(0x08);
      expect(state.visible, [0, 1, 2]);
      state
        ..key(SelectorKey.down)
        ..type(0x20)
        ..key(SelectorKey.down)
        ..type(0x20)
        ..key(SelectorKey.up)
        ..type(0x20)
        ..type(0x0D);
      expect(state.done, isTrue);
      expect(state.result, [2]);
      final quit = SelectorState(['a'])..type(0x71);
      expect(quit.result, isEmpty);
      final single = SelectorState(['a', 'b'], many: false)
        ..key(SelectorKey.down)
        ..type(0x0D);
      expect(single.result, [1]);
      expect(single.render('T').any((l) => l.contains('[ ]')), isFalse);
    });
  });

  group('commands in a project', () {
    late Directory project;
    late List<List<String>> dartCalls;
    late int pubExit;
    void Function()? duringPub;

    setUp(() async {
      pubExit = 0;
      duringPub = null;
      project = await Directory.systemTemp.createTemp('pub_add_');
      final files = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const PubHostedSource(),
        appKey: 'base64:test',
      );
      for (final path in [
        'pubspec.yaml',
        'bootstrap/app.dart',
        'bootstrap/migrations.dart',
        'bootstrap/commands.dart',
        '.env.example',
      ]) {
        File(p.join(project.path, path))
          ..createSync(recursive: true)
          ..writeAsStringSync(files[path]!);
      }
      dartCalls = [];
    });

    tearDown(() async {
      await deleteTempDirectory(project);
    });

    String read(String path) =>
        File(p.join(project.path, path)).readAsStringSync();

    Future<(int?, String)> dartisan(
      List<String> args, {
      Prompter? prompter,
      PubDevSearch? pubDev,
    }) async {
      // ignore: close_sinks (stdout of the zone, never opened)
      final out = Capture();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(DbInstallCommand())
        ..addCommand(RedisInstallCommand())
        ..addCommand(PubListCommand())
        ..addCommand(PubSearchCommand(pubDev: pubDev))
        ..addCommand(
          PubAddCommand(
            prompter: prompter ?? FakePrompter(interactive: false),
            dart: (arguments, {workingDirectory}) async {
              dartCalls.add(arguments);
              if (arguments.first != 'pub') {
                return 0;
              }
              duringPub?.call();
              return pubExit;
            },
          ),
        );
      final code = await IOOverrides.runZoned(
        () => runner.run(args),
        // The project is the cwd of this zone only: the process cwd is
        // shared with the other test files, which run at the same time.
        getCurrentDirectory: () => project,
        stdout: () => out,
        stderr: () => out,
      );
      return (code, out.buffer.toString());
    }

    test('pub:add wires a package in, once', () async {
      final (code, output) = await dartisan(['pub:add', 'rbac']);
      expect(code, 0);
      expect(
        read('pubspec.yaml'),
        contains('  daravel_permission: ^$daravelVersion'),
      );
      final app = read('bootstrap/app.dart');
      expect(app, contains('.withPermissions()'));
      expect(
        app,
        contains(
          "import 'package:daravel_permission/daravel_permission.dart';",
        ),
      );
      final migrations = read('bootstrap/migrations.dart');
      expect(migrations, contains('const CreatePermissionTables(),'));
      expect(
        migrations,
        contains(
          "import 'package:daravel_permission/daravel_permission.dart';",
        ),
      );
      final commands = read('bootstrap/commands.dart');
      expect(commands, contains('...permissionCommands,'));
      expect(
        commands,
        contains("import 'package:daravel_permission/commands.dart';"),
      );
      expect(
        read('.env.example'),
        contains(
          '# Roles and permissions (dartisan pub:add permission)\n'
          'PERMISSION_GUARD=web\n'
          '# PERMISSION_CACHE_TTL=5m',
        ),
      );
      expect(output, contains('dartisan migrate'));
      expect(dartCalls, [
        ['pub', 'get'],
        [
          'format',
          'bootstrap/app.dart',
          'bootstrap/migrations.dart',
          'bootstrap/commands.dart',
        ],
      ]);

      final files = [
        'pubspec.yaml',
        'bootstrap/app.dart',
        'bootstrap/migrations.dart',
        'bootstrap/commands.dart',
        '.env.example',
      ];
      final snapshot = [for (final f in files) read(f)];
      dartCalls.clear();
      final (again, said) = await dartisan(['install', 'permission']);
      expect(again, 0);
      expect(said, contains('daravel_permission is already installed'));
      expect([for (final f in files) read(f)], snapshot);
      expect(dartCalls, isEmpty);
    });

    test('a failed pub get leaves the project as it was', () async {
      const files = [
        'pubspec.yaml',
        'bootstrap/app.dart',
        'bootstrap/migrations.dart',
        'bootstrap/commands.dart',
        '.env.example',
      ];
      final before = [for (final f in files) read(f)];
      // As when the package is not on pub.dev in this version yet.
      pubExit = 69;
      final (code, output) = await dartisan(['pub:add', 'rbac', 's3']);
      expect(code, 69);
      expect([for (final f in files) read(f)], before);
      expect(output, contains('Nothing installed'));
      expect(output, contains('pubspec.yaml'));
      expect(output, isNot(contains('Next:')));

      // A package of pub.dev that is not there undoes the others too.
      final (typo, _) = await dartisan(['pub:add', '--yes', 'rbac', 'typo']);
      expect(typo, 69);
      expect([for (final f in files) read(f)], before);

      // Once the package is there, the same command installs it.
      pubExit = 0;
      final (again, _) = await dartisan(['pub:add', 'rbac', 's3']);
      expect(again, 0);
      expect(read('pubspec.yaml'), contains('daravel_s3: ^$daravelVersion'));
    });

    test('and what somebody has written to it meanwhile', () async {
      const mine = '\n// mine\n';
      final app = read('bootstrap/app.dart');
      final pubspec = read('pubspec.yaml');
      final commands = read('bootstrap/commands.dart');
      void write(String path) =>
          File(p.join(project.path, path))
              .writeAsStringSync(mine, mode: FileMode.append);
      pubExit = 69;

      // A file that the installation has nothing to do with.
      duringPub = () => write('bootstrap/commands.dart');
      final (code, output) = await dartisan(['pub:add', 's3']);
      expect(code, 69);
      expect(read('bootstrap/commands.dart'), '$commands$mine');
      expect(read('bootstrap/app.dart'), app);
      expect(read('pubspec.yaml'), pubspec);
      expect(output, isNot(contains('changed meanwhile')));

      // One that it had changed.
      duringPub = () => write('bootstrap/app.dart');
      final (_, said) = await dartisan(['pub:add', 's3']);
      expect(read('bootstrap/app.dart'), allOf(contains('S3'), endsWith(mine)));
      expect(read('pubspec.yaml'), pubspec);
      expect(said, contains('app.dart: changed meanwhile'));
    });

    test('so do db:install and redis:install', () async {
      // `dart pub get` itself runs here: it refuses this path at once.
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
        read('pubspec.yaml').replaceFirst(
          'dependencies:\n',
          'dependencies:\n  nowhere:\n    path: nowhere\n',
        ),
      );
      const files = ['pubspec.yaml', 'bootstrap/app.dart', '.env.example'];
      final before = [for (final f in files) read(f)];
      for (final command in [
        ['db:install', 'pgsql'],
        ['redis:install', '--docker'],
        ['pub:add', 's3', 'redis'],
      ]) {
        final (code, output) = await dartisan(command);
        expect(code, isNot(0), reason: '$command');
        expect(output, contains('Nothing installed'), reason: '$command');
        expect([for (final f in files) read(f)], before, reason: '$command');
        expect(
          File(p.join(project.path, 'docker-compose.yml')).existsSync(),
          isFalse,
          reason: 'made by redis:install --docker',
        );
      }
    });

    group('in a project on a local checkout', () {
      late Directory checkout;

      /// A checkout whose packages have a version that pub.dev has not, so
      /// that one looked for there fails to resolve.
      setUp(() async {
        checkout = await Directory.systemTemp.createTemp('pub_checkout_');
        const needs = {
          'daravel': <String>[],
          'daravel_lints': <String>[],
          'daravel_mysql': ['daravel'],
          'daravel_test': ['daravel', 'daravel_lints'],
          'dartisan_cli': ['daravel'],
          'daravel_session': ['daravel'],
          'daravel_horizon': ['daravel', 'dartisan_cli'],
          'daravel_redis': [
            'daravel',
            'daravel_horizon',
            'daravel_session',
            'dartisan_cli',
          ],
          'daravel_postgres': ['daravel'],
        };
        for (final MapEntry(key: package, value: packages) in needs.entries) {
          File(p.join(checkout.path, 'packages', package, 'pubspec.yaml'))
            ..createSync(recursive: true)
            ..writeAsStringSync(
              [
                'name: $package',
                'version: 99.0.0',
                'environment:',
                '  sdk: ^3.0.0',
                'dependencies:',
                for (final other in packages) '  $other: ^99.0.0',
                '',
              ].join('\n'),
            );
        }
        final files = newProjectFiles(
          package: 'shop',
          appName: 'Shop',
          source: PathSource(checkout.path),
          appKey: 'base64:test',
        );
        // Only the framework's packages: `pub get` needs no network then.
        File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
          files['pubspec.yaml']!.replaceAll(
            RegExp(r'^  (?!daravel|dartisan|sdk)\w+: .*\n', multiLine: true),
            '',
          ),
        );
      });

      tearDown(() => deleteTempDirectory(checkout));

      Future<void> resolves(String after) async {
        final get = await Process.run(dartExecutable(), [
          'pub',
          'get',
          '--offline',
        ], workingDirectory: project.path);
        expect(
          get.exitCode,
          0,
          reason: '$after: ${get.stderr}\n${read('pubspec.yaml')}',
        );
      }

      int entries(String package) => RegExp(
        '^  $package:',
        multiLine: true,
      ).allMatches(read('pubspec.yaml')).length;

      test('every package pub:add adds resolves, whatever the order', () async {
        final original = read('pubspec.yaml');
        await resolves('new');
        for (final order in [
          ['session', 'redis', 'horizon'],
          ['redis', 'horizon', 'session'],
        ]) {
          File(p.join(project.path, 'pubspec.yaml'))
              .writeAsStringSync(original);
          for (final name in order) {
            final (code, output) = await dartisan([
              'pub:add',
              name,
              '--no-get',
            ]);
            expect(code, 0, reason: output);
            expect(
              installedPackages(read('pubspec.yaml'))['daravel_$name'],
              'path',
              reason: '$name of $order',
            );
            await resolves('$name of $order');
          }
          for (final name in order) {
            expect(entries('daravel_$name'), 2, reason: name);
          }
          final done = read('pubspec.yaml');
          await dartisan(['pub:add', ...order, '--no-get']);
          expect(read('pubspec.yaml'), done);
        }
      });

      test('a project that has the dependencies without their overrides is '
          'repaired', () async {
        // As pub:add wrote it before.
        var text = read('pubspec.yaml');
        for (final package in ['daravel_session', 'daravel_redis']) {
          text = text.replaceFirst(
            'dependencies:\n',
            'dependencies:\n'
                '  $package:\n'
                '    path: ${daravelPath(text)!.replaceFirst(RegExp(r'daravel$'), package)}\n',
          );
        }
        File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(text);
        expect((await dartisan(['pub:add', 'redis', '--no-get'])).$1, 0);
        await resolves('repaired');
        expect(entries('daravel_redis'), 2);

        // One the project takes from elsewhere is left alone.
        final elsewhere = text.replaceFirst(
          RegExp(r'path: \S+daravel_redis'),
          'path: ../fork/daravel_redis',
        );
        File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(elsewhere);
        await dartisan(['pub:add', 'redis', '--no-get']);
        expect(read('pubspec.yaml'), elsewhere);
      });

      test('redis:install and db:install too', () async {
        expect((await dartisan(['redis:install', '--no-get'])).$1, 0);
        await resolves('redis:install');
        expect((await dartisan(['db:install', 'postgres', '--no-get'])).$1, 0);
        await resolves('db:install');
        expect(entries('daravel_postgres'), 2);
      });
    });

    test('pub:add reverb: withReverb, its commands, REVERB_SERVER_*', () async {
      final (code, output) = await dartisan(['pub:add', 'reverb', '--no-get']);
      expect(code, 0);
      expect(
        read('pubspec.yaml'),
        contains('  daravel_reverb: ^$daravelVersion'),
      );
      final app = read('bootstrap/app.dart');
      // One form: the gate or ReverbDashboard.auth decides outside local.
      expect(app, contains('.withReverb()'));
      expect(app, isNot(contains('can:viewReverb')));
      expect(
        app,
        contains("import 'package:daravel_reverb/daravel_reverb.dart';"),
      );
      final commands = read('bootstrap/commands.dart');
      // Indented as the formatter wants it: `--no-get` runs no formatter.
      expect(commands, contains('\n  ...reverbCommands,\n'));
      expect(
        commands,
        contains("import 'package:daravel_reverb/commands.dart';"),
      );
      expect(
        commands,
        isNot(contains("import 'package:daravel_reverb/daravel_reverb.dart';")),
      );
      final env = read('.env.example');
      expect(env, contains('# REVERB_SERVER_PORT=8080'));
      expect(env, contains('# REVERB_APPS_PROVIDER=config'));
      expect(output, contains('reverb:start'));
      // The entry is named as it reads, without its indentation.
      expect(
        output,
        contains('updated bootstrap/commands.dart (...reverbCommands,)'),
      );
      expect(output, contains('withBroadcasting'));
      expect(output, contains("gate.define('viewReverb'"));
      expect(output, contains('ReverbDashboard.auth((request) =>'));
      expect(output, contains('constantTimeEquals('));
      expect(output, isNot(contains('=> true')));
    });

    test('several packages, no secrets filled in, delegated drivers', () async {
      final (code, _) = await dartisan([
        'pub:add',
        's3',
        'livekit',
        'audit',
        'postgres',
        'test',
        '--no-get',
      ]);
      expect(code, 0);
      final pubspec = read('pubspec.yaml');
      for (final package in [
        'daravel_s3',
        'daravel_livekit',
        'daravel_activitylog',
        'daravel_postgres',
      ]) {
        expect(pubspec, contains('  $package: ^$daravelVersion'));
      }
      expect(installedPackages(pubspec)['daravel_test'], isNotNull);
      final app = read('bootstrap/app.dart');
      for (final call in [
        '.withS3()',
        '.withLivekit()',
        '.withActivityLog()',
        '.withPostgres()',
      ]) {
        expect(app, contains(call));
      }
      final env = read('.env.example');
      expect(env, contains('# LIVEKIT_API_SECRET=\n'));
      expect(env, isNot(contains('LIVEKIT_API_SECRET=secret')));
      expect(
        read('bootstrap/migrations.dart'),
        contains('\n  const CreateActivityLogTable(),\n'),
      );
      expect(dartCalls, isEmpty, reason: '--no-get');
    });

    test('pub:add horizon: withHorizon behind a gate, its commands and '
        'HORIZON_* in .env.example', () async {
      final (code, output) = await dartisan(['pub:add', 'horizon', '--no-get']);
      expect(code, 0);
      expect(
        read('pubspec.yaml'),
        contains('  daravel_horizon: ^$daravelVersion'),
      );
      final app = read('bootstrap/app.dart');
      // One form for every project: the middleware follows the
      // application (its web group when it has sessions), and the gate or
      // HorizonDashboard.auth decides outside local.
      expect(app, contains('.withHorizon(createApp: createApp)'));
      expect(app, isNot(contains('can:viewHorizon')));
      final commands = read('bootstrap/commands.dart');
      expect(commands, contains('...horizonCommands,'));
      expect(
        commands,
        contains("import 'package:daravel_horizon/commands.dart';"),
      );
      final env = read('.env.example');
      expect(env, contains('# HORIZON_PATH=/horizon'));
      expect(env, contains('# HORIZON_KILL_GRACE=10'));
      expect(env, contains('# HORIZON_SHUTDOWN_TIMEOUT=30'));
      expect(output, contains("gate.define('viewHorizon'"));
      expect(output, contains('HorizonDashboard.auth((request) =>'));
      expect(output, contains('constantTimeEquals('));
      expect(output, isNot(contains('=> true')));
      expect(output, contains("schedule.command('horizon:snapshot')"));
    });

    test('ambiguous, unknown and pub.dev names', () async {
      final (ambiguous, said) = await dartisan(['pub:add', 'cloud', '--yes']);
      expect(ambiguous, 64);
      expect(said, contains('daravel_s3 and daravel_google'));

      final picking = FakePrompter(picks: [1]);
      expect(
        (await dartisan([
          'pub:add',
          'cloud',
          '--no-get',
        ], prompter: picking)).$1,
        0,
      );
      expect(read('pubspec.yaml'), contains('daravel_google'));

      final (typo, hint) = await dartisan(['pub:add', 'daravel_permision']);
      expect(typo, 64);
      expect(hint, contains('Did you mean permission'));

      final (skipped, note) = await dartisan(['pub:add', 'pdf']);
      expect(skipped, 0);
      expect(note, contains('Skipped pdf'));
      expect(dartCalls, isEmpty);

      final declined = FakePrompter();
      await dartisan(['pub:add', 'pdf'], prompter: declined);
      expect(declined.asked.single, contains("'pdf' is not a Daravel package"));
      expect(dartCalls, isEmpty);

      expect((await dartisan(['pub:add', 'pdf', '--yes'])).$1, 0);
      expect(dartCalls, [
        ['pub', 'add', 'pdf'],
      ]);
    });

    test('no names: a menu in a terminal, an error without one', () async {
      await expectLater(dartisan(['pub:add']), throwsA(isA<UsageException>()));
      final menu = FakePrompter(picks: [0]);
      expect((await dartisan(['pub:add', '--no-get'], prompter: menu)).$1, 0);
      expect(menu.asked.single, 'Daravel packages');
      expect(
        read('pubspec.yaml'),
        contains('daravel_sqlite'),
        reason: 'the first one not installed',
      );
    });

    test('pub:list and pub:search', () async {
      await dartisan(['pub:add', 'teorion', '--no-get']);
      final (_, json) = await dartisan(['pub:list', '--json']);
      final list = (jsonDecode(json) as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(
        list.firstWhere((m) => m['package'] == 'daravel_teorion')['installed'],
        '^$daravelVersion',
      );
      expect(
        list.firstWhere((m) => m['package'] == 'daravel_s3')['installed'],
        isNull,
      );
      final (_, table) = await dartisan(['pub:list']);
      expect(table, contains('daravel_teorion'));
      expect(table, contains('installed (^$daravelVersion)'));

      final (_, found) = await dartisan(['pub:search', 'bucket']);
      expect(found, contains('daravel_s3 (available)'));
      final (_, online) = await dartisan(
        ['pub:search', 'pdf', '--online'],
        pubDev: (query) async => [
          (name: 'pdf', version: '3.11.1', description: 'PDF for Dart'),
        ],
      );
      expect(online, contains("none match 'pdf'"));
      expect(online, contains('pdf 3.11.1: PDF for Dart'));
    });
  });

  test(
    'a new project with packages added analyzes, runs and exits (e2e)',
    () async {
      final repo = p.normalize(p.join(Directory.current.path, '..', '..'));
      final root = await Directory.systemTemp.createTemp('pub_add_e2e_');
      addTearDown(() => deleteTempDirectory(root));
      final target = p.join(root.path, 'shop');
      expect(
        await GlobalDartisanRunner().execute(['new', target, '--path=$repo']),
        0,
      );
      Future<ProcessResult> run(List<String> args) =>
          Process.run(dartExecutable(), args, workingDirectory: target);
      final add = await run([
        'run',
        'bin/dartisan.dart',
        'pub:add',
        'rbac',
        'activitylog',
        's3',
        'livekit',
        'teobiefy',
        'google',
        'teorion',
        'media',
      ]);
      expect(add.exitCode, 0, reason: '${add.stdout}${add.stderr}');
      final analyze = await run(['analyze', '--fatal-infos']);
      expect(analyze.exitCode, 0, reason: '${analyze.stdout}');
      // The packages' commands run and the process ends: a package that
      // subscribes at boot must not keep the isolate alive at shutdown.
      for (final command in [
        ['migrate'],
        ['permission:create-role', 'editor'],
        ['activitylog:clean'],
        ['media:clean', '--dry-run'],
      ]) {
        final process = await Process.start(
          dartExecutable(),
          ['run', 'bin/dartisan.dart', ...command],
          workingDirectory: target,
          environment: {'APP_ENV': 'local'},
        );
        final code = await process.exitCode.timeout(
          const Duration(minutes: 2),
          onTimeout: () {
            process.kill();
            return -1;
          },
        );
        expect(code, 0, reason: '${command.join(' ')} exits');
      }
      final test = await run(['test']);
      expect(test.exitCode, 0, reason: '${test.stdout}');
    },
    skip: Platform.environment['DARAVEL_E2E'] == '1'
        ? false
        : 'set DARAVEL_E2E=1 to run (pub get, analyze, commands, ~3 min)',
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
