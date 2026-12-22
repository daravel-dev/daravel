import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// What happens to a request that takes the place of an ended entry.
enum _Trouble { lockLost, refreshFails, forgetFails, none }

/// Holds a damaged entry that is past its time, and gives the request that
/// takes its place [trouble] once.
final class _EndedStore
    implements LockRefreshingCacheStore, StrictReadCacheStore {
  _EndedStore(this.trouble);

  _Trouble trouble;
  final MemoryStore _memory = MemoryStore();
  bool _damaged = true;
  String? _lock;

  /// What the request put in the place of the entry.
  late (String, Object?) placed;

  Never _fail() {
    trouble = _Trouble.none;
    throw const SocketException('cache unreachable');
  }

  /// Puts it there again, as another request that stood still would.
  Future<bool> placeAgain() => _memory.add(placed.$1, placed.$2);

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) => _memory.get(key);

  @override
  Future<Object?> getStrict(String key) async => _damaged
      ? throw const DamagedCacheEntryException('/cache/entry.json')
      : await _memory.get(key);

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    if (_damaged) {
      _damaged = false;
      placed = (key, value);
    }
    if (trouble == _Trouble.lockLost) {
      trouble = _Trouble.none;
      await _memory.forceReleaseLock(_lock!);
    }
    return _memory.add(key, value, ttl: ttl);
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _memory.put(key, value, ttl: ttl);

  @override
  Future<bool> forget(String key) async =>
      trouble == _Trouble.forgetFails ? _fail() : await _memory.forget(key);

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _memory.acquireLock(_lock = name, owner, ttl);

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async =>
      trouble == _Trouble.refreshFails
      ? _fail()
      : await _memory.refreshLock(name, owner, ttl);

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _memory.releaseLock(name, owner);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `RouteEntry.idempotent()` when what the store kept of an answer can no
/// longer be read. A record is written after the handler, so there was a run.
void main() {
  late Directory dir;
  late Application app;
  late MemoryHandler log;
  late int runs;
  late _EndedStore ended;
  Future<void> Function()? during;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('idempotent_damaged_');
  });
  tearDown(() => deleteTempDirectory(dir));

  Future<void> boot(String store, [_Trouble trouble = _Trouble.none]) async {
    runs = 0;
    during = null;
    ended = _EndedStore(trouble);
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': store,
          'LOG_CHANNEL': 'null',
        })
        .withCacheStore('ended', (_) => ended)
        .withRouting(
          apiPrefix: '',
          api: (r) => r.post('/orders', (_) async {
            await during?.call();
            return Response.json({
              'order': ++runs,
              'card': 'ends in 4242',
            }, status: 201);
          }).idempotent(),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    log = await app.run(() async => Log.spy());
    await app.run(
      () async => const CreateCacheTable().up(
        SchemaBuilder(await app.container.make<DatabaseManager>().executor()),
      ),
    );
  }

  Future<Response> send() => app.handle(
    Request.fake(
      method: 'POST',
      path: '/orders',
      json: const {'item': 'tea'},
      headers: {'accept': 'application/json', 'idempotency-key': 'key-1'},
    ),
  );

  /// The one entry that the `file` store holds.
  File entry() => dir
      .listSync(recursive: true)
      .whereType<File>()
      .singleWhere((file) => file.path.endsWith('.json'));

  Future<void> change(String Function(String value) to) => app.run(() async {
    final value = (await DB.table('cache').first())!['value']! as String;
    await DB.table('cache').update({'value': to(value)});
  });

  final damages = <String, (String, Future<void> Function())>{
    'an empty file': ('file', () async => entry().writeAsBytesSync(const [])),
    'a file that was cut off': (
      'file',
      () async => entry().writeAsStringSync(
        entry().readAsStringSync().substring(0, 60),
      ),
    ),
    'a row that was cut off': (
      'database',
      () => change((value) => value.substring(0, 60)),
    ),
    'a row of another program': ('database', () => change((_) => 's:2:"hi";')),
    'a row that holds something else': (
      'database',
      () => change((_) => jsonEncode({'v': 5})),
    ),
    'a row whose record was cut off': (
      'database',
      () => change((value) {
        final record = (jsonDecode(value) as Map<String, Object?>)['v']!;
        return jsonEncode({'v': '$record'.substring(0, 60)});
      }),
    ),
  };

  for (final MapEntry(key: name, value: (store, damage)) in damages.entries) {
    test('$name: a final 409, and the handler does not run again', () async {
      await boot(store);
      expect((await send()).status, 201);
      await damage();
      for (var i = 0; i < 2; i++) {
        final repeat = await send();
        final body = await repeat.bodyText();
        expect((repeat.status, runs), (409, 1), reason: body);
        expect(repeat.headers['idempotency-replayed'], 'true');
        expect(repeat.headers.has('retry-after'), isFalse);
        expect(body, contains('before you send it again with a new key'));
      }
      final entries = [
        for (final record in log.records)
          if (record.message.startsWith('Idempotency:')) record,
      ];
      expect(entries, hasLength(2));
      final line = '${entries.first.message} ${entries.first.error ?? ''}';
      expect(line, contains('POST /orders'));
      expect(line, contains('[$store]'));
      // Not the answer, nor the key the client chose.
      expect(line, isNot(anyOf(contains('4242'), contains('key-1'))));
      final name = RegExp("'(idempotency:[0-9a-f]{64})'").firstMatch(line)![1]!;
      await app.run(() => Cache.store(store).forget(name));
      expect(((await send()).status, runs), (201, 2));
    });
  }

  test('a damaged file ends with the lifetime of the key, and the key keeps '
      'its next answer', () async {
    await boot('file');
    await send();
    final file = entry()..writeAsBytesSync(const []);
    final now = DateTime.now();
    file.setLastModifiedSync(now.subtract(const Duration(hours: 23)));
    expect((await send()).status, 409);
    file.setLastModifiedSync(now.subtract(const Duration(hours: 25)));
    expect(((await send()).status, runs), (201, 2));
    final repeat = await send();
    expect((repeat.status, runs), (201, 2));
    expect(repeat.headers['idempotency-replayed'], 'true');
  });

  test('a request that lost its lock at a damaged entry past its time does '
      'not run, and leaves the key taken', () async {
    await boot('ended', _Trouble.lockLost);
    expect(((await send()).status, runs), (503, 0));
    expect(((await send()).status, runs), (409, 0));
  });

  for (final trouble in [_Trouble.refreshFails, _Trouble.forgetFails]) {
    test('a request that could not reach the store at a damaged entry past '
        'its time leaves the key free (${trouble.name})', () async {
      await boot('ended', trouble);
      final refused = await send();
      expect((refused.status, runs), (503, 0));
      expect(refused.headers['retry-after'], '1');
      expect(((await send()).status, runs), (201, 1));
      final repeat = await send();
      expect((repeat.status, runs), (201, 1));
      expect(repeat.headers['idempotency-replayed'], 'true');
    });
  }

  test('what takes the place of an ended entry does not keep the answer of a '
      'request that runs from being stored', () async {
    await boot('ended');
    // Another request that found the ended entry too, and stood still.
    during = () async => expect(await ended.placeAgain(), isTrue);
    expect(((await send()).status, runs), (201, 1));
    final repeat = await send();
    expect((repeat.status, runs), (201, 1));
    expect(repeat.headers['idempotency-replayed'], 'true');
  });

  test('a damaged row ends with the lifetime of the key', () async {
    await boot('database');
    await send();
    await change((value) => value.substring(0, 60));
    expect((await send()).status, 409);
    await app.run(() => DB.table('cache').update({'expiration': 1}));
    expect(((await send()).status, runs), (201, 2));
  });
}
