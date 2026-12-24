@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';
import 'support/fake_tls_postgres.dart';

/// Far less than the limit of a query here, which would end it too.
const Duration _soon = Duration(seconds: 3);

/// A connection under TLS that ends without having been closed: the socket is
/// told first, and TLS may hold what the server said before, or nothing.
void main() {
  late FakeTlsPostgres server;
  late PostgresDriver driver;

  /// What the server answers with, when it does.
  List<int>? answer;
  late Completer<void> asked;

  setUp(() async {
    asked = Completer<void>();
    answer = Reply.result(
      {'n': 25},
      [
        [
          [0x37],
        ],
      ],
    );
    server = await FakeTlsPostgres.start(
      onBatch: (session, type) {
        final messages = [...session.messages];
        session.messages.clear();
        if (type == '') {
          session.send(Reply.trusted);
        } else if (messages.any(
          (message) => latin1.decode(message.$2).contains('seven'),
        )) {
          if (answer case final answer?) {
            session.send(answer);
          }
          if (!asked.isCompleted) {
            asked.complete();
          }
        } else {
          session.send([
            for (final (type, _) in messages)
              ...switch (type) {
                'P' => Reply.message('1'),
                'B' => Reply.message('2'),
                'D' => Reply.message('n'),
                'E' || 'Q' => Reply.done('SET'),
                'C' => Reply.message('3'),
                _ => const <int>[],
              },
            ...Reply.ready(),
          ]);
        }
      },
    );
    addTearDown(server.stop);
    driver = PostgresDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      maxConnections: 1,
      queryTimeout: const Duration(seconds: 20),
      client: PostgresClient.daravel,
      sslMode: PostgresSslMode.require,
    );
    addTearDown(() => driver.close().timeout(_soon));
    await driver.connect();
  });

  Future<Object?> seven() async =>
      (await driver.select('select 7 as seven')).single['n'];

  for (final (name, ends) in [
    ('reset', (FakeTlsPostgres server) => server.reset()),
    ('closed', (FakeTlsPostgres server) => server.close()),
  ]) {
    test('that is $name while nobody uses it makes room for another', () async {
      expect(await seven(), '7');
      final before = server.sessions;
      expect(before, greaterThan(0));
      ends(server);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await seven().timeout(_soon), '7');
    });

    test('that is $name fails the query on it at once', () async {
      expect(await seven(), '7');
      answer = null;
      asked = Completer<void>();
      final failed = expectLater(
        seven().timeout(_soon),
        throwsA(
          isA<pg.PgException>().having(
            (e) => e,
            'not the word of a server',
            isNot(isA<pg.ServerException>()),
          ),
        ),
      );
      await asked.future;
      ends(server);
      await failed;
    });
  }

  final goodbye = Reply.message('E', [
    for (final field in [
      'SFATAL',
      'VFATAL',
      'C57P01',
      'Mterminating connection due to administrator command',
      'RProcessInterrupts',
    ]) ...[...latin1.encode(field), 0],
    0,
  ]);

  /// Asks for seven, and has the connection reset with [words] just arrived.
  Future<Object?> resetWith(List<int> words) async {
    expect(await seven(), '7');
    answer = words;
    asked = Completer<void>();
    server.hold();
    final asking = seven().then<Object?>(
      (value) => value,
      onError: (Object error) => error,
    );
    await asked.future;
    final watch = Stopwatch()..start();
    while (server.held < words.length && watch.elapsed < _soon) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    server.reset();
    return asking.timeout(_soon);
  }

  test('that is reset with the last word of the server unread: that is the '
      'error', () async {
    expect(
      await resetWith(goodbye),
      isA<pg.ServerException>().having((e) => e.code, 'code', '57P01'),
    );
  });

  test('that is reset with more unread than TLS takes in at once: the query '
      'fails all the same', () async {
    final rows = Reply.result(
      {'n': 25},
      [
        for (var i = 0; i < 60; i++) [List.filled(1000, 0x61)],
      ],
    );
    expect(
      await resetWith([
        ...rows.sublist(0, rows.length - Reply.ready().length),
        ...goodbye,
      ]),
      isA<pg.PgException>(),
    );
  });
}
