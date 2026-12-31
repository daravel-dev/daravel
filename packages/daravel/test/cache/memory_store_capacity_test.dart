import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

/// At its limit a [MemoryStore] drops no value that is still good while it
/// holds one that has expired. It looked for expired ones once per
/// `maxEntries / 16` evictions only; in between the least recently used went,
/// expired or not: a revoked token of the JWT denylist, say.
void main() {
  late DateTime now;
  final dropped = <String>[];

  MemoryStore storeOf(int maxEntries) => MemoryStore(
    maxEntries: maxEntries,
    clock: () => now,
    onLiveEviction: dropped.add,
  );

  setUp(() {
    now = DateTime.utc(2026, 12, 31);
    dropped.clear();
  });

  const second = Duration(seconds: 1);

  test('values that expire after the store was full once go before live '
      'ones', () async {
    final store = storeOf(64);
    await store.put('revoked', 1, ttl: const Duration(hours: 1));
    for (var i = 0; i < 63; i++) {
      await store.put('short-$i', 1, ttl: second * (1 + i));
    }
    // One short value more each second, as one runs out.
    for (var i = 0; i < 200; i++) {
      now = now.add(second);
      await store.put('later-$i', 1, ttl: const Duration(seconds: 60));
    }
    expect(await store.get('revoked'), 1);
    expect(dropped, isEmpty);
    expect(store.size, lessThanOrEqualTo(64));
  });

  test('a value that was given more time stays, one given less goes', () async {
    final store = storeOf(3);
    await store.put('oldest', 1);
    await store.put('longer', 1, ttl: second);
    await store.put('shorter', 1, ttl: const Duration(hours: 1));
    await store.put('gone', 1, ttl: second);
    expect(dropped, ['oldest'], reason: 'nothing had expired');

    await store.touch('longer', const Duration(hours: 1));
    await store.touch('shorter', second);
    await store.forget('gone');
    await store.put('live', 1);
    now = now.add(second * 2);
    await store.put('new', 1);
    expect(dropped, ['oldest']);
    expect(await store.get('longer'), 1);
    expect(await store.get('shorter'), isNull);
    expect(await store.get('live'), 1);
  });

  test('a put into a full store does not walk past those dropped '
      'before', () async {
    // It did, up to as many as the store holds: twice the entries, four times
    // the work of as many puts.
    await expectLinear(64000, (n) {
      final store = MemoryStore(maxEntries: n);
      var next = 0;
      for (; next < n; next++) {
        unawaited(store.put('key-$next', next));
      }
      return () async {
        for (final end = next + n; next < end; next++) {
          await store.put('key-$next', next);
        }
        return store.size;
      };
    });
  });

  for (final (what, gone, first) in [
    ('', 64, false),
    (', nor behind one that is there', 300, true),
  ]) {
    test(
      'deadlines of entries that are gone hide no expired one$what',
      () async {
        final store = storeOf(1000);
        for (var i = 0; i < gone; i++) {
          await store.put('gone-$i', 1, ttl: second * 60);
        }
        await store.put('revoked', 1, ttl: const Duration(hours: 1));
        await store.put('spent', 1, ttl: second * 61);
        if (first) {
          await store.put('first', 1, ttl: second * 59);
        }
        for (var i = store.size; i < 1000 + gone; i++) {
          await store.put('key-$i', 1, ttl: const Duration(hours: 2));
        }
        expect(dropped, [for (var i = 0; i < gone; i++) 'gone-$i']);
        dropped.clear();
        now = now.add(second * 62);
        await store.put('new-1', 1);
        if (first) {
          await store.put('new-2', 1); // Two have expired.
        }
        expect(dropped, isEmpty);
      },
    );
  }

  test('nor do those of entries that were given more time', () async {
    final store = storeOf(1000);
    for (var i = 0; i < 1000; i++) {
      await store.put('key-$i', 1, ttl: second * (i < 999 ? 60 : 61));
    }
    await store.put('full', 1);
    expect(dropped, ['key-0']);
    for (var i = 1; i < 999; i++) {
      await store.touch('key-$i', const Duration(hours: 1));
    }
    await store.get('full');
    await store.get('key-999');
    dropped.clear();
    now = now.add(const Duration(minutes: 2));
    await store.put('new', 1);
    expect(dropped, isEmpty);
    expect(store.size, 1000);
    expect(await store.get('key-999'), isNull);
  });

  test('prune takes the expired ones of a store that was full', () async {
    final store = storeOf(10);
    for (var i = 0; i < 12; i++) {
      await store.put('key-$i', 1, ttl: second * (20 - i));
    }
    now = now.add(second * 13);
    expect(await store.pruneExpired(), 5, reason: 'key-7 to key-11');
    expect(await store.pruneExpired(), 0);
    for (var i = 2; i < 12; i++) {
      expect(await store.get('key-$i'), i < 7 ? 1 : null, reason: 'key-$i');
    }
  });

  test('whatever happens to it, a live value goes only when no expired one is '
      'left', () async {
    final random = Random(38);
    for (var round = 0; round < 30; round++) {
      dropped.clear();
      final limit = 1 + random.nextInt(40);
      final store = storeOf(limit);
      // What the store has to hold, least recently used first.
      final model = <String, DateTime?>{};
      final expected = <String>[];
      for (var step = 0; step < 600; step++) {
        now = now.add(Duration(milliseconds: random.nextInt(400)));
        bool live(String key) =>
            model.containsKey(key) && (model[key]?.isAfter(now) ?? true);
        final key = 'k${random.nextInt(limit * 3)}';
        final ttl = random.nextInt(4) == 0
            ? null
            : Duration(milliseconds: 1 + random.nextInt(8000));
        switch (random.nextInt(10)) {
          case 0:
            await store.forget(key);
            model.remove(key);
          case 1 when ttl != null:
            final found = await store.touch(key, ttl);
            expect(found, live(key));
            model.remove(key);
            if (found) {
              model[key] = now.add(ttl);
            }
          case 2:
            expect(await store.get(key), live(key) ? 1 : null);
            final until = model[key];
            if (live(key)) {
              model
                ..remove(key)
                ..[key] = until;
            }
          case 3 when random.nextInt(40) == 0:
            await store.flush();
            model.clear();
          case 4 when random.nextInt(10) == 0:
            await store.pruneExpired();
          default:
            await store.put(key, 1, ttl: ttl);
            model
              ..remove(key)
              ..[key] = ttl == null ? null : now.add(ttl);
            final alive = model.keys.where(live).toList();
            if (alive.length > limit) {
              expected.add(alive.first);
              model.remove(alive.first);
            }
        }
        expect(store.size, lessThanOrEqualTo(limit));
        expect(dropped, expected, reason: 'round $round, step $step');
      }
    }
  });
}
