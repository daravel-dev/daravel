import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What the near copy of the `process` store (`CACHE_PROCESS_L1_TTL`) gives
/// for a value that does not cross as JSON, between the isolates of a
/// server: the isolate that stored it reads its own object, not a copy, as
/// the guide says (docs/guide/background.md, "do not change it after you
/// cache or read it"). These tests pin that down; without a near copy, and for a
/// JSON-shaped value, every read is a copy.
void main() {
  late Coordinator coordinator;

  setUp(() => coordinator = createStandardCoordinator());
  tearDown(() => coordinator.close());

  /// In an isolate of its own, as a worker of the server does: stores a
  /// list through `put` (or `remember`), changes the list it holds, and
  /// reads it again. Answers whether the read gave the same object, what it
  /// held, and what the coordinator holds.
  Future<(bool, String, String)> storeAndChange(
    SendPort port, {
    required bool nearCopy,
    required bool typed,
    bool remember = false,
  }) => Isolate.run(() async {
    final channel = RemoteCoordinatorChannel(port);
    try {
      final cache = CacheRepository(
        ProcessStore(
          channel,
          l1Ttl: nearCopy ? const Duration(minutes: 5) : null,
        ),
      );
      const ttl = Duration(minutes: 5);
      final List<Object?> value = typed ? <String>['a'] : <Object?>['a'];
      if (remember) {
        await cache.remember<List<Object?>>('list', ttl, () => value);
      } else {
        await cache.put('list', value, ttl: ttl);
      }
      value.add('changed later');
      final read = await cache.get<List<Object?>>('list');
      return (
        identical(read, value),
        '$read',
        '${await cache.withoutNearCache().get<List<Object?>>('list')}',
      );
    } finally {
      channel.close();
    }
  });

  /// What another isolate, with a near copy of its own, reads twice, having
  /// changed what the first read gave it.
  Future<(String, String)> readTwiceElsewhere(SendPort port) =>
      Isolate.run(() async {
        final channel = RemoteCoordinatorChannel(port);
        try {
          final cache = CacheRepository(
            ProcessStore(channel, l1Ttl: const Duration(minutes: 5)),
          );
          final first = (await cache.get<List<Object?>>('list'))!;
          final before = '$first';
          first.add('changed here');
          return (before, '${await cache.get<List<Object?>>('list')}');
        } finally {
          channel.close();
        }
      });

  for (final remember in [false, true]) {
    test(
      'the isolate that stored a typed value (${remember ? 'remember' : 'put'}) '
      'reads its own object from the near copy, another isolate the value '
      'as it was stored',
      () async {
        final (same, read, stored) = await storeAndChange(
          coordinator.listen(),
          nearCopy: true,
          typed: true,
          remember: remember,
        );
        expect(same, isTrue);
        expect(read, '[a, changed later]');
        expect(stored, '[a]', reason: 'what it reads once the near copy ends');
        expect(await readTwiceElsewhere(coordinator.listen()), (
          '[a]',
          // Its near copy is one object too, shared by the reads there.
          '[a, changed here]',
        ));
      },
    );
  }

  test('without a near copy the isolate that stored it reads a copy', () async {
    expect(
      await storeAndChange(coordinator.listen(), nearCopy: false, typed: true),
      (false, '[a]', '[a]'),
    );
  });

  test('a JSON-shaped value is a fresh object on every read, from the near '
      'copy too', () async {
    expect(
      await storeAndChange(coordinator.listen(), nearCopy: true, typed: false),
      (false, '[a]', '[a]'),
    );
    expect(await readTwiceElsewhere(coordinator.listen()), ('[a]', '[a]'));
  });
}
