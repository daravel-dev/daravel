import 'dart:async';
import 'dart:typed_data';

import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_pool.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// What the connection keeps to whatever the server and its callers do: a
/// cancel hits no other statement, an answer stays the answer, nothing waits
/// for ever. Against a server that a test writes.
void main() {
  const wait = Duration(milliseconds: 150);

  PgSettings settings(
    FakePostgres server, {
    Duration queryTimeout = const Duration(seconds: 5),
    Duration connectTimeout = const Duration(seconds: 2),
    Future<void> Function(PgConnection connection)? onOpen,
  }) => PgSettings(
    endpoint: pg.Endpoint(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
    ),
    sslMode: pg.SslMode.disable,
    securityContext: null,
    connectTimeout: connectTimeout,
    queryTimeout: queryTimeout,
    applicationName: 'test',
    maxConnections: 1,
    onOpen: onOpen ?? (_) async {},
  );

  group('A statement that is answered while its cancel is on its way', () {
    late FakePostgres fake;
    late FakeTransactions server;
    late FakeSession session;

    /// Completes when the cancel is there, and what lets it go on.
    late Completer<void> came;
    late Completer<void> passedOn;

    Future<PgWireConnection> open({
      Duration connectTimeout = const Duration(seconds: 2),
    }) async {
      came = Completer<void>();
      passedOn = Completer<void>();
      server = FakeTransactions(
        errors: {
          'slow': () async {
            await came.future;
            return null;
          },
        },
      );
      fake = await FakePostgres.start(
        onBatch: (one, last) {
          session = one;
          return last == ''
              ? one.send(Reply.trusted)
              : server.answer(one, last);
        },
        onCancel: (_) {
          came.complete();
          return passedOn.future;
        },
      );
      addTearDown(fake.stop);
      final connection = PgWireConnection(
        settings(fake, connectTimeout: connectTimeout),
        PgStatements(),
      );
      await connection.connect();
      addTearDown(() => connection.close(force: true));
      return connection;
    }

    const short = Duration(milliseconds: 50);

    test('has its answer at once, and the next one waits', () async {
      final connection = await open();
      expect(await connection.execute('slow', const [], timeout: short), 0);
      final next = connection.execute('next', const []);
      await Future<void>.delayed(wait);
      expect(server.seen, ['I slow'], reason: 'it may be hit');
      passedOn.complete();
      await next;
      expect(server.seen, ['I slow', 'I next']);
      expect(connection.isSpent, isTrue);
    });

    test('has it in a transaction too, and COMMIT waits', () async {
      final connection = await open();
      var isAnswered = false;
      final ended = connection.transaction((tx) async {
        await tx.execute('INSERT 1', const []);
        await tx.execute('slow', const [], timeout: short);
        isAnswered = true;
      });
      await Future<void>.delayed(wait);
      expect(isAnswered, isTrue);
      expect(server.seen, isNot(contains('T COMMIT')));
      passedOn.complete();
      await ended;
      expect(server.committed, [1]);
    });

    test('ends its connection when nobody knows where the cancel is', () async {
      final connection = await open(
        connectTimeout: const Duration(milliseconds: 300),
      );
      await connection.execute('slow', const [], timeout: short);
      await expectLater(
        connection.execute('next', const []),
        throwsA(isA<pg.PgException>()),
      );
      expect(server.seen, ['I slow']);
      expect(connection.isOpen, isFalse);
    });

    test('keeps its answer when the connection ends', () async {
      final connection = await open();
      final slow = connection.execute('slow', const [], timeout: short);
      final next = connection.execute('next', const []);
      unawaited(expectLater(next, throwsA(isA<pg.PgException>())));
      await came.future;
      await Future<void>.delayed(wait);
      session.socket.destroy();
      expect(await slow, 0);
      await next.then((_) {}, onError: (_) {});
    });
  });

  Future<PgWireConnection> connected(FakeTransactions server) async {
    final fake = await FakePostgres.start(
      onBatch: (session, last) => last == ''
          ? session.send(Reply.trusted)
          : server.answer(session, last),
    );
    addTearDown(fake.stop);
    final connection = PgWireConnection(settings(fake), PgStatements());
    await connection.connect();
    addTearDown(() => connection.close(force: true));
    return connection;
  }

  test('Nothing is sent after PREPARE TRANSACTION in a body', () async {
    final server = FakeTransactions();
    final connection = await connected(server);
    const prepare = "PREPARE TRANSACTION 'a'";
    await expectLater(
      connection.transaction((tx) async {
        await tx.execute('INSERT 1', const []);
        await tx.script(prepare);
        await tx.execute('INSERT 2', const []);
      }),
      throwsA(isA<pg.PgException>()),
    );
    expect(server.seen, ['I BEGIN', 'T INSERT 1', 'T $prepare']);
    expect(server.committed, isEmpty);
    await connection.execute('next', const []);
  });

  group('What cannot be sent fails within its own call:', () {
    test('a savepoint with a NUL in its name', () async {
      final server = FakeTransactions();
      final connection = await connected(server);
      Object? met;
      await connection
          .transaction((tx) async {
            await tx.execute('INSERT 1', const []);
            try {
              await (tx as PgSavepoints).savepoint('a\x00b');
            } catch (error) {
              met = error;
            }
            await tx.script('INSERT 2');
          })
          .timeout(const Duration(seconds: 2));
      expect(met, isA<pg.PgException>());
      expect(server.committed, [1, 2]);
    });

    test('a value, also of a statement that waits', () async {
      final release = Completer<void>();
      final server = FakeTransactions(
        errors: {
          'slow': () async {
            await release.future;
            return null;
          },
        },
      );
      final connection = await connected(server);
      final slow = connection.execute('slow', const []);
      Object? met;
      unawaited(
        connection
            .execute('next', [
              const {'a': _Broken()},
            ])
            .then((_) {}, onError: (Object error) => met = error),
      );
      await Future<void>.delayed(wait);
      expect(met, isA<Error>(), reason: 'before its turn');
      release.complete();
      await slow;
      await connection.execute('last', const []);
      expect(server.seen, ['I slow', 'I last']);
    });
  });

  test('The values of a statement that waits are those of its call', () async {
    final release = Completer<void>();
    final bound = <Uint8List>[];
    final fake = await FakePostgres.start(
      onBatch: (session, last) async {
        if (last == '') {
          return session.send(Reply.trusted);
        }
        bound.addAll([
          for (final (type, body) in session.messages)
            if (type == 'B') body,
        ]);
        session.messages.clear();
        if (bound.length == 1) {
          await release.future;
        }
        session.send(Reply.result(const {'id': 20}, const []));
      },
    );
    addTearDown(fake.stop);
    final connection = PgWireConnection(settings(fake), PgStatements());
    await connection.connect();
    addTearDown(() => connection.close(force: true));

    final bytes = Uint8List.fromList([1, 2, 3]);
    final numbers = [4, 5, 6];
    final json = <String, Object?>{
      'a': [7],
    };
    List<Object?> all() => ['x', 1, bytes, numbers, json];
    await Future.wait([
      () {
        final values = all();
        final first = connection.select('select', values);
        final second = connection.select('select', values);
        values
          ..[0] = 'y'
          ..[1] = 2
          ..length = 2;
        bytes[0] = 9;
        numbers[0] = 9;
        (json['a']! as List<Object?>)[0] = 9;
        release.complete();
        return Future.wait([first, second]);
      }(),
    ]);
    expect(bound, hasLength(2));
    expect(bound[1], bound[0]);
  });

  group('onOpen that never ends', () {
    test(
      'is held to the time for connecting, and gives its place back',
      () async {
        final fake = await FakePostgres.start(
          onBatch: (session, last) => session.send(Reply.trusted),
        );
        addTearDown(fake.stop);
        var opened = 0;
        final pool = PgWirePool(
          settings(
            fake,
            connectTimeout: const Duration(milliseconds: 200),
            onOpen: (_) =>
                opened++ == 0 ? Completer<void>().future : Future<void>.value(),
          ),
        );
        addTearDown(() => pool.close(force: true));
        const limit = Duration(seconds: 2);
        await expectLater(
          pool
              .withConnection((_) async {})
              .timeout(limit, onTimeout: () => fail('It waits for ever.')),
          throwsA(
            isA<TimeoutException>().having(
              (e) => e.message,
              'message',
              'Failed to acquire connection.',
            ),
          ),
        );
        await pool.withConnection((_) async {}).timeout(limit);
        expect(opened, 2);
      },
    );
  });
}

final class _Broken {
  const _Broken();
  Object? toJson() => throw StateError('no');
}
