import 'dart:async';
import 'dart:io';

import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_errors.dart';
import 'package:daravel/src/database/postgres/pg_plain_write.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// Which writes keep one plan for any values, by their text, and what is sent
/// for them.
void main() {
  group('The text', () {
    test('of an insert of values, as the query builder writes it', () {
      for (final sql in [
        r'INSERT INTO "chirps" ("text", "author_id") VALUES ($1, $2)',
        r'INSERT INTO "a"."chirps" ("text") VALUES ($1) RETURNING "id"',
        r'INSERT INTO "chirps" ("a", "b") VALUES ($1, NULL), ($2, TRUE)',
        r'INSERT INTO "cost$" ("a", "b") VALUES (NULL, TRUE), (FALSE, $1)',
        'INSERT INTO "chirps" ("text") VALUES '
            '${[for (var i = 1; i <= 500; i++) '(\$$i)'].join(', ')}',
      ]) {
        final write = PgPlainWrite.of(sql);
        expect(write, isNotNull, reason: sql);
        expect(write!.keyCheck, isNull);
        expect(write.front(1), [same(pgPlanAsUsual)]);
      }
    });

    test('of an update or a delete by one column, which the server is asked '
        'about, again when a table may have changed', () {
      for (final (sql, table, column) in [
        (
          r'UPDATE "chirps" SET "text" = $1, "at" = NULL WHERE "id" = $2',
          '"chirps"',
          'id',
        ),
        (
          r'UPDATE "a"."chirps" SET "id" = $1 WHERE "id" = $2 RETURNING "id"',
          '"a"."chirps"',
          'id',
        ),
        (r'DELETE FROM "Chirps" WHERE "Key" = $1', '"Chirps"', 'Key'),
        (
          r'UPDATE "chirps" SET "text" = $1 WHERE "chirps"."id" = $2',
          '"chirps"',
          'id',
        ),
        (r'DELETE FROM "a"."b" WHERE "a"."b"."id" = $1', '"a"."b"', 'id'),
      ]) {
        final write = PgPlainWrite.of(sql)!;
        expect(write.keyCheck!.sql, contains("to_regclass('$table')"));
        expect(write.keyCheck!.sql, contains("attname = '$column'"));
        expect(write.front(1), [same(write.keyCheck)]);
        write.checked(1, isByKey: true);
        expect(write.front(1), [same(pgPlanAsUsual)]);
        expect(write.front(2), [same(write.keyCheck)]);
        write.checked(2, isByKey: false);
        expect(write.front(2), isEmpty);
      }
    });

    test('of nothing else', () {
      for (final sql in [
        r'SELECT * FROM "chirps" WHERE "id" = $1',
        r'INSERT INTO chirps (text) VALUES ($1)',
        r'INSERT INTO "chirps" ("text") VALUES (slow($1))',
        r'INSERT INTO "chirps" ("text") VALUES ($1::text)',
        'INSERT INTO "chirps" ("text") VALUES (NULL)',
        r'INSERT INTO "cost$" ("a$1") VALUES (TRUE), (NULL) RETURNING "b$1"',
        r'INSERT INTO "chirps" ("id") VALUES ($1) ON CONFLICT DO NOTHING',
        r'INSERT INTO "chirps" ("text") SELECT "text" FROM "old"',
        r'INSERT INTO "chirps" ("text") VALUES ($1) RETURNING *',
        r'INSERT INTO "chirps" ("text") VALUES ($1); COMMIT',
        r'UPDATE "chirps" SET "n" = "n" + 1 WHERE "id" = $1',
        r'UPDATE "chirps" SET "n" = $1',
        r'UPDATE "chirps" SET "n" = $1 WHERE "id" IN ($2)',
        r'UPDATE "chirps" SET "n" = $1 WHERE "id" = $2 AND "gone" IS NULL',
        r'UPDATE "chirps" SET "n" = $1 WHERE "id" > $2',
        r'''DELETE FROM "chi'rps" WHERE "id" = $1''',
        r'DELETE FROM "chi\rps" WHERE "id" = $1',
        r'DELETE FROM "chirps" WHERE "id" = $1 OR "id" = $2',
        'DELETE FROM "chirps"',
        '',
        'INSERT INTO "chirps" ("text") VALUES '
            '${[for (var i = 1; i <= 5000; i++) '(\$$i)'].join(', ')}',
      ]) {
        expect(PgPlainWrite.of(sql), isNull, reason: sql);
      }
    });
  });

  group('On the wire', () {
    const insert = r'INSERT INTO "t" ("a") VALUES ($1)';
    const update = r'UPDATE "t" SET "a" = $1 WHERE "id" = $2 RETURNING "id"';
    late _Server server;

    Future<PgWireConnection> open({
      bool plans = true,
      Duration queryTimeout = const Duration(seconds: 5),
    }) async {
      server = _Server();
      final fake = await FakePostgres.start(
        onBatch: (session, last) =>
            last == '' ? session.send(Reply.trusted) : server.answer(session),
        onCancel: (_) => server.cancelled.complete(),
      );
      addTearDown(fake.stop);
      final connection = PgWireConnection(
        PgSettings(
          endpoint: pg.Endpoint(
            host: '127.0.0.1',
            port: fake.port,
            database: 'd',
            username: 'u',
          ),
          sslMode: pg.SslMode.disable,
          securityContext: null,
          connectTimeout: const Duration(seconds: 2),
          queryTimeout: queryTimeout,
          applicationName: 'test',
          maxConnections: 1,
          keptStatements: 5,
          onOpen: (_) async {},
        ),
        PgStatements(),
      );
      await connection.connect();
      addTearDown(() => connection.close(force: true));
      connection.backendIs(4711);
      if (plans) {
        connection.plansEachTime();
      }
      return connection;
    }

    Future<PgWireConnection> warm() async {
      final connection = await open();
      for (var i = 0; i < 4; i++) {
        expect(await connection.execute(insert, ['x']), 1);
      }
      server.batches.clear();
      return connection;
    }

    test('the setting goes with a kept insert, prepared once, before its '
        'Sync', () async {
      final connection = await open();
      for (var i = 0; i < 6; i++) {
        expect(await connection.execute(insert, ['x']), 1);
      }
      expect(server.batches, [
        [insert],
        [insert],
        [insert],
        ['prepares plan', 'plan', insert],
        ['plan', insert],
        ['plan', insert],
      ]);
      expect(connection.isDirty, isFalse);
    });

    test('nothing goes along where the driver has not set the '
        'session', () async {
      final connection = await open(plans: false);
      for (var i = 0; i < 6; i++) {
        await connection.execute(insert, ['x']);
      }
      expect(server.batches, List.filled(6, [insert]));
    });

    test('nor in a transaction of any kind, or once the session was '
        'changed', () async {
      final connection = await warm();
      await connection.transaction((tx) => tx.execute(insert, ['x']));
      expect(server.batches, [
        ['BEGIN', insert],
        ['COMMIT'],
      ]);
      server.batches.clear();
      await connection.execute('BEGIN', const []);
      await connection.execute(insert, ['x']);
      await connection.execute('COMMIT', const []);
      await connection.execute(insert, ['x']);
      await connection.execute('SET a = 1', const []);
      expect(connection.isDirty, isTrue);
      await connection.execute(insert, ['x']);
      expect(server.batches, [
        ['BEGIN'],
        [insert],
        ['COMMIT'],
        ['plan', insert],
        ['SET a = 1'],
        [insert],
      ]);
      server.batches.clear();
      // The reset asks the driver to set it again, and this one does not.
      await connection.reset();
      for (var i = 0; i < 3; i++) {
        await connection.execute(insert, ['x']);
      }
      expect(server.batches, [
        ['DISCARD ALL'],
        ...List.filled(3, [insert]),
      ]);
    });

    test('an update asks for the key in front of itself, and its rows are its '
        'own', () async {
      for (final isKey in [true, false]) {
        final connection = await open();
        server.isKey = isKey;
        for (var i = 0; i < 6; i++) {
          expect(await connection.select(update, ['x', 1]), [
            {'id': 7},
          ]);
        }
        expect(server.batches.sublist(3), [
          ['key', update],
          if (isKey) ...[
            ['prepares plan', 'plan', update],
            ['plan', update],
          ] else ...[
            [update],
            [update],
          ],
        ]);
      }
    });

    test('a server that has forgotten the setting is told again, and the '
        'insert runs once', () async {
      final connection = await warm();
      server.names.clear();
      expect(await connection.execute(insert, ['x']), 1);
      expect(server.batches, [
        ['gone'],
        // And so is the insert.
        ['prepares plan', 'plan', 'gone'],
        [insert],
      ]);
      expect(server.ran, 5);
      server.batches.clear();
      await connection.execute(insert, ['x']);
      expect(server.batches, [
        ['plan', insert],
      ]);
    });

    test('a server that refuses it is not asked again, and the insert runs '
        'once', () async {
      final connection = await warm();
      server.refuses['plan'] = '42501';
      for (var i = 0; i < 2; i++) {
        expect(await connection.execute(insert, ['x']), 1);
      }
      expect(server.batches, [
        ['plan'],
        [insert],
        [insert],
      ]);
      expect(server.ran, 6);

      final other = await open();
      server.refuses['key'] = '42501';
      for (var i = 0; i < 5; i++) {
        expect(await other.select(update, ['x', 1]), [
          {'id': 7},
        ]);
      }
      expect(server.batches.sublist(3), [
        ['key'],
        [update],
        [update],
      ]);
      expect(server.ran, 5);
    });

    test('a server that always says it has forgotten the setting is told once, '
        'and the insert runs once', () async {
      final connection = await warm();
      server.refuses['plan'] = '26000';
      expect(
        await connection
            .execute(insert, ['x'])
            .timeout(
              const Duration(seconds: 2),
              onTimeout: () => fail('${server.batches.length} times'),
            ),
        1,
      );
      expect(server.batches, [
        ['plan'],
        ['prepares plan', 'plan'],
        [insert],
      ]);
      expect(server.ran, 5);
    });

    test('its refusal is not told when the connection ends before the insert '
        'can be sent again, nor that of an old statement', () async {
      for (final (at, code) in [
        ('plan', '42501'),
        ('plan', '26000'),
        (insert, '0A000'),
        (insert, '26000'),
      ]) {
        final connection = await warm();
        server
          ..refuses[at] = code
          ..hangsUp = true;
        await expectLater(
          connection.execute(insert, ['x']),
          throwsA(
            isA<pg.PgException>()
                .having((e) => e, 'class', isNot(isA<pg.ServerException>()))
                .having(
                  (e) => e.message,
                  'message',
                  startsWith(pgNotSentAgain),
                ),
          ),
          reason: '$at $code',
        );
        expect(server.ran, 4);
      }
      // An error of the insert itself is told, whatever comes after it.
      final connection = await warm();
      server
        ..refuses[insert] = '23505'
        ..hangsUp = true;
      await expectLater(
        connection.execute(insert, ['x']),
        throwsA(isA<pg.UniqueViolationException>()),
      );
    });

    test('one that was stopped in front of the insert, or at it, does not run '
        'again', () async {
      for (final at in ['plan', insert]) {
        for (final code in ['57014', if (at == insert) '23505']) {
          final connection = await warm();
          server.refuses[at] = code;
          await expectLater(
            connection.execute(insert, ['x']),
            throwsA(
              isA<pg.ServerException>().having((e) => e.code, 'code', code),
            ),
          );
          expect(server.batches, [
            ['plan', if (at == insert) insert],
          ]);
          server
            ..refuses.clear()
            ..batches.clear();
          expect(await connection.execute(insert, ['x']), 1);
          expect(server.batches, [
            ['plan', insert],
          ]);
        }
      }
    });

    test('its time is that of the insert', () async {
      final connection = await open(
        queryTimeout: const Duration(milliseconds: 200),
      );
      for (var i = 0; i < 4; i++) {
        await connection.execute(insert, ['x']);
      }
      server
        ..batches.clear()
        ..waits = server.cancelled.future
        ..refuses['plan'] = '57014';
      await expectLater(
        connection.execute(insert, ['late']),
        throwsA(anything),
      );
      expect(server.cancelled.isCompleted, isTrue);
      expect(server.batches, [
        ['plan'],
      ]);
      server
        ..waits = null
        ..refuses.clear();
      expect(await connection.execute(insert, ['x']), 1);
    });

    test('it does not run after its time when what goes in front was refused, '
        'though no timer has said so yet', () async {
      const limit = Duration(milliseconds: 200);
      final connection = await open(queryTimeout: limit);
      for (var i = 0; i < 4; i++) {
        await connection.execute(insert, ['x']);
      }
      server
        ..batches.clear()
        ..refuses['plan'] = '42501'
        // The answer is there in time, and is read too late.
        ..then = () => sleep(limit * 1.5);
      await expectLater(
        connection.execute(insert, ['late']),
        throwsA(isA<TimeoutException>()),
      );
      expect(server.batches, [
        ['plan'],
      ]);
      expect(server.ran, 4);
      server.then = null;
      expect(await connection.execute(insert, ['x']), 1);
      expect(server.ran, 5);
    });
  });
}

