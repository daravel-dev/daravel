@Tags(['security'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../auth/auth_test.dart' show CreateUsers, TestUser;

/// `CACHE_STORE=file`, over the guard: what a request with a token gets
/// when the file of its revocation is damaged.
void main() {
  test('a token whose revocation is damaged is refused, others '
      'work', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_jwt_damaged');
    addTearDown(() => dir.deleteSync(recursive: true));
    final app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'CACHE_STORE': 'file',
        })
        .withLogLevel(LogLevel.emergency)
        .withMigrations(const [CreateUsers()])
        .withAuth(
          (auth) => auth.jwt<TestUser>(
            'jwt',
            ModelUserProvider<TestUser>(TestUser.definition),
          ),
        )
        .withRouting(
          web: (router) =>
              router.get('/me', (_) => 'me').middleware(['auth:jwt']),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() => App.make<Migrator>().run());
    final [revoked, good] = await app.run(() async {
      final user = await TestUser.definition.query().create({
        'name': 'Ana',
        'email': 'ana@x.io',
        'password': 'x',
      });
      final guard = Auth.jwtGuard();
      return [await guard.issue(user), await guard.issue(user)];
    });
    Future<int> status(String token) async => (await app.handle(
      Request.fake(
        path: '/me',
        headers: {'authorization': 'Bearer $token', 'accept': 'text/html'},
      ),
    )).status;

    expect(await status(revoked), 200);
    await app.run(() => Auth.jwtGuard().invalidate(revoked));
    expect(await status(revoked), 401);

    final entry = dir
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((file) => file.path.endsWith('.json'));
    final whole = entry.readAsBytesSync();
    for (final damaged in [
      const <int>[],
      List.filled(whole.length, 0),
      whole.sublist(0, whole.length ~/ 2),
    ]) {
      entry.writeAsBytesSync(damaged);
      expect(await status(revoked), 401, reason: '${damaged.length} bytes');
      expect(await status(good), 200);
    }

    // There, and not readable, for root too: whether the token was revoked
    // is not known, and a 401 would log out whoever is not.
    entry.deleteSync();
    Directory(entry.path).createSync();
    expect(await status(revoked), 503);
    expect(await status(good), 200);
  });

  test('a revocation is flushed to the disk, before the rename and after, '
      'also when it waits behind other writes of its key; a put is '
      'not', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_jwt_flush');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = FileStore(dir.path, pruneInterval: null);
    final denylist = CacheJwtDenylist(() => store);
    final disk = _Disk();
    await IOOverrides.runWithIOOverrides(() async {
      await store.put('jwt_denylist:a', 1);
      expect(disk.writes, [false]);
      expect(disk.flushed, 0);
      final running = store.put('jwt_denylist:a', 2);
      await Future.wait([
        running,
        denylist.add('a', Clock.now().add(const Duration(hours: 1))),
        store.put('jwt_denylist:a', 3),
      ]);
      expect(disk.writes, [false, false, true]);
      expect(disk.flushed, 1);
      expect(await denylist.contains('a'), isTrue);
      expect(await denylist.contains('b'), isFalse);
    }, disk);
  }, onPlatform: const {'windows': Skip('no flush after the rename there')});

  test('a revocation ends with its token', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_jwt_end');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = FileStore(dir.path, pruneInterval: null);
    final denylist = CacheJwtDenylist(() => store);
    Clock.freeze();
    addTearDown(Clock.restore);
    await denylist.add('a', Clock.now().add(const Duration(minutes: 1)));
    expect(await denylist.contains('a'), isTrue);
    Clock.travel(const Duration(minutes: 2));
    expect(await denylist.contains('a'), isFalse);
  });
}

/// Notes how the files of a [FileStore] are written.
final class _Disk extends IOOverrides {
  /// Per write, whether it was flushed.
  final List<bool> writes = [];

  /// Files flushed by themselves, as after a rename.
  int flushed = 0;

  @override
  File createFile(String path) => _File(super.createFile(path), this);
}

final class _File implements File {
  _File(this._file, this._disk);

  final File _file;
  final _Disk _disk;

  @override
  String get path => _file.path;

  @override
  Directory get parent => _file.parent;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<Uint8List> readAsBytes() => _file.readAsBytes();

  @override
  Future<File> rename(String newPath) => _file.rename(newPath);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _Handle(await _file.open(mode: mode), _disk);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    _disk.writes.add(flush);
    return _file.writeAsString(contents, flush: flush);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Handle implements RandomAccessFile {
  _Handle(this._handle, this._disk);

  final RandomAccessFile _handle;
  final _Disk _disk;

  @override
  Future<RandomAccessFile> flush() {
    _disk.flushed++;
    return _handle.flush();
  }

  @override
  Future<void> close() => _handle.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
