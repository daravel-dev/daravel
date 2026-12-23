import 'dart:async';
import 'dart:typed_data';

import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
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

  group('What cannot be sent fails within its own call:', () {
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
}

final class _Broken {
  const _Broken();
  Object? toJson() => throw StateError('no');
}
