@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// Two inserts of a key that a third session has inserted and takes back both
/// get a shared lock on its place, and each waits for the other to give it
/// up: InnoDB ends one of them (1213). That is no answer to whoever asked for
/// a lock or a counter of the cache.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';
  if (url.isEmpty) {
    test('needs DARAVEL_TEST_MYSQL', () {}, skip: true);
    return;
  }
  const cache = 'dead_cache', locks = 'dead_cache_locks';
  late DatabaseManager third;
  late List<DatabaseManager> two;
  late List<DatabaseStore> stores;

  DatabaseManager open() => DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'mysql',
      connections: {'mysql': ConnectionConfig.fromUrl(url)},
    ),
    drivers: {'mysql': MySqlDriver.fromConfig},
  );

  setUp(() async {
    third = open();
    two = [open(), open()];
    addTearDown(() async {
      await third.unprepared('DROP TABLE IF EXISTS $cache, $locks');
      for (final db in [third, ...two]) {
        await db.closeAll();
      }
    });
    await third.unprepared('DROP TABLE IF EXISTS $cache, $locks');
    final schema = SchemaBuilder(await third.executor());
    await schema.create(cache, (table) {
      table.string('key').primary();
      table.mediumText('value');
      table.integer('expiration').index();
    });
    await schema.create(locks, (table) {
      table.string('key').primary();
      table.string('owner');
      table.integer('expiration').index();
    });
    stores = [
      for (final db in two)
        DatabaseStore(db, table: cache, lockTable: locks, pruneLottery: (0, 1)),
    ];
  });

  /// What both get, who wait for the row [key] of [table] that is taken back.
  Future<List<Object?>> collide(
    String table,
    Map<String, Object?> row,
    Future<Object?> Function(int which) work,
  ) async {
    late List<Future<Object?>> both;
    await expectLater(
      third.transaction(() async {
        await third.table(table).insert({...row, 'expiration': 2000000000});
        both = [
          for (var i = 0; i < 2; i++)
            work(i).then<Object?>((it) => it, onError: (Object error) => error),
        ];
        // Until both wait for the row; the lock wait is not over by then.
        await Future<void>.delayed(const Duration(milliseconds: 500));
        throw const FormatException('taken back');
      }),
      throwsFormatException,
    );
    return Future.wait(both).timeout(const Duration(seconds: 15));
  }

  test('one of two gets the lock, and the other hears no', () async {
    for (var i = 0; i < 5; i++) {
      final got = await collide(locks, {
        'key': 'k$i',
        'owner': 'third',
      }, (which) => stores[which].acquireLock('k$i', 'o$which', 1.minutes));
      expect(got, unorderedEquals([true, false]));
    }
  });

  test('one of two adds the value', () async {
    for (var i = 0; i < 5; i++) {
      final got = await collide(cache, {
        'key': 'k$i',
        'value': '',
      }, (which) => stores[which].add('k$i', which, ttl: 1.minutes));
      expect(got, unorderedEquals([true, false]));
      expect(await stores[0].get('k$i'), got.indexOf(true));
    }
  });

  test('both count', () async {
    for (var i = 0; i < 5; i++) {
      final got = await collide(cache, {
        'key': 'k$i',
        'value': '',
      }, (which) => stores[which].increment('k$i'));
      expect(got, unorderedEquals([1, 2]));
      expect(await stores[0].get('k$i'), 2);
    }
  });

  test('in a transaction of the application it is that of the transaction, '
      'which begins again only when it is told to', () async {
    var begun = 0;
    final got = await collide(
      cache,
      {'key': 'k', 'value': ''},
      (which) => two[which].transaction(() {
        begun++;
        return stores[which].add('k', which, ttl: 1.minutes);
      }),
    );
    expect(got, unorderedEquals([true, isA<QueryException>()]));
    expect(begun, 2);
  });
}
