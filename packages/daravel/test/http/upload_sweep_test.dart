import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// A request deletes its uploads when it ends, and a process that is killed
/// has no such end: the next server deletes what it finds of them.
void main() {
  late Directory temp;

  final sweepsAfter = ServerEngine.sweepsAfter;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_upload_sweep_');
  });
  tearDown(() {
    ServerEngine.sweepsAfter = sweepsAfter;
    return deleteTempDirectory(temp);
  });

  File left(String directory, String name, Duration age) =>
      File(p.join(temp.path, directory, name))
        ..createSync(recursive: true)
        ..writeAsStringSync('content')
        ..setLastModifiedSync(DateTime.now().subtract(age));

  Future<void> until(bool Function() done) async {
    final watch = Stopwatch()..start();
    while (!done() && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // It may still be at others.
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  // How often a server asked where the temporary directory is.
  var looks = 0;

  Future<ServerEngine> served({Duration after = Duration.zero}) async {
    ServerEngine.sweepsAfter = after;
    final app = Application.configure(basePath: temp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(api: (router) => router.get('/ping', (_) => 'pong'))
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await IOOverrides.runZoned(
      engine.start,
      getSystemTempDirectory: () {
        looks++;
        return temp;
      },
    );
    addTearDown(engine.stop);
    return engine;
  }

  const day = Duration(days: 1);

  test('a server that starts deletes the uploads left for a day with their '
      'directories, and nothing else', () async {
    final old = [
      left(
        'daravel-upload-aB3xYz',
        'upload-1766700000000000-1a2b3c4d',
        day * 2,
      ),
      left(
        'daravel-upload-000000',
        'upload-1766700000000001-0',
        day + const Duration(minutes: 5),
      ),
    ];
    final kept = [
      // Of a server beside this one.
      left(
        'daravel-upload-1',
        'upload-1766700000000002-ffffffff',
        Duration.zero,
      ),
      left(
        'daravel-upload-2',
        'upload-1766700000000003-ab',
        day - const Duration(minutes: 5),
      ),
      // Not named by us.
      left('daravel-upload-3', 'upload-1766700000000004-ab.pdf', day * 30),
      left('daravel-upload-4', 'my-upload-1766700000000005-ab', day * 30),
      left('daravel-upload-5', 'report', day * 30),
      left(
        p.join('daravel-upload-6', 'upload-1766700000000007-ab'),
        'upload-1766700000000008-ab',
        day * 30,
      ),
      left('my-daravel-upload-7', 'upload-1766700000000009-ab', day * 30),
      left('.', 'upload-1766700000000010-ab', day * 30),
    ];
    // Left between the two deletions, and one about to be written to.
    final empty = Directory(p.join(temp.path, 'daravel-upload-8'))
      ..createSync();
    // Beside an old upload.
    final beside = left('daravel-upload-9', 'thumbnail', day * 30);
    final besides = left(
      'daravel-upload-9',
      'upload-1766700000000011-ab',
      day * 30,
    );

    await served();
    await until(() => ![...old, besides].any((file) => file.existsSync()));
    for (final file in old) {
      expect(file.parent.existsSync(), isFalse, reason: file.path);
    }
    for (final file in kept) {
      expect(file.existsSync(), isTrue, reason: file.path);
    }
    expect(empty.existsSync(), isTrue);
    expect(beside.existsSync(), isTrue);
    expect(besides.existsSync(), isFalse);
  });

  test('and an empty directory that nothing was written to for a '
      'day', () async {
    final empty = Directory(p.join(temp.path, 'daravel-upload-8'))
      ..createSync();
    final set = await Process.run('touch', ['-d', '2 days ago', empty.path]);
    expect(set.exitCode, 0, reason: '${set.stderr}');
    await served();
    await until(() => !empty.existsSync());
    expect(empty.existsSync(), isFalse);
  }, testOn: 'linux');

  // Until 1.34 all servers of a machine had one directory.
  test('old uploads in the directory of earlier versions go too, and it '
      'stays', () async {
    const shared = 'daravel-uploads';
    final old = left(shared, 'upload-1766700000000000-1a2b3c4d', day * 2);
    final young = left(shared, 'upload-1766700000000002-ff', Duration.zero);
    final other = left(shared, 'upload-notes-ab', day * 30);
    await served();
    await until(() => !old.existsSync());
    expect(old.existsSync(), isFalse);
    expect(young.existsSync(), isTrue);
    expect(other.existsSync(), isTrue);
  });

  test('a server that finds nothing leaves the temporary directory as it '
      'is', () async {
    await served();
    await until(() => true);
    expect(temp.listSync(), isEmpty);
  });

  test(
    'it does not look for them before it serves, nor once it is stopped',
    () async {
      looks = 0;
      // As it is set for every server, which is long enough for the first
      // answers.
      expect(sweepsAfter, greaterThanOrEqualTo(const Duration(seconds: 5)));
      final engine = await served(after: const Duration(milliseconds: 300));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.get('127.0.0.1', engine.port!, '/ping');
      await (await request.close()).drain<void>();
      expect(looks, 0);
      await engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(looks, 0);
    },
  );
}
