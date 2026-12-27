import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// A request deletes its uploads when it ends, and a process that is killed
/// has no such end: the next server deletes what it finds of them.
void main() {
  late Directory temp;
  late Directory uploads;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_upload_sweep_');
    uploads = await Directory(p.join(temp.path, 'daravel-uploads')).create();
  });
  tearDown(() => deleteTempDirectory(temp));

  File left(String name, Duration age) => File(p.join(uploads.path, name))
    ..writeAsStringSync('content')
    ..setLastModifiedSync(DateTime.now().subtract(age));

  Future<ServerEngine> served() async {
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
      getSystemTempDirectory: () => temp,
    );
    addTearDown(engine.stop);
    return engine;
  }

  test('a server that starts deletes the uploads left for a day, and nothing '
      'else', () async {
    const day = Duration(days: 1);
    final old = [
      left('upload-1766700000000000-1a2b3c4d', day * 2),
      left('upload-1766700000000001-0', day + const Duration(minutes: 5)),
    ];
    final kept = [
      // Of a server beside this one.
      left('upload-1766700000000002-ffffffff', Duration.zero),
      left('upload-1766700000000003-ab', day - const Duration(minutes: 5)),
      // Not named by us.
      left('upload-1766700000000004-ab.pdf', day * 30),
      left('my-upload-1766700000000005-ab', day * 30),
      left('upload-notes-ab', day * 30),
      left('upload-1766700000000006-123456789', day * 30),
      left('report', day * 30),
    ];
    final directory = Directory(
      p.join(uploads.path, 'upload-1766700000000007-ab'),
    )..createSync();
    final inside = left(
      p.join('upload-1766700000000007-ab', 'upload-1766700000000008-ab'),
      day * 30,
    );

    await served();
    final watch = Stopwatch()..start();
    while (old.any((file) => file.existsSync()) &&
        watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect([for (final file in old) file.existsSync()], [false, false]);
    // It may still be at the others.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    for (final file in [...kept, inside]) {
      expect(file.existsSync(), isTrue, reason: file.path);
    }
    expect(directory.existsSync(), isTrue);
  });

  test('a server starts without a directory of uploads, and makes '
      'none', () async {
    await uploads.delete();
    await served();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(uploads.existsSync(), isFalse);
  });
}
