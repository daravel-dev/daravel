import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_errors.dart';
import 'package:daravel/src/database/postgres/pg_pool.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import '../support/options_refused.dart';
import '../support/writes_in_parts.dart';
import 'support/fake_postgres.dart';
import 'support/late_refusal.dart';

/// Daravel's own PostgreSQL connection against a server that a test writes:
/// what a real one never does, or does once in a while.
void main() {
  PgSettings settings(
    FakePostgres server, {
    Duration connectTimeout = const Duration(seconds: 2),
    Duration queryTimeout = const Duration(seconds: 5),
    String? password,
    int maxConnections = 2,
    int keptStatements = 0,
    Future<void> Function(PgConnection connection)? onOpen,
  }) => PgSettings(
    endpoint: pg.Endpoint(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: password,
    ),
    sslMode: pg.SslMode.disable,
    securityContext: null,
    connectTimeout: connectTimeout,
    queryTimeout: queryTimeout,
    applicationName: 'test',
    maxConnections: maxConnections,
    keptStatements: keptStatements,
    onOpen: onOpen ?? (_) async {},
  );

  /// A connection to a server that trusts everybody and answers each batch
  /// with [answer].
  Future<(PgWireConnection, FakePostgres)> open(
    FutureOr<void> Function(FakeSession session, String last) answer, {
    void Function(Uint8List request)? onCancel,
    Duration connectTimeout = const Duration(seconds: 2),
    Duration queryTimeout = const Duration(seconds: 5),
    int keptStatements = 0,
    PgStatements? statements,
  }) async {
    final server = await FakePostgres.start(
      onBatch: (session, last) =>
          last == '' ? session.send(Reply.trusted) : answer(session, last),
      onCancel: onCancel,
    );
    addTearDown(server.stop);
    final connection = PgWireConnection(
      settings(
        server,
        connectTimeout: connectTimeout,
        queryTimeout: queryTimeout,
        keptStatements: keptStatements,
      ),
      statements ?? PgStatements(),
    );
    await connection.connect();
    addTearDown(() => connection.close(force: true));
    return (connection, server);
  }

  const types = {'id': 20, 'name': 25, 'ok': 16, 'price': 701, 'at': 1114};
  final reply = Reply.result(types, [
    [
      Reply.int64(9007199254740993),
      'Zoë "x"'.codeUnits.length == 7 ? [90, 111, 195, 171] : [],
      [1],
      (ByteData(8)..setFloat64(0, 2.5)).buffer.asUint8List(),
      Reply.int64(0),
    ],
    [
      Reply.int64(-1),
      null,
      [0],
      null,
      null,
    ],
  ]);
  void isTheReply(List<Map<String, Object?>> rows) {
    expect(rows, hasLength(2));
    expect(rows[0]['id'], 9007199254740993);
    expect(rows[0]['name'], 'Zoë');
    expect(rows[0]['ok'], isTrue);
    expect(rows[0]['price'], 2.5);
    expect('${rows[0]['at']}', contains('2000-01-01 00:00:00'));
    expect(rows[1], {
      'id': -1,
      'name': null,
      'ok': false,
      'price': null,
      'at': null,
    });
  }

  test('Statements larger than a socket takes in one write arrive whole, and '
      'in their order', () async {
    final sockets = <WritesInParts>[];
    ClientSockets.use((host, port, {timeout}) async {
      final socket = await RawSocket.connect(host, port, timeout: timeout);
      sockets.add(WritesInParts(socket));
      return sockets.last;
    });
    addTearDown(() => ClientSockets.use(null));
    final sessions = <FakeSession>{};
    final (connection, _) = await open((session, _) {
      sessions.add(session);
      session.send(reply);
    });
    final values = [for (final c in 'abcd'.split('')) c * 700000];
    final answers = await Future.wait([
      for (final value in values) connection.select('select', [value]),
    ]);
    answers.forEach(isTheReply);
    final bound = [
      for (final (type, body) in sessions.single.messages)
        if (type == 'B') latin1.decode(body),
    ];
    expect(bound, hasLength(values.length));
    for (final (i, value) in values.indexed) {
      expect(bound[i].contains(value), isTrue, reason: 'statement $i');
    }
    expect(sockets.single.cut, greaterThan(20));
  });

  test('A socket that takes no option is one all the same', () async {
    final sockets = <OptionsRefused>[];
    ClientSockets.use((host, port, {timeout}) async {
      final socket = await RawSocket.connect(host, port, timeout: timeout);
      sockets.add(OptionsRefused(socket));
      return sockets.last;
    });
    addTearDown(() => ClientSockets.use(null));
    final (connection, _) = await open((session, _) => session.send(reply));
    isTheReply(await connection.select('select', const []));
    expect(sockets.single.refused, greaterThan(0));
  });

  test(
    'The plain socket comes from ClientSockets, one with TLS does not',
    () async {
      final asked = <String>[];
      final told = <String>[];
      ClientSockets.use((host, port, {timeout}) {
        asked.add('$host');
        return RawSocket.connect(host, port, timeout: timeout);
      }, log: told.add);
      addTearDown(() => ClientSockets.use(null));
      final (connection, server) = await open(
        (session, _) => session.send(reply),
      );
      isTheReply(await connection.select('select', const []));
      expect(asked, ['127.0.0.1']);
      expect(told, isEmpty);
      final secure = PgWireConnection(
        PgSettings(
          endpoint: pg.Endpoint(
            host: '127.0.0.1',
            port: server.port,
            database: 'd',
          ),
          sslMode: pg.SslMode.require,
          securityContext: null,
          connectTimeout: const Duration(seconds: 2),
          queryTimeout: const Duration(seconds: 2),
          applicationName: 'test',
          maxConnections: 1,
          onOpen: (_) async {},
        ),
        PgStatements(),
      );
      await expectLater(secure.connect(), throwsA(anything));
      expect(asked, hasLength(1));
      expect(told.single, contains('PostgreSQL'));
    },
  );

  group('A server that is asked for TLS', () {
    // What it answers to the SSLRequest, and nothing after that.
    Future<List<int>> connectTo(List<int> answer, Matcher error) async {
      final received = <int>[];
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) {
        addTearDown(socket.destroy);
        socket.listen((data) {
          final first = received.isEmpty;
          received.addAll(data);
          if (first) socket.add(answer);
        }, onError: (_) {});
      });
      final connection = PgWireConnection(
        PgSettings(
          endpoint: pg.Endpoint(
            host: '127.0.0.1',
            port: server.port,
            database: 'd',
            username: 'u',
            password: 'secret',
          ),
          sslMode: pg.SslMode.require,
          securityContext: null,
          connectTimeout: const Duration(seconds: 2),
          queryTimeout: const Duration(seconds: 2),
          applicationName: 'test',
          maxConnections: 1,
          onOpen: (_) async {},
        ),
        PgStatements(),
      );
      await expectLater(connection.connect(), throwsA(error));
      expect(connection.isOpen, isFalse);
      return received;
    }

    Matcher says(String why) => isA<pg.PgException>().having(
      (e) => e.message,
      'message',
      contains(why),
    );

    test('and has none gets no more than the question', () async {
      expect(
        await connectTo([0x4E], says('does not support SSL')),
        hasLength(8),
      );
    });

    test('and says something else does not either', () async {
      expect(
        await connectTo([0x45], says('does not support SSL')),
        hasLength(8),
      );
    });

    test('and sends more than one byte in the clear is refused', () async {
      // It would be read as if TLS had protected it (CVE-2021-23222).
      expect(
        await connectTo([0x53, ...Reply.trusted], says('unknown byte stream')),
        hasLength(8),
      );
    });
  });

  group('A reply', () {
    test('cut in two at every byte', () async {
      var cut = 0;
      final (connection, _) = await open((session, _) async {
        session.send(reply.sublist(0, cut));
        await session.socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 1));
        session.send(reply.sublist(cut));
      });
      for (cut = 1; cut < reply.length; cut++) {
        isTheReply(await connection.select('select', const []));
        isTheReply(await connection.selectColumns('select', const []));
      }
    });

    test('byte by byte', () async {
      final (connection, _) = await open((session, _) async {
        for (final byte in reply) {
          session.send([byte]);
          await session.socket.flush();
        }
      });
      isTheReply(await connection.select('select', const []));
      isTheReply(await connection.select('select', const []));
    });

    test('with a row of 40 MB, and small ones around it', () async {
      const size = 40; // MB
      final big = Uint8List(size << 20)..fillRange(0, size << 20, 0x61);
      final (connection, _) = await open(
        // A second for each, however busy the machine is.
        queryTimeout: const Duration(seconds: size),
        (session, _) => session.send(
          Reply.result(
            {'a': 25},
            [
              [
                [98],
              ],
              [big],
              [
                [99],
              ],
            ],
          ),
        ),
      );
      final rows = await connection.select('select', const []);
      expect(rows.first['a'], 'b');
      expect((rows[1]['a']! as String).length, big.length);
      expect(rows.last['a'], 'c');
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('with notices, settings and messages between', () async {
      final noise = [
        ...Reply.message('N', [...'SNOTICE'.codeUnits, 0, 0]),
        ...Reply.message('S', [...Reply.text('a'), ...Reply.text('b')]),
        ...Reply.message('A', [
          ...Reply.int32(1),
          ...Reply.text('c'),
          ...Reply.text('d'),
        ]),
      ];
      final (connection, _) = await open(
        (session, _) => session.send([
          ...noise,
          ...Reply.message('1'),
          ...noise,
          ...reply.sublist(5),
          ...noise,
        ]),
      );
      isTheReply(await connection.select('select', const []));
      isTheReply(await connection.select('select', const []));
    });

    test('names the same columns as long as they are the same', () async {
      var columns = {'a': 23};
      final (connection, _) = await open(
        (session, _) => session.send(
          Reply.result(columns, [
            [Reply.int32(7)],
          ]),
        ),
      );
      expect(await connection.select('q', const []), [
        {'a': 7},
      ]);
      columns = {'b': 23};
      expect(await connection.select('q', const []), [
        {'b': 7},
      ]);
      columns = {'b': 25};
      expect(await connection.select('q', const []), [
        {'b': '\x00\x00\x00\x07'},
      ]);
    });

    test('has other columns when any byte that describes them is another', () {
      // Of every length from one word to the next.
      for (final name in ['a', 'ab', 'abc', 'abcd', 'abcde', 'a_longer_name']) {
        final body = Uint8List.fromList([
          0, 1, // One column.
          ...utf8.encode(name), 0, //
          0, 0, 64, 1, 0, 2, 0, 0, 0, 20, 0, 8, 255, 255, 255, 255, 0, 1,
        ]);
        final columns = PgColumns.read(body, 0, body.length);
        final around = Uint8List.fromList([9, 9, 9, ...body, 9]);
        final data = ByteData.sublistView(around);
        final end = 3 + body.length;
        expect(columns.isSame(data, 3, end), isTrue);
        expect(columns.isSame(data, 3, end - 1), isFalse);
        expect(columns.isSame(data, 3, end + 1), isFalse);
        for (var at = 3; at < end; at++) {
          around[at] ^= 1;
          expect(columns.isSame(data, 3, end), isFalse, reason: '$name $at');
          around[at] ^= 1;
        }
      }
    });
  });

  group('An error', () {
    for (final (stage, before) in [
      ('of Parse', <int>[]),
      ('of Bind', Reply.message('1')),
      ('after two rows', reply.sublist(0, reply.length - 25)),
    ]) {
      test('$stage is thrown, and the connection goes on', () async {
        var fails = true;
        final (connection, _) = await open(
          (session, _) => session.send(
            fails
                ? [...before, ...Reply.error('42P01', 'no'), ...Reply.ready()]
                : reply,
          ),
        );
        await expectLater(
          connection.select('select', const []),
          throwsA(
            isA<pg.ServerException>()
                .having((e) => e.code, 'code', '42P01')
                .having((e) => e.message, 'message', 'no'),
          ),
        );
        fails = false;
        isTheReply(await connection.select('select', const []));
      });
    }

    test('that is fatal closes it, and the next to use it is told', () async {
      final (connection, _) = await open((session, _) {
        session.send(Reply.error('57P01', 'terminating', severity: 'FATAL'));
        session.socket.destroy();
      });
      final isTheError = throwsA(
        isA<pg.ServerException>().having((e) => e.code, 'code', '57P01'),
      );
      await expectLater(connection.select('select', const []), isTheError);
      expect(connection.isOpen, isFalse);
      await expectLater(connection.select('select', const []), isTheError);
    });

    test('of a value that cannot be sent sends nothing', () async {
      final (connection, _) = await open((session, _) => session.send(reply));
      await expectLater(
        connection.select('select', [Object()]),
        throwsA(isA<pg.PgException>()),
      );
      await expectLater(
        connection.select('select', List.filled(65536, 1)),
        throwsA(isA<pg.PgException>()),
      );
      await expectLater(
        connection.select('sel\x00ect', const []),
        throwsA(isA<pg.PgException>()),
      );
      isTheReply(await connection.select('select', const []));
    });
  });

  group('A connection that ends', () {
    test(
      'at any byte of a reply fails the statement, and those that wait',
      () async {
        for (var cut = 0; cut < reply.length; cut += 7) {
          final (connection, _) = await open((session, _) async {
            session.send(reply.sublist(0, cut));
            await session.socket.flush();
            session.socket.destroy();
          });
          final first = connection.select('one', const []);
          final second = connection.select('two', const []);
          await expectLater(first, throwsA(isA<pg.PgException>()));
          await expectLater(second, throwsA(isA<pg.PgException>()));
          expect(connection.isOpen, isFalse);
          await connection.closed;
        }
      },
    );

    test('inside a transaction fails it with that', () async {
      final (connection, _) = await open((session, last) {
        if (last == 'Q') {
          session.send([...Reply.done('BEGIN'), ...Reply.ready('T')]);
        } else {
          session.socket.destroy();
        }
      });
      await expectLater(
        connection.transaction((tx) => tx.select('select', const [])),
        throwsA(
          isA<pg.PgException>().having(
            (e) => e.message,
            'message',
            contains('closed unexpectedly'),
          ),
        ),
      );
    });
  });

  group('What is not the protocol closes the connection:', () {
    for (final (what, bytes) in [
      ('a length below 4', [0x44, 0, 0, 0, 3]),
      ('a negative length', [0x44, 255, 255, 255, 255]),
      ('an unknown message', Reply.message('?')),
      (
        'a row before its description',
        Reply.row([
          [1],
        ]),
      ),
      (
        'a row with another number of values',
        [
          ...Reply.columns({'a': 23}),
          ...Reply.row([null, null]),
        ],
      ),
      (
        'a value longer than its row',
        [
          ...Reply.columns({'a': 25}),
          ...Reply.message('D', [0, 1, 0, 0, 0, 9, 65]),
        ],
      ),
      (
        'a value of -2 bytes',
        [
          ...Reply.columns({'a': 25}),
          ...Reply.message('D', [0, 1, 255, 255, 255, 254]),
        ],
      ),
      (
        'an integer of three bytes',
        [
          ...Reply.columns({'a': 23}),
          ...Reply.row([
            [1, 2, 3],
          ]),
        ],
      ),
      (
        'a row longer than its values',
        [
          ...Reply.columns({'a': 23}),
          ...Reply.message('D', [0, 1, 255, 255, 255, 255, 0]),
        ],
      ),
      ('a description cut short', Reply.message('T', [0, 2, 65, 0])),
      ('a state that does not exist', Reply.message('Z', [0x58])),
      ('a COPY', Reply.message('G', [0, 0, 0])),
    ]) {
      test(what, () async {
        final (connection, _) = await open((session, _) => session.send(bytes));
        await expectLater(
          connection.select('select', const []),
          throwsA(isA<pg.PgException>()),
        );
        expect(connection.isOpen, isFalse);
      });
    }

    test('a message out of nowhere', () async {
      late FakeSession session;
      final (connection, _) = await open((s, _) {
        session = s;
        s.send(reply);
      });
      await connection.select('select', const []);
      session.send(reply);
      await connection.closed;
      expect(connection.isOpen, isFalse);
    });

    test('a claim of 1 GB takes no memory before it comes', () async {
      const chunk = 10000;
      var isSent = false;
      final (connection, _) = await open((session, _) async {
        session.send([
          ...reply.take(5),
          ...reply.skip(5).take(5), // Parsed and bound.
          0x44, 0x3f, 0xff, 0xff, 0xff, 0, 1, //
        ]);
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          session.send(Uint8List(chunk));
        }
        isSent = true;
      });
      var room = 0;
      final hasCome = Completer<void>();
      final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
        room = max(room, connection.room);
        if (isSent && room >= 5 * chunk && !hasCome.isCompleted) {
          hasCome.complete();
        }
      });
      addTearDown(watch.cancel);
      final ended = expectLater(
        connection.select('select', const []),
        throwsA(isA<Exception>()),
      );
      // The rest of it never comes.
      await Future.any([hasCome.future, ended]);
      await connection.close(force: true);
      await ended;
      expect(room, inInclusiveRange(5 * chunk, 20 * chunk));
    });
  });

  test(
    'Broken replies end in rows or an exception, never in silence',
    () async {
      final random = Random(20261223);
      final uncaught = <Object>[];
      List<int> broken() {
        final bytes = [...reply];
        for (var i = random.nextInt(3); i >= 0; i--) {
          final at = random.nextInt(bytes.length);
          switch (random.nextInt(4)) {
            case 0:
              bytes[at] = random.nextInt(256);
            case 1:
              bytes[at] ^= 1 << random.nextInt(8);
            case 2:
              bytes.removeAt(at);
            case 3:
              bytes.insert(at, random.nextInt(256));
          }
        }
        return bytes;
      }

      var rows = 0;
      var errors = 0;
      Future<void> rounds() async {
        final server = await FakePostgres.start(
          onBatch: (session, last) =>
              session.send(last == '' ? Reply.trusted : broken()),
        );
        addTearDown(server.stop);
        Future<void> round() async {
          final connection = PgWireConnection(
            settings(
              server,
              connectTimeout: const Duration(seconds: 1),
              queryTimeout: const Duration(milliseconds: 100),
            ),
            PgStatements(),
          );
          await connection.connect();
          try {
            final reads = rows.isEven
                ? connection.select('select', const [])
                : connection.selectColumns('select', const []);
            '${await reads.timeout(const Duration(seconds: 10))}';
            rows++;
          } on TimeoutException catch (error) {
            expect(error.duration, isNull, reason: 'it hung');
            errors++;
          } on Exception {
            errors++;
          }
          await connection.close(force: true);
        }

        for (var batch = 0; batch < 20; batch++) {
          await Future.wait([for (var i = 0; i < 100; i++) round()]);
        }
      }

      // An error does not leave the zone: its future would never complete.
      final over = Completer<void>();
      runZonedGuarded<void>(
        () => rounds().then(over.complete, onError: over.completeError),
        (error, _) => uncaught.add(error),
      );
      await over.future;
      expect(uncaught, isEmpty);
      expect(rows + errors, 2000);
      expect(rows, greaterThan(100));
      expect(errors, greaterThan(100));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  group('Past its time', () {
    test('a statement is cancelled, and the connection goes on', () async {
      late FakeSession running;
      Uint8List? request;
      var hangs = true;
      final (connection, server) = await open(
        (session, _) {
          running = session;
          if (!hangs) {
            session.send(reply);
          }
        },
        onCancel: (bytes) {
          request = bytes;
          running.send([
            ...Reply.error('57014', 'canceling statement'),
            ...Reply.ready(),
          ]);
        },
        queryTimeout: const Duration(milliseconds: 60),
      );
      await expectLater(
        connection.select('select', const []),
        throwsA(isA<PgStatementCancelled>()),
      );
      expect(request, [
        ...Reply.int32(16),
        ...Reply.int32(80877102),
        ...Reply.int32(4711),
        ...Reply.int32(42),
      ]);
      hangs = false;
      isTheReply(await connection.select('select', const []));
      expect(server.sessions, 2);
    });

    test('without an answer to the cancel the connection is closed', () async {
      final (connection, _) = await open(
        (_, _) {},
        queryTimeout: const Duration(milliseconds: 40),
        connectTimeout: const Duration(milliseconds: 80),
      );
      await expectLater(
        connection.select('select', const []),
        throwsA(isA<TimeoutException>()),
      );
      expect(connection.isOpen, isFalse);
    });

    test('a statement that waits for another is not sent', () async {
      final batches = <String>[];
      final (connection, _) = await open((session, last) async {
        batches.add(last);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        session.send(reply);
      });
      final first = connection.select('one', const []);
      await expectLater(
        connection.select(
          'two',
          const [],
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(
          isA<pg.PgException>().having(
            (e) => e.message,
            'message',
            contains('while waiting for the connection'),
          ),
        ),
      );
      isTheReply(await first);
      isTheReply(await connection.select('three', const []));
      expect(batches, ['S', 'S']);
    });

    // What a request leaves behind: its time was that of the request.
    for (final (name, waits) in [('that runs', false), ('that waits', true)]) {
      group('a statement $name, of work with a time limit,', () {
        // With [untilCancelled] the server answers no sooner than it is asked to
        // stop: a program that halts could find the answer and the end of the
        // time there at once.
        Future<(PgWireConnection, List<String>)> slow({
          bool untilCancelled = false,
        }) async {
          final cancels = <String>[];
          final cancelled = Completer<void>();
          final (connection, _) = await open(
            (session, last) async {
              await (untilCancelled
                  ? cancelled.future
                  : Future<void>.delayed(const Duration(milliseconds: 120)));
              session.send(
                cancels.isEmpty
                    ? reply
                    : [...Reply.error('57014', 'canceled'), ...Reply.ready()],
              );
            },
            onCancel: (_) {
              cancels.add('cancel');
              if (!cancelled.isCompleted) {
                cancelled.complete();
              }
            },
          );
          if (waits) {
            connection.select('before', const []).ignore();
          }
          return (connection, cancels);
        }

        test('goes on when the work ended in time', () async {
          final (connection, cancels) = await slow();
          final work = CancellationToken()
            ..expireIn(const Duration(milliseconds: 60), 'late');
          final rows = connection.select(
            'left behind',
            const [],
            timeout: work.remaining,
            work: work,
          );
          work.disarm();
          isTheReply(await rows);
          expect(cancels, isEmpty);
        });

        test('ends when the work was given up', () async {
          final (connection, cancels) = await slow(untilCancelled: !waits);
          final work = CancellationToken()
            ..expireIn(const Duration(milliseconds: 60), 'late');
          final rows = connection.select(
            'given up',
            const [],
            timeout: work.remaining,
            work: work,
          );
          work
            ..cancel('late')
            ..disarm();
          await expectLater(rows, throwsA(isA<pg.PgException>()));
          expect(cancels, waits ? isEmpty : ['cancel']);
        });

        test('has the query timeout as its limit still', () async {
          final (connection, _) = await open(
            (_, _) {},
            queryTimeout: const Duration(milliseconds: 80),
            connectTimeout: const Duration(milliseconds: 80),
          );
          final work = CancellationToken()
            ..expireIn(const Duration(milliseconds: 20), 'late');
          final watch = Stopwatch()..start();
          final rows = connection.select(
            'stuck',
            const [],
            timeout: work.remaining,
            work: work,
          );
          work.disarm();
          await expectLater(rows, throwsA(isA<TimeoutException>()));
          expect(watch.elapsedMilliseconds, inInclusiveRange(75, 1000));
        });
      });
    }

    test(
      'an error nobody listens for is uncaught, and a refusal is told',
      () async {
        final (connection, _) = await open(
          (session, last) => session.send([
            ...Reply.error('42601', 'syntax'),
            ...Reply.ready(),
          ]),
        );
        final caught = <Object>[];
        final done = Completer<void>();
        runZonedGuarded(
          () {
            unawaited(connection.execute('bad', const []));
          },
          (error, _) {
            caught.add(error);
            done.complete();
          },
        );
        await done.future;
        expect(caught, [isA<pg.ServerException>()]);
        // These fail within the call.
        await expectLater(
          connection.execute('late', const [], timeout: Duration.zero),
          throwsA(isA<pg.PgException>()),
        );
        await expectLater(
          connection.execute('a\x00b', const []),
          throwsA(isA<pg.PgException>()),
        );
      },
    );
  });

  group('A kept statement', () {
    // The server knows it by name after two runs; then it answers a use of
    // the name with [error], before it is bound, and not before [when].
    Future<(PgWireConnection, List<String>)> failing(
      String error, {
      Future<void>? when,
      void Function()? then,
      Duration queryTimeout = const Duration(seconds: 5),
    }) async {
      final batches = <String>[];
      final (connection, _) = await open(
        (session, _) {
          final batch = session.messages.map((m) => m.$1).join();
          session.messages.clear();
          batches.add(batch);
          if (batch != 'BECS') {
            session.send(reply);
            return;
          }
          void fail([void _]) {
            session.send([...Reply.error(error, 'no'), ...Reply.ready()]);
            then?.call();
          }

          when == null ? fail() : unawaited(when.then(fail));
        },
        keptStatements: 5,
        queryTimeout: queryTimeout,
      );
      connection.backendIs(4711);
      for (var i = 0; i < 3; i++) {
        isTheReply(await connection.select('select', const []));
      }
      expect(batches.last, 'CPDBDECS');
      batches.clear();
      return (connection, batches);
    }

    for (final code in ['0A000', '26000', '42883']) {
      test('that is stale ($code) is prepared and run again', () async {
        final (connection, batches) = await failing(code);
        isTheReply(await connection.select('select', const []));
        expect(batches, ['BECS', 'CPDBDECS']);
      });
    }

    test('that is stale does not run again for a body on another connection '
        'that was given up meanwhile, unless that must still do it', () async {
      final other = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'other',
          connections: {
            'other': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
      );
      addTearDown(other.closeAll);
      for (final mustDo in [false, true]) {
        final hold = Completer<void>();
        final (connection, batches) = await failing('0A000', when: hold.future);
        Future<Object?> run() => connection.select('select', const []);
        late Future<Object?> given;
        await expectLater(
          other.transaction(() async {
            given = mustDo ? CancellationToken.uncancellable(run) : run();
            given.ignore();
            await Completer<void>().future;
          }, timeout: const Duration(milliseconds: 50)),
          throwsA(isA<TransactionTimeoutException>()),
        );
        hold.complete();
        if (mustDo) {
          isTheReply(await given as List<Map<String, Object?>>);
          expect(batches, ['BECS', 'CPDBDECS']);
        } else {
          await expectLater(given, throwsA(isA<TransactionTimeoutException>()));
          expect(batches, ['BECS']);
          isTheReply(await connection.select('select', const []));
        }
      }
    });

    test('that is stale does not run again once its time is up, though no '
        'timer has said so yet', () async {
      const limit = Duration(milliseconds: 200);
      final (connection, batches) = await failing(
        '0A000',
        queryTimeout: limit,
        // The answer is there in time, and is read too late.
        then: () => sleep(limit * 1.5),
      );
      await expectLater(
        connection.select('select', const []),
        throwsA(isA<TimeoutException>()),
      );
      expect(batches, ['BECS']);
      isTheReply(await connection.select('select', const []));
      expect(connection.isOpen, isTrue);
    });

    test('whose value is refused (22003) runs once without its name, and is '
        'prepared again when that was why', () async {
      final (connection, batches) = await failing('22003');
      isTheReply(await connection.select('select', const []));
      expect(batches, ['BECS', 'PBDECS']);
      isTheReply(await connection.select('select', const []));
      expect(batches.last, 'CPDBDECS');
    });

    for (final code in ['57014', '40P01', '55P03', '22012', '42501']) {
      test('that was stopped or refused ($code) does not run again', () async {
        final (connection, batches) = await failing(code);
        await expectLater(
          connection.select('select', const []),
          throwsA(isA<pg.ServerException>()),
        );
        expect(batches, ['BECS']);
      });
    }

    test('stays the one the server has when the pool has forgotten its '
        'text', () async {
      // The server: which names it has, and a use of another is an error.
      final names = <String>{};
      var errors = 0;
      final (connection, _) = await open(
        (session, _) {
          var broken = false;
          for (final (type, body) in session.messages) {
            String name(int from) =>
                String.fromCharCodes(body.skip(from).takeWhile((b) => b != 0));
            switch (type) {
              case 'P':
                if (name(0).isNotEmpty) expect(names.add(name(0)), isTrue);
              case 'C':
                names.remove(name(1));
              case 'B':
                final used = name(1);
                broken |= used.isNotEmpty && !names.contains(used);
            }
          }
          session.messages.clear();
          errors += broken ? 1 : 0;
          session.send(
            broken
                ? [...Reply.error('26000', 'none'), ...Reply.ready()]
                : reply,
          );
        },
        keptStatements: 2,
        statements: PgStatements(2),
      );
      connection.backendIs(4711);
      final random = Random(1);
      for (var i = 0; i < 3000; i++) {
        // Some often, many once: both limits are passed again and again.
        final which = random.nextInt(3) == 0
            ? random.nextInt(40)
            : random.nextInt(3);
        isTheReply(await connection.select('select $which', const []));
        expect(names.length, lessThanOrEqualTo(2));
      }
      expect(errors, 0);
    });

    test('is not forgotten when a failed transaction refuses it', () async {
      final batches = <String>[];
      var refuse = false;
      final (connection, _) = await open((session, _) {
        batches.add(session.messages.map((m) => m.$1).join());
        session.messages.clear();
        session.send(
          refuse
              ? [...Reply.error('25P02', 'aborted'), ...Reply.ready()]
              : reply,
        );
      }, keptStatements: 5);
      connection.backendIs(4711);
      for (var i = 0; i < 3; i++) {
        await connection.select('kept', const []);
      }
      refuse = true;
      await expectLater(
        connection.select('kept', const []),
        throwsA(isA<pg.ServerException>()),
      );
      refuse = false;
      batches.clear();
      await connection.select('kept', const []);
      expect(batches, ['BECS']);
    });

    test('that was parsed and then refused is closed', () async {
      final batches = <String>[];
      var refuse = false;
      final (connection, _) = await open((session, _) {
        batches.add(
          [
            for (final (type, body) in session.messages)
              type == 'C' && body.length > 2
                  ? 'C(${String.fromCharCodes(body, 9, 14)})'
                  : type,
          ].join(),
        );
        session.messages.clear();
        session.send(
          refuse
              ? [
                  ...Reply.message('3'),
                  ...Reply.message('1'),
                  ...Reply.error('22P02', 'no int'),
                  ...Reply.ready(),
                ]
              : reply,
        );
      }, keptStatements: 5);
      connection.backendIs(4711);
      await connection.select('one', const []);
      await connection.select('one', const []);
      refuse = true;
      await expectLater(
        connection.select('one', const []),
        throwsA(isA<pg.ServerException>()),
      );
      final closed = batches.last.split('P').first;
      expect(closed, startsWith('C('));
      refuse = false;
      batches.clear();
      await connection.select('other', const []);
      await connection.select('other', const []);
      expect(batches, ['${closed}PBDECS', 'PBDECS']);
    });

    test('is not forgotten for one that could not be sent', () async {
      final batches = <String>[];
      final (connection, _) = await open((session, _) {
        batches.add(session.messages.map((m) => m.$1).join());
        session.messages.clear();
        session.send(reply);
      }, keptStatements: 1);
      connection.backendIs(4711);
      for (final sql in ['kept', 'other']) {
        for (var i = 0; i < (sql == 'kept' ? 3 : 2); i++) {
          await connection.select(sql, const []);
        }
      }
      await expectLater(
        connection.select('other', [_Unsendable()]),
        throwsA(anything),
      );
      batches.clear();
      await connection.select('kept', const []);
      expect(batches, ['BECS']);
    });

    test('is none on a connection that shares its backend', () async {
      final batches = <String>[];
      final (connection, _) = await open((session, _) {
        batches.add(session.messages.map((m) => m.$1).join());
        session.messages.clear();
        session.send(reply);
      }, keptStatements: 5);
      connection.backendIs(4712);
      for (var i = 0; i < 6; i++) {
        await connection.select('select', const []);
      }
      expect(batches.skip(1).toSet(), {'PBDECS'});
    });
  });

  group('A transaction', () {
    Future<(PgWireConnection, List<String>)> transacting({
      String? failing,
      String commit = 'COMMIT',
    }) async {
      final server = FakeTransactions(
        errors: {?failing: () => Reply.error('23505', 'twice')},
        tags: {'COMMIT': commit},
      );
      final (connection, _) = await open(server.answer);
      return (connection, server.seen);
    }

    test('commits what its body did, and is then over', () async {
      final (connection, seen) = await transacting();
      late PgSession kept;
      final result = await connection.transaction((tx) async {
        kept = tx;
        await tx.execute('one', const []);
        await expectLater(
          connection.execute('outside', const []),
          throwsA(isA<pg.PgException>()),
        );
        return 5;
      });
      expect(result, 5);
      expect(seen, ['I BEGIN', 'T one', 'T COMMIT']);
      await expectLater(
        kept.execute('late', const []),
        throwsA(
          isA<pg.PgException>().having(
            (e) => e.message,
            'message',
            contains('has already finished'),
          ),
        ),
      );
      expect(seen, hasLength(3));
    });

    test('that failed rolls back, though its body caught the error', () async {
      final (connection, seen) = await transacting(failing: 'bad');
      await expectLater(
        connection.transaction((tx) async {
          try {
            await tx.execute('bad', const []);
          } on pg.ServerException {
            // As if nothing had happened.
          }
        }),
        throwsA(isA<pg.UniqueViolationException>()),
      );
      expect(seen, ['I BEGIN', 'T bad', 'E ROLLBACK']);
      expect(connection.isIdle, isTrue);
    });

    test('that a savepoint healed commits', () async {
      final (connection, seen) = await transacting(failing: 'bad');
      await connection.transaction((tx) async {
        await tx.execute('SAVEPOINT a', const []);
        try {
          await tx.execute('bad', const []);
        } on pg.ServerException {
          await tx.script('ROLLBACK TO SAVEPOINT a');
        }
      });
      expect(seen, [
        'I BEGIN',
        'T SAVEPOINT a',
        'T bad',
        'E ROLLBACK TO SAVEPOINT a',
        'T COMMIT',
      ]);
    });

    test('that the server rolled back at COMMIT is an error', () async {
      final (connection, _) = await transacting(commit: 'ROLLBACK');
      await expectLater(
        connection.transaction((tx) => tx.execute('one', const [])),
        throwsA(
          isA<pg.PgException>().having(
            (e) => e.message,
            'message',
            contains('failed state'),
          ),
        ),
      );
    });

    test('fails with a statement that nobody waited for', () async {
      final (connection, _) = await transacting(failing: 'bad');
      await expectLater(
        connection.transaction((tx) async {
          unawaited(
            tx.execute('bad', const []).then<void>((_) {}, onError: (_) {}),
          );
        }),
        throwsA(isA<pg.UniqueViolationException>()),
      );
    });

    test('whose body throws rolls back and gives that error', () async {
      final (connection, seen) = await transacting();
      await expectLater(
        connection.transaction<void>((tx) async {
          await tx.execute('one', const []);
          throw StateError('mine');
        }),
        throwsStateError,
      );
      expect(seen, ['I BEGIN', 'T one', 'T ROLLBACK']);
    });
  });

  group('A value whose own code runs a statement while it is written', () {
    /// Its statements, with their values, as the server got them.
    Future<(PgWireConnection, List<String>)> listening() async {
      final seen = <String>[];
      final (connection, _) = await open((session, _) {
        String text(String type) => String.fromCharCodes(
          session.messages.lastWhere((m) => m.$1 == type).$2,
        ).replaceAll(RegExp('[^a-z]'), '');
        expect(
          [
            for (final (type, _) in session.messages)
              if (type != '') type,
          ],
          ['P', 'B', 'D', 'E', 'C', 'S'],
        );
        seen.add('${text('P')} ${text('B')}');
        session
          ..messages.clear()
          ..send([...Reply.done('SELECT 0'), ...Reply.ready('I')]);
      });
      return (connection, seen);
    }

    pg.TypedValue json(Object? Function() code) =>
        pg.TypedValue(pg.Type.jsonb, _Asking(code));

    test('on another connection: each gets its own', () async {
      final (outer, atOuter) = await listening();
      final (inner, atInner) = await listening();
      late Future<int> asked;
      await outer.execute('outer', [
        'before',
        json(() {
          asked = inner.execute('inner', ['within']);
          return 'value';
        }),
        'after',
      ]);
      await asked;
      expect(atOuter, ['outer beforevalueafter']);
      expect(atInner, ['inner within']);
    });

    test('on the same one: it is next, also when the value fails', () async {
      final (connection, seen) = await listening();
      for (final fails in [false, true]) {
        late Future<int> asked;
        final outer = connection.execute('outer', [
          json(() {
            asked = connection.execute('inner', ['within']);
            return fails ? throw StateError('no') : 'value';
          }),
        ]);
        await (fails ? expectLater(outer, throwsA(anything)) : outer);
        await asked.timeout(const Duration(seconds: 2));
      }
      expect(seen, ['outer value', 'inner within', 'inner within']);
      expect(connection.isBusy, isFalse);
    });
  });

  group('A transaction that fails sends nothing more of its body', () {
    final states = Expando<FakeTransactions>();
    final seen = <String>[];
    late Map<String, FutureOr<List<int>?> Function()> answers;
    final replies = <String, List<int>>{};
    late Completer<void> cancelled;

    setUp(() {
      seen.clear();
      cancelled = Completer<void>();
      answers = {};
      replies.clear();
    });

    Future<PgWireConnection> server() async {
      final (connection, _) = await open((session, last) async {
        final state = states[session] ??= FakeTransactions(replies: replies);
        state.errors.addAll(answers);
        final before = state.seen.length;
        await state.answer(session, last);
        seen.addAll(state.seen.skip(before));
      }, onCancel: (_) => cancelled.complete());
      return connection;
    }

    Future<List<int>?> slowly() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
      return null;
    }

    final never = throwsA(
      isA<pg.PgException>().having(
        (e) => e.message,
        'message',
        contains('was never sent'),
      ),
    );

    // The body leaves at the error of one statement, with others behind it.
    final cases =
        <String, (Future<int> Function(PgSession), List<String>, Matcher)>{
          'at a value that cannot be sent': (
            (tx) => tx.execute('two', [_Unsendable()]),
            ['T one'],
            throwsA(isNot(isA<pg.ServerException>())),
          ),
          'at a deadline that passes in the queue': (
            (tx) => tx.execute(
              'two',
              const [],
              timeout: const Duration(milliseconds: 20),
            ),
            ['T one'],
            throwsA(
              isA<pg.PgException>().having(
                (e) => e.message,
                'message',
                contains('timed out while waiting'),
              ),
            ),
          ),
          'at an error of the server': (
            (tx) => tx.execute('bad', const []),
            // The next one went before the body could know, and the server
            // refuses it.
            ['T one', 'T bad', 'E three'],
            throwsA(isA<pg.UniqueViolationException>()),
          ),
          'at a cancel': (
            (tx) => tx.execute(
              'stuck',
              const [],
              timeout: const Duration(milliseconds: 40),
            ),
            ['T one', 'T stuck', 'E three'],
            throwsA(isA<PgStatementCancelled>()),
          ),
        };
    for (final MapEntry(key: name, value: (fails, sent, error))
        in cases.entries) {
      test(name, () async {
        final connection = await server();
        answers = {
          'one': slowly,
          'bad': () async => Reply.error('23505', 'twice'),
          'three': () async => Reply.error('25P02', 'aborted'),
          'stuck': () async {
            await cancelled.future;
            return Reply.error('57014', 'canceled');
          },
        };
        final behind = <Future<void>>[];
        await expectLater(
          connection.transaction((tx) async {
            final one = tx.execute('one', const []);
            if (name == 'at a cancel') {
              // Its time begins with the server: a machine that halts would
              // use it up in the queue.
              await one;
            }
            final all = <Future<void>>[
              one,
              fails(tx),
              tx.execute('three', const []),
              tx.execute('four', const []),
              tx.script('five'),
            ];
            behind.addAll([for (final f in all.skip(3)) expectLater(f, never)]);
            return Future.wait(all, eagerError: true);
          }),
          error,
        );
        await Future.wait(behind);
        await pumpEventQueue();
        expect(seen, [
          'I BEGIN',
          ...sent,
          '${sent.last.startsWith('E') ? 'E' : 'T'} ROLLBACK',
        ]);
        expect(connection.isIdle, isTrue);
        // And the connection is as good as new.
        await connection.execute('next', const []);
        expect(seen.last, 'I next');
      });
    }

    test('when several deadlines pass at once', () async {
      final connection = await server();
      answers = {'one': slowly};
      await expectLater(
        connection.transaction(
          (tx) => Future.wait([
            tx.execute('one', const []),
            for (var i = 0; i < 4; i++)
              tx.execute(
                'two',
                const [],
                timeout: const Duration(milliseconds: 20),
              ),
          ], eagerError: true),
        ),
        throwsA(isA<pg.PgException>()),
      );
      expect(seen, ['I BEGIN', 'T one', 'T ROLLBACK']);
      expect(connection.isIdle, isTrue);
    });

    test('when its body throws', () async {
      final connection = await server();
      late List<Future<void>> left;
      await expectLater(
        connection.transaction<void>((tx) async {
          left = [
            tx.execute('one', const []),
            expectLater(tx.execute('two', const []), never),
          ];
          throw StateError('mine');
        }),
        throwsStateError,
      );
      await Future.wait(left);
      expect(seen, ['I BEGIN', 'T one', 'T ROLLBACK']);
    });

    test('and one that is done has all of it, before COMMIT', () async {
      final connection = await server();
      answers = {'one': slowly};
      late PgSession session;
      final done = connection.transaction((tx) async {
        session = tx;
        unawaited(tx.execute('one', const []));
        unawaited(tx.execute('two', const []));
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // Begun after the body: refused.
      await expectLater(
        session.execute('late', const []),
        throwsA(isA<pg.PgException>()),
      );
      await done;
      expect(seen, ['I BEGIN', 'T one', 'T two', 'T COMMIT']);
    });

    test('also when that one failed in an error zone of its own', () async {
      final connection = await server();
      answers = {
        'bad': () async {
          await slowly();
          return Reply.error('23505', 'twice');
        },
      };
      final caught = <Object>[];
      await expectLater(
        connection
            .transaction((tx) async {
              runZonedGuarded(() {
                unawaited(tx.execute('bad', const []));
              }, (error, _) => caught.add(error));
            })
            .timeout(const Duration(seconds: 2)),
        throwsA(isA<pg.UniqueViolationException>()),
      );
      expect(caught, [isA<pg.UniqueViolationException>()]);
      expect(seen, ['I BEGIN', 'T bad', 'E ROLLBACK']);
      // And closing waits for a statement that fails elsewhere.
      runZonedGuarded(() {
        unawaited(connection.execute('bad', const []));
      }, (error, _) => caught.add(error));
      await connection.close().timeout(const Duration(seconds: 2));
      expect(caught, hasLength(2));
    });

    test('nor when its value cannot be read', () async {
      // The server is content, and only the client knows.
      final connection = await server();
      final reply = Reply.result(
        {'v': 3614}, // tsvector
        [
          [
            [0, 0, 0, 9],
          ],
        ],
      );
      replies['two'] = reply.sublist(0, reply.length - Reply.ready().length);
      late Future<void> lost;
      await expectLater(
        connection.transaction((tx) async {
          unawaited(tx.execute('one', const []));
          lost = expectLater(
            tx.select('two', const []),
            throwsA(isA<pg.PgException>()),
          );
          unawaited(expectLater(tx.execute('three', const []), never));
        }),
        throwsA(isA<pg.PgException>()),
      );
      await lost;
      expect(seen, ['I BEGIN', 'T one', 'T two', 'T ROLLBACK']);
    });

    test('or it is not committed', () async {
      final connection = await server();
      late Future<void> lost;
      await expectLater(
        connection.transaction((tx) async {
          unawaited(tx.execute('one', const []));
          lost = expectLater(
            tx.execute('two', [_Unsendable()]),
            throwsA(anything),
          );
          unawaited(expectLater(tx.execute('three', const []), never));
        }),
        throwsA(isNot(isA<pg.ServerException>())),
      );
      await lost;
      expect(seen, ['I BEGIN', 'T one', 'T ROLLBACK']);
    });

    // They fail within the call, before the body can return.
    for (final (name, fail) in [
      (
        'a value that cannot be sent',
        (PgSession tx) => tx.execute('bad', [_Unsendable()]),
      ),
      (
        'a statement that cannot be sent',
        (PgSession tx) => tx.execute('a\x00b', const []),
      ),
      ('a script', (PgSession tx) => tx.script('a\x00b')),
      (
        'a time that is up',
        (PgSession tx) => tx.execute('bad', const [], timeout: Duration.zero),
      ),
    ]) {
      test('or it is not committed: $name, and the first', () async {
        final connection = await server();
        late Future<void> lost;
        await expectLater(
          connection.transaction((tx) async {
            lost = expectLater(fail(tx), throwsA(anything));
            tx.execute('one', const []).ignore();
          }),
          throwsA(anything),
        );
        await lost;
        expect(seen, ['I BEGIN', 'T one', 'T ROLLBACK']);
        expect(connection.isIdle, isTrue);
      });

      test('$name, and the body waits: it may go on', () async {
        final connection = await server();
        await connection.transaction((tx) async {
          await expectLater(fail(tx), throwsA(anything));
        });
        await connection.transaction((tx) async {
          await tx.execute('one', const []);
          try {
            await fail(tx);
          } catch (_) {
            // And returns at once.
          }
        });
        // The first one had nothing for the server.
        expect(seen, ['I BEGIN', 'T one', 'T COMMIT']);
      });
    }
  });

  group('A pool', () {
    test('gives each its turn, and the connection that is free', () async {
      final server = await FakePostgres.start(
        onBatch: (session, last) async {
          await Future<void>.delayed(const Duration(milliseconds: 2));
          session.send(last == '' ? Reply.trusted : reply);
        },
      );
      addTearDown(server.stop);
      final pool = PgWirePool(settings(server));
      final order = <int>[];
      await Future.wait([
        for (var i = 0; i < 20; i++)
          pool.withConnection((c) async {
            order.add(i);
            isTheReply(await c.select('select', const []));
          }),
      ]);
      expect(order, List.generate(20, (i) => i));
      expect(server.sessions, 2);
      await pool.close();
      await expectLater(
        pool.withConnection((c) async {}),
        throwsA(isA<pg.PgException>()),
      );
    });

    test('sends the next query of a caller on a connection that lives, when '
        'the server ended the first with its answer', () async {
      var ends = false;
      final server = await FakePostgres.start(
        onBatch: (session, last) async {
          if (last == '') {
            session.send(Reply.trusted);
          } else if (ends) {
            ends = false;
            // In one write, as a busy application reads them.
            session.send([
              ...reply,
              ...Reply.error('57P01', 'shutting down', severity: 'FATAL'),
            ]);
            await session.socket.close();
          } else {
            session.send(reply);
          }
        },
      );
      addTearDown(server.stop);
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'pgsql',
          connections: {
            'pgsql': ConnectionConfig(
              driver: 'pgsql',
              host: '127.0.0.1',
              port: server.port,
              database: 'd',
              username: 'u',
              options: const {'pool': 1, 'sslmode': 'disable'},
            ),
          },
        ),
      );
      addTearDown(db.closeAll);
      await db.select('first');
      for (var round = 0; round < 3; round++) {
        final sessions = server.sessions;
        ends = true;
        isTheReply(await db.select('select'));
        isTheReply(await db.select('select'));
        expect(server.sessions, sessions + 1);
      }
    });

    test('says so when none becomes free', () async {
      final server = await FakePostgres.start(
        onBatch: (session, _) => session.send(Reply.trusted),
      );
      addTearDown(server.stop);
      final pool = PgWirePool(
        settings(
          server,
          maxConnections: 1,
          // A machine that halts still connects the first within it.
          connectTimeout: const Duration(seconds: 1),
        ),
      );
      final leave = Completer<void>();
      final isIn = Completer<void>();
      final holder = pool.withConnection((_) {
        isIn.complete();
        return leave.future;
      });
      await Future.any<void>([isIn.future, holder]);
      await expectLater(
        pool.withConnection((_) async {}),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            pgPoolTimeout,
          ),
        ),
      );
      leave.complete();
      await holder;
      await pool.withConnection((_) async {});
      await pool.close();
    });

    test('opens another for one whose server went away, also for one that '
        'waits', () async {
      var kills = 1;
      final server = await FakePostgres.start(
        onBatch: (session, last) {
          if (last != '' && kills-- > 0) {
            session.socket.destroy();
          } else {
            session.send(last == '' ? Reply.trusted : reply);
          }
        },
      );
      addTearDown(server.stop);
      final pool = PgWirePool(settings(server, maxConnections: 1));
      final first = pool.withConnection((c) => c.select('a', const []));
      final second = pool.withConnection((c) => c.select('b', const []));
      await expectLater(first, throwsA(isA<pg.PgException>()));
      isTheReply(await second);
      expect(server.sessions, 2);
      await pool.close();
    });

    // The second as on Windows, which takes as long as the connect may.
    for (final delay in [Duration.zero, const Duration(seconds: 2)]) {
      test('that cannot connect tells every one of them, refused after '
          '${delay.inSeconds} s', () async {
        final server = await FakePostgres.start(onBatch: (_, _) {});
        final config = settings(server, maxConnections: 1);
        await server.stop();
        refuseAfter(delay);
        final pool = PgWirePool(config);
        await Future.wait([
          for (var i = 0; i < 3; i++)
            expectLater(
              pool.withConnection((_) async {}),
              throwsA(isA<SocketException>()),
            ),
        ]);
        await pool.close();
      });
    }

    test('whose connections are in use says that none became free, though it '
        'was refused another, or was once', () async {
      final server = await FakePostgres.start(
        onBatch: (session, _) => session.send(Reply.trusted),
      );
      addTearDown(server.stop);
      // What the next attempts to connect wait for until they are refused;
      // those after them succeed.
      final refusals = [Future<void>.value()];
      ClientSockets.use((host, port, {timeout}) async {
        if (refusals.isEmpty) {
          return RawSocket.connect(host, port, timeout: timeout);
        }
        await refusals.removeAt(0);
        throw const SocketException('refused');
      });
      addTearDown(() => ClientSockets.use(null));
      final noneFree = throwsA(
        isA<TimeoutException>().having((e) => e.message, '', pgPoolTimeout),
      );
      final isTheRefusal = throwsA(isA<SocketException>());
      // Also how long those wait that are told so, and long enough that a
      // machine that halts still connects in time.
      final pool = PgWirePool(
        settings(server, connectTimeout: const Duration(milliseconds: 800)),
      );
      await expectLater(pool.withConnection((_) async {}), isTheRefusal);
      final leave = Completer<void>();
      final holders = <Future<void>>[];
      Future<PgConnection> hold() async {
        final isIn = Completer<PgConnection>();
        final holder = pool.withConnection((connection) {
          isIn.complete(connection);
          return leave.future;
        });
        holders.add(holder);
        // One that fails is never in.
        await Future.any<void>([isIn.future, holder]);
        return isIn.future;
      }

      final held = await hold();
      final first = Completer<void>();
      final second = Completer<void>();
      refusals.addAll([first.future, second.future]);
      final told = Future.wait([
        expectLater(pool.withConnection((_) async {}), isTheRefusal),
        // Takes the place of the first, and is refused only once the third
        // has given up.
        expectLater(pool.withConnection((_) async {}), isTheRefusal),
        expectLater(
          pool.withConnection((_) async {}),
          noneFree,
        ).whenComplete(second.complete),
      ]);
      // Not at once: the time of the second ends after that of the third.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      first.complete();
      await told;
      // The other place is taken as well, and both sessions end.
      final other = await hold();
      expect(server.sessions, 2);
      await server.stop();
      await Future.wait([held.closed, other.closed]);
      await expectLater(pool.withConnection((_) async {}), noneFree);
      leave.complete();
      await Future.wait(holders);
      await pool.close();
    });

    test('that is closed by force ends what runs and what connects', () async {
      final server = await FakePostgres.start(
        onBatch: (session, last) {
          if (last == '' && session.messages.length == 1) {
            session.send(Reply.trusted);
          }
        },
      );
      addTearDown(server.stop);
      final pool = PgWirePool(settings(server));
      final running = pool.withConnection((c) => c.select('a', const []));
      final expected = expectLater(running, throwsA(isA<pg.PgException>()));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final connecting = pool.withConnection((c) async => 1);
      final other = expectLater(connecting, throwsA(isA<pg.PgException>()));
      await pool.close(force: true);
      await expected;
      await other;
    });
  });

  test('A driver takes the client its setting names', () {
    PostgresDriver driver(String? name) => PostgresDriver.fromConfig(
      'pgsql',
      ConnectionConfig(
        driver: 'pgsql',
        database: 'd',
        options: {'client': ?name},
      ),
    );
    expect(driver('package').client, PostgresClient.package);
    expect(driver('Daravel').client, PostgresClient.daravel);
    expect(() => driver('libpq'), throwsA(isA<ConfigException>()));
    expect(PostgresDriver.statementCacheSizeOption(null), 100);
    expect(PostgresDriver.statementCacheSizeOption('0'), 0);
    for (final value in ['-1', '1.5', 'many']) {
      expect(
        () => PostgresDriver.statementCacheSizeOption(value),
        throwsA(isA<ConfigException>()),
      );
    }
  });
}

/// A value for JSON that runs code when it is written.
final class _Asking {
  const _Asking(this.toJson);

  final Object? Function() toJson;
}

/// A value that no type of PostgreSQL takes.
final class _Unsendable {
  @override
  String toString() => throw StateError('not sent');
}
