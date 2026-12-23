import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late CommandRunner<int> runner;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_down');
    runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(DownCommand(root: root.path))
      ..addCommand(UpCommand(root: root.path));
  });
  tearDown(() => root.deleteSync(recursive: true));

  File downFile() => File(p.join(root.path, 'storage', 'framework', 'down'));

  test('down writes the Laravel down file and up removes it', () async {
    expect(
      await runner.run([
        'down',
        '--retry=60',
        '--secret=preview',
        '--except=/api/status',
      ]),
      0,
    );
    final data = jsonDecode(downFile().readAsStringSync()) as Map;
    expect(data['retry'], 60);
    expect(data['secret'], 'preview');
    expect(data['status'], 503);
    expect(data['except'], ['/api/status']);

    expect(await runner.run(['up']), 0);
    expect(downFile().existsSync(), isFalse);
    expect(await runner.run(['up']), 0, reason: 'up twice is fine');
  });

  test('--with-secret generates a 32-character secret', () async {
    expect(await runner.run(['down', '--with-secret']), 0);
    final data = jsonDecode(downFile().readAsStringSync()) as Map;
    expect(data['secret'], matches(RegExp(r'^[A-Za-z0-9]{32}$')));
  });

  test('rejects a non-numeric --retry', () {
    expect(
      runner.run(['down', '--retry=soon']),
      throwsA(isA<UsageException>()),
    );
  });

  test(
    'from a directory under the project, down and up act on its root',
    () async {
      final project = Directory.systemTemp.createTempSync('dartisan_down_sub');
      addTearDown(() => project.deleteSync(recursive: true));
      File(p.join(project.path, 'pubspec.yaml'))
          .writeAsStringSync('name: demo\n');
      Directory(p.join(project.path, 'bootstrap')).createSync();
      final lib = Directory(p.join(project.path, 'lib'))..createSync();
      var cwd = lib;
      // As the starter's bin/dartisan.dart: the working directory is the
      // base path.
      Application createApp() =>
          Application.configure(basePath: Directory.current.path)
              .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
              .create();
      final cli = CommandRunner<int>('dartisan', 'test')
        ..addCommand(DownCommand(createApp: createApp))
        ..addCommand(UpCommand(createApp: createApp));
      Future<int?> run(List<String> args) => IOOverrides.runZoned(
        () => cli.run(args),
        getCurrentDirectory: () => cwd,
        setCurrentDirectory: (path) => cwd = Directory(path),
      );

      expect(await run(['down']), 0);
      expect(
        File(p.join(project.path, 'storage', 'framework', 'down')).existsSync(),
        isTrue,
      );
      expect(Directory(p.join(lib.path, 'storage')).existsSync(), isFalse);
      expect(cwd.path, lib.path, reason: 'the working directory is restored');
      expect(await run(['up']), 0);
      expect(
        File(p.join(project.path, 'storage', 'framework', 'down')).existsSync(),
        isFalse,
      );
    },
  );

  group('cache driver', cacheDriverTests);
}

/// `APP_MAINTENANCE_DRIVER=cache`: `down` and `up` go through the
/// application's resolver, as the server does (#687).
void cacheDriverTests() {
  late Directory a;
  late Directory b;
  late String database;
  final booted = <Application>[];

  setUp(() {
    a = Directory.systemTemp.createTempSync('dartisan_down_a');
    b = Directory.systemTemp.createTempSync('dartisan_down_b');
    database = p.join(a.path, 'shared.sqlite');
  });
  tearDown(() async {
    for (final app in booted) {
      await app.shutdown();
    }
    booted.clear();
    a.deleteSync(recursive: true);
    b.deleteSync(recursive: true);
  });

  Application Function() factory(
    Directory dir, {
    Map<String, String> env = const {},
  }) =>
      () => Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': database,
            'CACHE_STORE': 'database',
            'APP_MAINTENANCE_DRIVER': 'cache',
            ...env,
          })
          .withMigrations(const [CreateCacheTable()])
          .withCacheStore('mine', (_) => _OwnStore())
          .withRouting(api: (r) => r.get('/ping', (_) => {'ok': true}))
          .create();

  Future<Application> serve(Directory dir) async {
    final app = factory(dir)();
    booted.add(app);
    await app.boot();
    return app;
  }

  CommandRunner<int> runner(Application Function() createApp) =>
      CommandRunner<int>('dartisan', 'test')
        ..addCommand(DownCommand(createApp: createApp))
        ..addCommand(UpCommand(createApp: createApp));

  Future<int> status(Application app) async =>
      (await app.handle(Request.fake(path: '/api/ping'))).status;

  /// Polls [app] until it answers [expected], for at most 1.5 s (the check
  /// interval is a second; the read runs in the background).
  Future<void> until(Application app, int expected) async {
    final watch = Stopwatch()..start();
    while (await status(app) != expected) {
      if (watch.elapsed > const Duration(milliseconds: 1500)) {
        fail('/api/ping did not answer $expected');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test('down on one instance reaches another; up brings it back', () async {
    final server = await serve(b);
    await server.run(() => App.make<Migrator>().run());
    expect(await status(server), 200);

    final cli = runner(factory(a));
    expect(await cli.run(['down', '--retry=60', '--secret=preview']), 0);
    expect(
      File(p.join(a.path, 'storage', 'framework', 'down')).existsSync(),
      isFalse,
    );
    await until(server, 503);
    final response = await server.handle(Request.fake(path: '/api/ping'));
    expect(response.status, 503);
    expect(response.headers.first('retry-after'), '60');
    expect(
      await server.maintenanceMode.read(),
      containsPair('secret', 'preview'),
    );

    expect(await cli.run(['up']), 0);
    await until(server, 200);
    expect(await cli.run(['up']), 0, reason: 'up twice is fine');
  });

  test('refuses a store in the command\'s own memory', () async {
    for (final store in ['memory', 'process', 'mine']) {
      final cli = runner(factory(a, env: {'APP_MAINTENANCE_STORE': store}));
      expect(await cli.run(['down']), 1, reason: store);
      expect(await cli.run(['up']), 1, reason: store);
    }
  });

  test(
    'the file driver still writes the down file of the application',
    () async {
      final cli = runner(factory(a, env: {'APP_MAINTENANCE_DRIVER': 'file'}));
      expect(await cli.run(['down', '--retry=5']), 0);
      final file = File(p.join(a.path, 'storage', 'framework', 'down'));
      expect(jsonDecode(file.readAsStringSync()), containsPair('retry', 5));
      expect(await cli.run(['up']), 0);
      expect(file.existsSync(), isFalse);
    },
  );

  test('a bad driver name fails the command', () async {
    final cli = runner(factory(a, env: {'APP_MAINTENANCE_DRIVER': 'nope'}));
    await expectLater(cli.run(['down']), throwsA(isA<ConfigException>()));
  });
}

/// A store of the application that each process keeps.
final class _OwnStore implements CacheStore {
  @override
  StateScope get scope => StateScope.process;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
