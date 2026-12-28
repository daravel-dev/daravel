import 'dart:async';

import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// Reads of several callers in one write (`DB_MYSQL_SHARED_READS`): nobody
/// gets rows before the answers to all of them are there and in order, for
/// MySQL's answers carry nothing that says whose they are.
void main() {
  const sql = 'SELECT ? AS n';
  late FakeMySql server;
  late MySQLConnection connection;

  setUp(() async {
    server = await FakeMySql.start();
    connection = await MySQLConnection.createConnection(
      host: '127.0.0.1',
      port: server.port,
      userName: 'u',
      password: 'p',
      secure: false,
    );
    await connection.connect();
    await connection.execute(sql, [0]);
    server.asked.clear();
    server.reads = 0;
  });
  tearDown(() => server.close());

  List<BatchedRead> reads(List<int> values) => [
    for (final value in values) BatchedRead(sql, [value]),
  ];

  /// Those of [batch] that were sent.
  List<BatchedRead> sent = [];
  Future<void> sendTogether(List<BatchedRead> batch) {
    final together = connection.readTogether();
    sent = [
      for (final read in batch)
        if (together.add(read)) read,
    ];
    return together.send(grace: const Duration(milliseconds: 100));
  }

  List<Object?> got(List<BatchedRead> batch) => [
    for (final read in batch)
      read.error ?? read.result?.rows.firstOrNull?.colAt(0).toString(),
  ];

  /// The batch fails as a whole, no read of it has rows, and the connection
  /// is of no use any more.
  Future<void> breaks(List<BatchedRead> batch) async {
    await expectLater(
      sendTogether(batch).timeout(const Duration(seconds: 2)),
      throwsA(isA<BatchLostException>()),
    );
    expect(got(batch), everyElement(isNull));
    expect(connection.connected, isFalse);
  }

  test(
    'go out together, with a PING behind them, and each gets its own',
    () async {
      final batch = reads([1, 2, 3]);
      await sendTogether(batch);
      expect(got(batch), ['1', '2', '3']);
      expect(server.asked, [1, 2, 3, null]);
      expect(server.reads, 1);
      final next = reads([4]);
      await sendTogether(next);
      expect(got(next), ['4']);
      expect((await connection.execute(sql, [5])).rows, hasLength(1));
    },
  );

  test('nobody has rows before the last answer', () async {
    final end = Completer<void>();
    server.before = (value) => value == null ? end.future : Future.value();
    final batch = reads([1, 2]);
    var isDone = false;
    final sent = sendTogether(batch).then((_) => isDone = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(isDone, isFalse);
    expect(got(batch), [null, null]);
    end.complete();
    await sent;
    expect(got(batch), ['1', '2']);
  });

  test('an error of one is its own, whatever it is', () async {
    for (final code in [1317, 1213, 1153, 3024]) {
      server.answer = (value, right) =>
          value == 2 ? MySqlReply.error(code, 'no') : right;
      final batch = reads([1, 2, 3]);
      await sendTogether(batch);
      expect(got(batch), [
        '1',
        isA<MySQLServerException>().having((e) => e.errorCode, 'code', code),
        '3',
      ]);
    }
    server.answer = (value, right) =>
        value == 3 ? MySqlReply.error(1317, 'no') : right;
    final batch = reads([1, 2, 3]);
    await sendTogether(batch);
    expect(got(batch).last, isA<MySQLServerException>());
  });

  test('an answer too many', () async {
    server.answer = (value, right) => value == 2
        ? [
            ...right,
            ...MySqlReply.row([99]),
          ]
        : right;
    await breaks(reads([1, 2, 3]));
  });

  test('an answer too few', () async {
    server.answer = (value, right) => value == 2 ? [] : right;
    await breaks(reads([1, 2, 3]));
  });

  test('an answer too few, and nothing at the end', () async {
    server.answer = (value, right) => value == null ? [] : right;
    final batch = reads([1, 2]);
    final sent = sendTogether(batch);
    sent.ignore();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(got(batch), [null, null]);
    server.drop();
    await expectLater(sent, throwsA(isA<BatchLostException>()));
  });

  test('more behind the last answer, in the same write', () async {
    server.answer = (value, right) => value == null
        ? [
            ...right,
            ...MySqlReply.row([99]),
          ]
        : right;
    await breaks(reads([1, 2]));
  });

  test('part of a packet behind the last answer', () async {
    server.answer = (value, right) => value == null ? [...right, 1, 0] : right;
    await breaks(reads([1, 2]));
  });

  test('more behind the answer to one alone', () async {
    server.answer = (value, right) => [
      ...right,
      ...MySqlReply.row([99]),
    ];
    await breaks(reads([1]));
  });

  test('an answer that comes late, with the next batch', () async {
    server.answer = (value, right) => value == 3
        ? [
            ...MySqlReply.row([99]),
            ...right,
          ]
        : right;
    final first = reads([1, 2]);
    await sendTogether(first);
    expect(got(first), ['1', '2']);
    await breaks(reads([3, 4]));
  });

  test('an error in the place of the last answer', () async {
    // A KILL QUERY that comes as the PING is next.
    server.answer = (value, right) =>
        value == null ? MySqlReply.error(1317, 'interrupted') : right;
    await breaks(reads([1, 2]));
  });

  test('columns that the statement did not have before', () async {
    for (final wrong in [
      MySqlReply.row([2], names: ['m']),
      MySqlReply.row([2], type: 253),
      MySqlReply.row([2, 2], names: ['n', 'm']),
      MySqlReply.ok(),
      MySqlReply.row([2], status: 2 | 8), // More results are to follow.
    ]) {
      server.answer = (value, right) => value == 2 ? wrong : right;
      await breaks(reads([1, 2, 3]));
      await server.close();
      server = await FakeMySql.start();
      connection = await MySQLConnection.createConnection(
        host: '127.0.0.1',
        port: server.port,
        userName: 'u',
        password: 'p',
        secure: false,
      );
      await connection.connect();
      await connection.execute(sql, [0]);
    }
  });

  test('the same columns, described a little differently', () async {
    // `SELECT ?` is as long as its value, for one.
    server.answer = (value, right) =>
        value == null ? right : MySqlReply.row([value], length: 10 + value);
    final batch = reads([1, 2, 3]);
    await sendTogether(batch);
    expect(got(batch), ['1', '2', '3']);
  });

  test('other columns, when the server says that they changed', () async {
    server.answer = (value, right) => value == 2
        ? MySqlReply.row([2, 7], names: ['n', 'm'], status: 2 | 1024)
        : right;
    final batch = reads([1, 2]);
    await sendTogether(batch);
    expect(got(batch), ['1', '2']);
    // From now on it has these.
    server.answer = (value, right) =>
        value == null ? right : MySqlReply.row([value, 7], names: ['n', 'm']);
    final next = reads([3, 4]);
    await sendTogether(next);
    expect(got(next), ['3', '4']);
  });

  test('a statement that is not prepared here is not sent', () async {
    final batch = [
      ...reads([1]),
      BatchedRead('SELECT ? AS other', [2]),
    ];
    await sendTogether(batch);
    expect(sent, [batch.first]);
    expect(got(batch), ['1', null]);
    expect(server.asked, [1, null]);
  });

  test('a value that cannot be written', () async {
    final together = connection.readTogether()..add(reads([1]).single);
    expect(
      () => together.add(BatchedRead(sql, [Object()])),
      throwsA(isA<MySQLClientException>()),
    );
    final last = BatchedRead(sql, [3]);
    together.add(last);
    await together.send(grace: Duration.zero);
    expect(got([last]), ['3']);
    expect(server.asked, [1, 3, null]);
  });

  test('it says how long each took and how big it was', () async {
    final batch = reads([1, 2, 3]);
    final held = <int>[];
    server.before = (value) async {
      if (value == 2) {
        // Not before the first answer is read.
        while (batch[0].ended == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        held.add(ReadBatch.now);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        held.add(ReadBatch.now);
      }
    };
    final before = ReadBatch.now;
    await sendTogether(batch);
    // All the time that it was held is the second's, and none the others'.
    final [first, second, third] = batch;
    final times = [
      ...[before, first.begun, first.ended, ...held, second.ended],
      ...[third.ended, ReadBatch.now],
    ];
    expect(times, [...times]..sort());
    expect([second.begun, third.begun], [first.ended, second.ended]);
    expect(second.size, MySqlReply.row([2]).length);
  });

  test('who has waited too long is told, and the others get theirs', () async {
    server.before = (value) => value == 2
        ? Future<void>.delayed(const Duration(milliseconds: 200))
        : Future<void>.value();
    final batch = reads([1, 2, 3]);
    final late = <int>[];
    var asked = 0;
    batch[0]
      ..limit = const Duration(milliseconds: 30)
      ..onLate = () => late.add(0);
    batch[1]
      ..limit = const Duration(milliseconds: 20)
      ..more = (() =>
          asked++ == 0 ? const Duration(milliseconds: 40) : Duration.zero)
      ..onLate = () => late.add(1);
    batch[2].limit = const Duration(seconds: 5);
    await sendTogether(batch);
    expect(late, [0, 1]);
    expect(asked, 2);
    expect(got(batch).last, '3');
    expect(connection.connected, isTrue);
  });

  test('a limit ends with its batch', () async {
    final batch = reads([1, 2]);
    for (final read in batch) {
      read.limit = const Duration(milliseconds: 50);
    }
    await sendTogether(batch);
    expect(
      await connection.answersInOrder(const Duration(milliseconds: 50)),
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(connection.connected, isTrue);
  });

  group('when the server is asked what its limit has hit,', () {
    /// 1, 2 and 3, of which 2 took as long ([took], in milliseconds), and
    /// those of [empty] have no row. The answer to that is [reply], which
    /// comes after [time]; with [isClosed] the socket is closed from outside
    /// before it can be asked.
    Future<List<BatchedRead>> ask(
      List<int> reply, {
      Map<int, int> took = const {2: 95},
      Duration time = Duration.zero,
      Duration? limit,
      Set<int> empty = const {},
      bool isClosed = false,
    }) async {
      connection
        ..isMariaDb = true
        ..serverLimit = const Duration(milliseconds: 100);
      server
        ..before = ((value) =>
            Future<void>.delayed(Duration(milliseconds: took[value] ?? 0)))
        ..beforeText = ((_) => Future<void>.delayed(time))
        ..answer = ((value, right) => switch (value) {
          _ when empty.contains(value) => MySqlReply.none(),
          // Together with the answer to the PING.
          3 when isClosed => [...right, ...MySqlReply.ok()],
          null when isClosed => const [],
          _ => right,
        })
        ..other = (_, _) => reply;
      final closing = RowsWanted(
        collect: (_, _, {required binary}) {
          connection.getSocket().destroy();
          return null;
        },
      );
      final batch = [
        ...reads([1, 2]),
        BatchedRead(sql, [3], rows: isClosed ? closing : null),
      ];
      for (final read in batch) {
        read
          ..limit = limit
          ..onLate = () => fail('told that it is late');
      }
      await sendTogether(batch);
      expect(got(batch), [
        for (final value in [1, 2, 3]) empty.contains(value) ? null : '$value',
      ]);
      return batch;
    }

    test('nobody is told that it is late: the answers are there', () async {
      final batch = await ask(
        MySqlReply.hits(0),
        time: const Duration(milliseconds: 150),
        limit: const Duration(milliseconds: 150),
      );
      expect(batch.map((read) => read.mayBeCut), [false, false, false]);
      expect((await connection.execute(sql, [5])).rows, hasLength(1));
    });

    test('each one that it says counts once', () async {
      for (final isCut in [true, false]) {
        final batch = await ask(MySqlReply.hits(1));
        expect(batch.map((read) => read.mayBeCut), [false, isCut, false]);
      }
    });

    // An isolate that was busy reads several answers at once: the time that
    // one of them took is then in that of another, before it.
    test('one behind it that has found nothing may be what was hit', () async {
      var batch = await ask(MySqlReply.hits(1), empty: {1, 3});
      expect(batch.map((read) => read.mayBeCut), [false, true, true]);
      batch = await ask(MySqlReply.hits(1), empty: {1, 3});
      expect(batch.map((read) => read.mayBeCut), [false, false, false]);
      batch = await ask(MySqlReply.hits(2), took: {1: 95}, empty: {3});
      expect(batch.map((read) => read.mayBeCut), [true, false, true]);
    });

    test('also when only all of them together took as long', () async {
      final batch = await ask(
        MySqlReply.hits(1),
        took: {1: 48, 2: 48},
        empty: {2},
      );
      expect(batch.map((read) => read.mayBeCut), [false, true, false]);
    });

    for (final (what, reply, isClosed) in [
      ('the connection ends', MySqlReply.hangUp, false),
      ('nothing comes', const <int>[], false),
      ('it cannot be sent', const <int>[], true),
    ]) {
      for (final isEmpty in [false, true]) {
        final but = isEmpty ? ', but for one that has found nothing' : '';
        test('and $what, they are no less there$but', () async {
          final batch = await ask(
            reply,
            empty: {if (isEmpty) 2},
            isClosed: isClosed,
          );
          expect(batch.map((read) => read.mayBeCut), [false, isEmpty, false]);
          expect(connection.connected, isFalse);
        });
      }
    }
  });

  test('when nobody waits any more, the connection has a grace', () async {
    final end = Completer<void>();
    server.before = (value) => value == 2 ? end.future : Future.value();
    final batch = reads([1, 2]);
    var late = 0;
    for (final read in batch) {
      read
        ..limit = const Duration(milliseconds: 20)
        ..onLate = () => late++;
    }
    final watch = Stopwatch()..start();
    await breaks(batch);
    expect(late, 2);
    expect(watch.elapsedMilliseconds, inInclusiveRange(115, 1000));
    end.complete();
  });

  test('not in a transaction, and not while something runs', () async {
    final running = connection.execute(sql, [5]);
    expect(connection.isFree, isFalse);
    await expectLater(sendTogether(reads([1])), throwsStateError);
    await running;
    expect(connection.isFree, isTrue);
    await connection.transactional((_) async {
      expect(connection.isFree, isFalse);
    });
  });
}
