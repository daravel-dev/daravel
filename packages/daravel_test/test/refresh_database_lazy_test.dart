import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// An application's own HTTP client and disks, which a file of tests may have
/// no settings for.
final class _Services extends ServiceProvider {
  const _Services(this.http, this.storage);

  final HttpClientFactory Function() http;
  final StorageManager Function() storage;

  @override
  void register(Container container) => container
    ..singleton<HttpClientFactory>((_) => http())
    ..singleton<StorageManager>((_) => storage());
}

/// `refreshDatabase` makes no client and no disks for the sake of their fakes:
/// what a test does not use may have nothing to be made of.
void main() {
  final dir = Directory.systemTemp.createTempSync('daravel_lazy_');
  tearDownAll(() => dir.deleteSync(recursive: true));

  Application create(_Services services) =>
      Application.configure(basePath: dir.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.emergency)
          .withProviders([services])
          .create();

  group('services that cannot be made here', () {
    final db = refreshDatabase(
      () => create(
        _Services(
          () => throw StateError('no credentials'),
          () => throw StateError('no bucket'),
        ),
      ),
    );

    db.test('are not asked for', () async {
      expect(await DB.table('migrations').count(), 0);
    });
  });

  group('services that a test is the first to use', () {
    final db = refreshDatabase(
      () => create(
        _Services(
          () => HttpClientFactory()..preventStrayRequests(true),
          () =>
              StorageManager(const StorageConfig(), basePath: dir.path)
                ..extend('local', () => MemoryDisk('made')),
        ),
      ),
    );
    Disk? fake;
    tearDownAll(
      () => db.app.run(() async {
        expect(fake, isNotNull);
        await expectLater(
          Http.get('http://a.test/'),
          throwsA(isA<StrayRequestException>()),
        );
        expect(Storage.disk('local'), isNot(same(fake)));
      }),
    );

    db.test('are as they were made after it', () async {
      Http.fake({'*a.test/*': Http.response('faked')});
      expect((await Http.get('http://a.test/')).body, 'faked');
      fake = Storage.fake('local');
      expect(Storage.disk('local'), same(fake));
    });
  });
}