/// Answers message by message as a server does, and skips the rest up to the
/// Sync after an error.
final class _Server {
  /// What each batch ran, up to an error and with that.
  final List<List<String>> batches = [];

  /// The statements it keeps, and how many writes it ran.
  final Map<String, String> names = {};
  int ran = 0;

  /// What it refuses to bind, with which code.
  final Map<String, String> refuses = {};
  final Completer<void> cancelled = Completer<void>();
  Future<void>? waits;

  /// Whether it ends the connection right behind an error.
  bool hangsUp = false;

  /// Called once an error is on its way.
  void Function()? then;
  bool isKey = true;
  String status = 'I';

  String _short(String sql) => sql == pgPlanAsUsual.sql
      ? 'plan'
      : sql.contains('pg_index')
      ? 'key'
      : sql;

  Future<void> answer(FakeSession session) async {
    final messages = [...session.messages];
    session.messages.clear();
    if (waits case final waits?) {
      await waits;
    }
    final out = <int>[], batch = <String>[];
    batches.add(batch);
    var bound = '';
    for (final (type, body) in messages) {
      String at(int from) =>
          String.fromCharCodes(body.skip(from).takeWhile((b) => b != 0));
      if (type == 'Q') {
        final sql = at(0).replaceAll(';', '');
        batch.add(sql);
        status = 'I';
        out.addAll([...Reply.done(sql), ...Reply.ready(status)]);
        if (sql == 'DISCARD ALL') names.clear();
        break;
      }
      switch (type) {
        case 'C':
          if (body.first == 0x53) names.remove(at(1));
          out.addAll(Reply.message('3'));
        case 'P':
          final sql = at(at(0).length + 1);
          names[at(0)] = sql;
          if (_short(sql) == 'plan') batch.add('prepares plan');
          out.addAll(Reply.message('1'));
        case 'B':
          bound = _short(names[at(1)] ?? '');
          if (bound.isEmpty || refuses.containsKey(bound)) {
            batch.add(bound.isEmpty ? 'gone' : bound);
            out.addAll(Reply.error(refuses[bound] ?? '26000', 'no'));
            if (hangsUp) {
              session.send(out);
              await session.socket.close();
              return;
            }
            out.addAll(Reply.ready(status));
            session.send(out);
            then?.call();
            return;
          }
          out.addAll(Reply.message('2'));
        case 'D':
          if (body.first == 0x53) {
            final count = RegExp(r'\$\d').allMatches(names[at(1)]!).length;
            out.addAll(Reply.parameters([25, 20].sublist(0, count)));
          }
          out.addAll(
            bound.contains('RETURNING') || body.first == 0x53
                ? Reply.columns({'id': 20})
                : Reply.message('n'),
          );
        case 'E':
          batch.add(bound);
          status = switch (bound) {
            'BEGIN' => 'T',
            'COMMIT' => 'I',
            _ => status,
          };
          final isWrite = bound.startsWith(RegExp('INSERT|UPDATE'));
          if (isWrite) ran++;
          if (bound == 'key' && isKey) {
            out.addAll(
              Reply.row([
                [0, 0, 0, 1],
              ]),
            );
          }
          if (bound.contains('RETURNING')) {
            out.addAll(Reply.row([Reply.int64(7)]));
          }
          out.addAll(
            Reply.done(switch (bound) {
              'plan' => 'SELECT 0',
              'key' => isKey ? 'SELECT 1' : 'SELECT 0',
              _ when bound.startsWith('INSERT') => 'INSERT 0 1',
              _ when isWrite => 'UPDATE 1',
              _ => bound.split(' ').first,
            }),
          );
        case 'S':
          out.addAll(Reply.ready(status));
      }
    }
    session.send(out);
  }
}
