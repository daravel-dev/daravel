@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

/// What one borrower of a pooled connection leaves on it is gone for the next.
///
/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`;
/// skipped without it.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres session (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }

  Future<PostgresDriver> open([
    PostgresClient client = PostgresClient.daravel,
  ]) async {
    final uri = Uri.parse(url);
    final driver = PostgresDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: uri.userInfo.split(':').first,
      password: Uri.decodeComponent(uri.userInfo.split(':').last),
      maxConnections: 1,
      client: client,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  /// It came to the `RAISE`, and so past what it left before.
  final failed = throwsA(
    isA<Exception>().having((e) => '$e', 'text', contains('P0001')),
  );

  /// Whether another session can take the advisory lock [key] now.
  Future<bool> isFree(int key) async {
    final other = await open();
    return await other.transaction(
          (tx) async => (await tx.select(
            'SELECT pg_try_advisory_xact_lock($key) AS free',
          )).single['free'],
        ) ==
        true;
  }

  group('a procedure', () {
    late PostgresDriver db;
    setUp(() async {
      db = await open();
      await db.unprepared(r'''
        CREATE OR REPLACE PROCEDURE left_tune() LANGUAGE plpgsql AS $$
        BEGIN SET work_mem = '7777kB'; END $$;
        CREATE OR REPLACE PROCEDURE left_lock() LANGUAGE plpgsql AS $$
        BEGIN PERFORM pg_advisory_lock(918273); END $$;
        CREATE OR REPLACE PROCEDURE left_fail() LANGUAGE plpgsql AS $$
        BEGIN PERFORM pg_advisory_lock(918273); RAISE 'back'; END $$;
      ''');
      addTearDown(
        () => db.unprepared(
          'DROP PROCEDURE left_tune(); DROP PROCEDURE left_lock(); '
          'DROP PROCEDURE left_fail()',
        ),
      );
    });

    Future<Object?> workMem() async =>
        (await db.select('SHOW work_mem')).single['work_mem'];

    test('leaves no setting', () async {
      // One that no database has by default: else it could stay unseen.
      const set = '7777kB';
      final before = await workMem();
      expect(before, isNot(set));
      await db.execute('CALL left_tune()');
      expect(await workMem(), before);
      await db.transaction((tx) async {
        await tx.execute('CALL left_tune()');
        final within = (await tx.select('SHOW work_mem')).single['work_mem'];
        expect(within, set);
      });
      expect(await workMem(), before);
    });

    test('leaves no advisory lock', () async {
      await db.execute('CALL left_lock()');
      expect(await isFree(918273), isTrue);
    });

    test('leaves no advisory lock behind a rollback', () async {
      await expectLater(
        db.transaction((tx) async {
          await tx.execute('CALL left_lock()');
          throw StateError('back');
        }),
        throwsStateError,
      );
      expect(await isFree(918273), isTrue);
    });

    for (final (how, sql) in [
      ('alone', 'CALL left_fail()'),
      ('behind a comment', '/* of a job */ CALL left_fail()'),
      ('in a script', 'SELECT 1; CALL left_fail()'),
    ]) {
      test('that fails leaves no advisory lock, $how', () async {
        await expectLater(db.unprepared(sql), failed);
        expect(await isFree(918273), isTrue, reason: 'as a script');
        if (how == 'in a script') {
          return;
        }
        await expectLater(db.execute(sql), failed);
        expect(await isFree(918273), isTrue, reason: 'as a statement');
        await expectLater(db.transaction((tx) => tx.execute(sql)), failed);
        expect(await isFree(918273), isTrue, reason: 'in a transaction');
      });
    }
  });

  test('a statement prepared in a DO that fails is gone', () async {
    final db = await open();
    const sql =
        r"DO $$ BEGIN EXECUTE 'PREPARE left_report AS SELECT 42'; "
        r"RAISE 'back'; END $$";
    await expectLater(db.execute(sql), failed);
    await db.execute('PREPARE left_report AS SELECT 99');
    await expectLater(db.transaction((tx) => tx.execute(sql)), failed);
    await db.execute('PREPARE left_report AS SELECT 99');
  });

  for (final (how, sql) in [
    ('PREPARE', 'PREPARE left_report AS SELECT 42'),
    ('DO', r"DO $$ BEGIN EXECUTE 'PREPARE left_report AS SELECT 42'; END $$"),
  ]) {
    test(
      'a statement prepared with $how is gone, also after a rollback',
      () async {
        final db = await open();
        await expectLater(
          db.transaction((tx) async {
            await tx.execute(sql);
            throw StateError('back');
          }),
          throwsStateError,
        );
        await db.execute('PREPARE left_report AS SELECT 99');
      },
    );
  }

  test(
    'an advisory lock taken by a statement that failed is given back',
    () async {
      final db = await open();
      const sql = 'SELECT 1 / (pg_try_advisory_lock(918274)::int - 1)';
      await expectLater(db.select(sql), throwsA(isA<Exception>()));
      expect(await isFree(918274), isTrue, reason: 'alone');
      await expectLater(
        db.transaction((tx) => tx.select(sql)),
        throwsA(isA<Exception>()),
      );
      expect(await isFree(918274), isTrue, reason: 'in a transaction');
      await expectLater(db.unprepared(sql), throwsA(isA<Exception>()));
      expect(await isFree(918274), isTrue, reason: 'in a script');
    },
  );

  for (final client in PostgresClient.values) {
    test('bytes, a list and JSON are those of the call '
        '(client ${client.name})', () async {
      final db = await open(client);
      await db.execute(
        'CREATE TABLE IF NOT EXISTS left_values (b bytea, l int[], j jsonb)',
      );
      addTearDown(() => db.execute('DROP TABLE left_values'));
      final release = Completer<void>();
      final holds = db.transaction((tx) async {
        await tx.select('SELECT 1');
        await release.future;
      });
      final bytes = Uint8List.fromList([1, 2, 3]);
      final list = [1, 2, 3];
      // As a decoder or a merge leaves them: maps of any type.
      final inner = <Object?, Object?>{'n': 1};
      final json = <String, Object?>{
        'a': [1],
        'inner': inner,
      };
      final insert = db.execute(
        r'INSERT INTO left_values VALUES ($1, $2, $3)',
        [bytes, list, json],
      );
      final typed = db.execute(r'INSERT INTO left_values VALUES ($1, $2, $3)', [
        pg.TypedValue(pg.Type.byteArray, bytes),
        pg.TypedValue(pg.Type.integerArray, list),
        pg.TypedValue(pg.Type.jsonb, json),
      ]);
      bytes[0] = 99;
      list[0] = 99;
      (json['a']! as List<Object?>)[0] = 99;
      inner['n'] = 99;
      release.complete();
      await holds;
      await insert;
      await typed;
      final rows = await db.select('SELECT * FROM left_values');
      expect(rows, hasLength(2));
      for (final (i, row) in rows.indexed) {
        final reason = i == 0 ? 'plain' : 'typed';
        expect(row['b'], [1, 2, 3], reason: reason);
        expect(row['l'], [1, 2, 3], reason: reason);
        expect(row['j'], {
          'a': [1],
          'inner': {'n': 1},
        }, reason: reason);
      }
    });

    test('the last of two columns with one name gives value and type '
        '(client ${client.name})', () async {
      final db = await open(client);
      await db.unprepared(
        "DROP TYPE IF EXISTS left_mood; CREATE TYPE left_mood AS ENUM ('ok')",
      );
      addTearDown(() => db.execute('DROP TYPE left_mood'));
      const sql = "SELECT NULL::macaddr AS v, 'ok'::left_mood AS v";
      const alone = "SELECT 'ok'::left_mood AS v";
      expect(
        '${(await db.select(sql)).single['v']}',
        '${(await db.select(alone)).single['v']}',
      );
      expect(
        (await db.select(
          "SELECT 'ok'::left_mood AS v, '08:00:2b:01:02:03'::macaddr AS v",
        )).single['v'],
        '08:00:2b:01:02:03',
      );
    });

    test('a report that throws does not undo what is done '
        '(client ${client.name})', () async {
      final db = await open(client);
      db.queryWaited = (_) => throw StateError('metrics');
      expect(await db.select('SELECT 1 AS a'), [
        {'a': 1},
      ]);
      await db.execute("SET application_name = 'left'"); // Needs a reset.
      expect(await db.execute('SELECT 1'), 1);
      // An error that cannot even be told.
      db.queryWaited = (_) => throw _Unspeakable();
      expect(await db.execute('SELECT 1'), 1);
    });
  }

  test('a moment written in two pieces is that of each run', () async {
    final db = await open();
    const sql = "SELECT 'no'\n'w'::timestamptz AS at";
    final seen = <Object?>{};
    for (var i = 0; i < 6; i++) {
      seen.add('${(await db.select(sql)).single['at']}');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(seen, hasLength(6));
  });
}

/// An error that fails as somebody asks what it says.
final class _Unspeakable implements Exception {
  @override
  String toString() => throw StateError('missing context');
}
