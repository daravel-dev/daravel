import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha1;
import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `flush()` of the file store deletes what the store made and nothing else:
/// its directory may hold more, and `CACHE_PATH=` names the application's own.
void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('daravel_flush_'));
  tearDown(() => root.deleteSync(recursive: true));

  List<String> files() => [
    for (final file in root.listSync(recursive: true).whereType<File>())
      if (!p.split(p.relative(file.path, from: root.path)).contains('mutex'))
        p.posix.joinAll(p.split(p.relative(file.path, from: root.path))),
  ]..sort();

  void write(List<String> names) {
    for (final name in names) {
      File(p.join(root.path, name))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('kept');
    }
  }

  test('an empty CACHE_PATH costs the application none of its files', () async {
    const own = ['.env', 'database/database.sqlite', 'storage/app/a.pdf'];
    write(own);
    final app = Application.configure(basePath: root.path).withEnv({
      'APP_ENV': 'testing',
      'CACHE_STORE': 'file',
      'CACHE_PATH': '',
    }).create();
    await app.boot();
    addTearDown(app.shutdown);
    final cache = app.container.make<CacheManager>().store();
    await cache.put('a', 1);
    await cache.flush();
    expect(await cache.get<Object?>('a'), isNull);
    expect(files(), own);
  });

  test('what is beside the entries stays', () async {
    const beside = ['.gitignore', 'data/3f/a1/laravel', 'sessions/abc'];
    write(beside);
    final store = FileStore(root.path);
    for (var i = 0; i < 20; i++) {
      await store.put('key $i', i);
    }
    await store.flush();
    expect(files(), beside);
  });

  test('a directory of two letters is the store\'s by what is in it', () async {
    const own = ['be/3f/a1', 'db/schema.sql', 'fe/index.html'];
    write(own);
    final store = FileStore(root.path);
    // Entries in those three, and in some others.
    for (var i = 0; i < 3000; i++) {
      final directory = '${sha1.convert(utf8.encode('key $i'))}'.substring(
        0,
        2,
      );
      if (i < 20 || const {'be', 'db', 'fe'}.contains(directory)) {
        await store.put('key $i', i);
      }
    }
    expect(
      Directory(p.join(root.path, 'db')).listSync(),
      hasLength(greaterThan(1)),
    );
    await store.flush();
    expect(files(), own);
    expect(
      {for (final entry in root.listSync()) p.basename(entry.path)},
      {'be', 'db', 'fe', 'mutex'},
      reason: 'a directory of entries alone goes whole',
    );
  });

  test('a directory in upper case is flushed too', () async {
    final store = FileStore(root.path);
    for (var i = 0; i < 20; i++) {
      await store.put('key $i', i);
    }
    for (final entry in root.listSync()) {
      final name = p.basename(entry.path);
      if (name.length == 2) {
        entry.renameSync(p.join(root.path, name.toUpperCase()));
      }
    }
    await store.flush();
    expect(files(), isEmpty);
  });
}
