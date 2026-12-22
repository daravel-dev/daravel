@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A denylist whose store cannot be read must not say "not revoked":
/// `CacheJwtDenylist` throws a 503 for every store, whether the store
/// throws by itself, fails open and can be read strictly, or is one of
/// another package written before [StrictReadCacheStore].
void main() {
  final unavailable = throwsA(
    isA<ServiceUnavailableHttpException>()
        .having((e) => e.status, 'status', 503)
        .having((e) => e.message, 'message', 'Service Unavailable')
        .having((e) => e.cause, 'cause', isNotNull),
  );

  test('a store that fails open is read strictly', () async {
    final store = _FailsOpen();
    final denylist = CacheJwtDenylist(() => store);
    await denylist.add('a', Clock.now().add(const Duration(hours: 1)));
    expect(await denylist.contains('a'), isTrue);
    expect(await denylist.contains('b'), isFalse);

    store.down = true;
    expect(await store.get('jwt_denylist:a'), isNull);
    await expectLater(denylist.contains('a'), unavailable);
    await expectLater(denylist.contains('b'), unavailable);
  });

  test('so is one behind tags, the ids of the tags included', () async {
    final store = _FailsOpen();
    final tagged = TagSetCacheStore(store, const ['x']);
    final denylist = CacheJwtDenylist(() => tagged);
    await denylist.add('a', Clock.now().add(const Duration(hours: 1)));
    expect(await denylist.contains('a'), isTrue);
    final ids = {...store.values};

    store.down = true;
    await expectLater(denylist.contains('a'), unavailable);
    expect(store.values, ids, reason: 'the tags keep their ids');
    store.down = false;
    expect(await denylist.contains('a'), isTrue);
  });

  test('a store without strict reads is read as it is: its error is a '
      '503', () async {
    final denylist = CacheJwtDenylist(_Throws.new);
    await expectLater(denylist.contains('a'), unavailable);
  });

  test('a coordinator that does not answer is a 503', () async {
    final denylist = CacheJwtDenylist(() => ProcessStore(_TimingOutChannel()));
    await expectLater(denylist.contains('a'), unavailable);
  });

  test('a revocation the file store cannot read is a 503, one that is not '
      'there is none', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_jwt_file');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = FileStore(dir.path, pruneInterval: null);
    final denylist = CacheJwtDenylist(() => store);
    expect(await denylist.contains('a'), isFalse);
    await denylist.add('a', Clock.now().add(const Duration(hours: 1)));
    expect(await denylist.contains('a'), isTrue);

    // A directory in its place: there, and not readable, for root too.
    final file = dir
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((f) => f.path.endsWith('.json'));
    file.deleteSync();
    Directory(file.path).createSync();
    expect(await store.get('jwt_denylist:a'), isNull);
    await expectLater(denylist.contains('a'), unavailable);
    await expectLater(store.manyStrict(['jwt_denylist:a']), throwsException);
  });

  test('an expired or foreign file is no revocation', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_jwt_file');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = FileStore(dir.path, pruneInterval: null);
    Clock.freeze();
    addTearDown(Clock.restore);
    await store.put('a', true, ttl: const Duration(seconds: 1));
    Clock.travel(const Duration(seconds: 2));
    expect(await store.getStrict('a'), isNull);
    await store.put('b', true);
    dir
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((f) => f.path.endsWith('.json'))
        .writeAsStringSync('not json');
    expect(await store.getStrict('b'), isNull);
  });

  test('the cause is in the text for the log only', () {
    const plain = ServiceUnavailableHttpException();
    expect('$plain', 'ServiceUnavailableHttpException: Service Unavailable');
    const caused = ServiceUnavailableHttpException('Down', 'refused');
    expect('$caused', 'ServiceUnavailableHttpException: Down (refused)');
    expect(caused.message, 'Down');
  });
}

/// A store whose reads take an outage for a miss, as Redis's do.
final class _FailsOpen implements StrictReadCacheStore {
  final Map<String, Object?> values = {};
  bool down = false;

  void _check() {
    if (down) {
      throw const SocketException('refused');
    }
  }

  @override
  Future<Object?> get(String key) async => down ? null : values[key];

  @override
  Future<Object?> getStrict(String key) async {
    _check();
    return values[key];
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    _check();
    values[key] = value;
  }

  // Writes that work while reads fail: a tag must not get a new id then.
  @override
  Future<void> forever(String key, Object? value) async => values[key] = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A store of another package that does not hide its errors.
final class _Throws implements CacheStore {
  @override
  Future<Object?> get(String key) async =>
      throw const SocketException('refused');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _TimingOutChannel implements CoordinatorChannel {
  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) => Future<Object?>.error(CoordinatorTimeoutException(service, timeout));
}
