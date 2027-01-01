import 'dart:io';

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
}
