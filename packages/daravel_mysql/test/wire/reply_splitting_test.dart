// Daravel's own (not part of mysql_dart): one reply gives the same result
// however the network cuts it.
// @dart=3.6
//
// A fake server answers each command with the same bytes: in one piece, cut
// in two at every byte, one byte at a time, and with the start of the bytes
// glued to what came before. The rows, the later results, the error and the
// state of the connection afterwards must not change. All the cuts of a
// scenario run on one connection, so a byte read too many or too few breaks
// the next one.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:daravel_mysql/src/wire/mysql_protocol.dart';
import 'package:test/test.dart';

const _deadline = Duration(seconds: 10);

void main() {
  late _Server server;
  late MySQLConnection connection;

  Future<MySQLConnection> connect() async {
    final connection = await MySQLConnection.createConnection(
      host: '127.0.0.1',
      port: server.port,
      userName: 'dart',
      password: 'dart',
      secure: false,
    );
    await connection.connect();
    return connection;
  }

  setUp(() async {
    server = await _Server.start();
    connection = await connect();
  });

  tearDown(() async {
    await connection.close().timeout(_deadline, onTimeout: () {});
    await server.close();
  });

  final text = _Ask('text', (c) => c.execute('SELECT'));
  final prepared = _Ask('prepared', (c) => c.execute('SELECT ?', [1]));
  final textStream =
      _Ask('text stream', (c) => c.execute('SELECT', null, true), stream: true);
  final preparedStream = _Ask(
      'prepared stream', (c) => c.execute('SELECT ?', [1], true),
      stream: true);

  final textResult = <List<int>>[
    [_types.length],
    for (final t in _types) t.definition,
    _eof(),
    _textRow([for (final t in _types) t.text]),
    _textRow([for (final _ in _types) null]),
    _textRow([for (final t in _types) t.text]),
    _eof(),
  ];
  final binaryResult = <List<int>>[
    [_types.length],
    for (final t in _types) t.definition,
    _eof(),
    _binaryRow([for (final t in _types) t.binary]),
    _binaryRow([for (final _ in _types) null]),
    _binaryRow([for (final t in _types) t.binary]),
    _eof(),
  ];
  final rows = [
    {for (final t in _types) t.name: t.value},
    {for (final t in _types) t.name: null},
    {for (final t in _types) t.name: t.value},
  ].map(_row).join('\n');
  final small = [
    [1],
    _definition('n', 0x08),
    _eof(),
  ];

  // The reply, the ways to ask for it and what each of them must report.
  final scenarios = <String, (List<List<int>>, Map<_Ask, String>)>{
    'rows of every type, text protocol': (
      textResult,
      {text: rows, textStream: rows},
    ),
    'rows of every type, binary protocol': (
      binaryResult,
      {prepared: rows, preparedStream: rows},
    ),
    'no rows': (
      [...small, _eof()],
      {text: '', prepared: '', textStream: '', preparedStream: ''},
    ),
    'an OK': (
      [_ok(affected: 300, id: 70000)],
      {
        text: 'affected 300, id 70000',
        prepared: 'affected 300, id 70000',
        textStream: '',
        preparedStream: '',
      },
    ),
    'an error at once': (
      [_error],
      {
        for (final ask in [text, prepared, textStream, preparedStream])
          ask: _failure,
      },
    ),
    'an error in place of the first row': (
      [...small, _error],
      {
        text: _failure,
        prepared: _failure,
        textStream: _failure,
        preparedStream: _failure,
      },
    ),
    'an error in place of the end of the definitions': (
      [...small.take(2), _error],
      {
        text: _failure,
        prepared: _failure,
        textStream: _failure,
        preparedStream: _failure,
      },
    ),
    'an error after two text rows': (
      [
        ...small,
        _textRow([ascii.encode('1')]),
        _textRow([ascii.encode('2')]),
        _error,
      ],
      {text: _failure, textStream: 'n: String 1\nn: String 2\n$_failure'},
    ),
    'an error after two binary rows': (
      [
        ...small,
        _binaryRow([_int64(1)]),
        _binaryRow([_int64(2)]),
        _error,
      ],
      {
        prepared: _failure,
        preparedStream: 'n: String 1\nn: String 2\n$_failure',
      },
    ),
    'several text results': (
      [
        ...small,
        _textRow([ascii.encode('1')]),
        _eof(more: true),
        _ok(affected: 2, id: 9, more: true),
        ...small,
        _textRow([ascii.encode('3')]),
        _textRow([ascii.encode('4')]),
        _eof(),
      ],
      {
        text: 'n: String 1\n--\naffected 2, id 9\n--\nn: String 3\nn: String 4',
        textStream: 'n: String 1',
      },
    ),
    'several binary results (CALL)': (
      [
        ...small,
        _binaryRow([_int64(1)]),
        _eof(more: true),
        ...small,
        _binaryRow([_int64(3)]),
        _eof(more: true),
        _ok(affected: 0, id: 0),
      ],
      {
        prepared: 'n: String 1\n--\nn: String 3\n--\naffected 0, id 0',
        preparedStream: 'n: String 1',
      },
    ),
    'an error in the second result': (
      [
        ...small,
        _textRow([ascii.encode('1')]),
        _eof(more: true),
        _error,
      ],
      {text: _failure, textStream: 'n: String 1\n$_failure'},
    ),
  };

  scenarios.forEach((name, scenario) {
    final (packets, asks) = scenario;
    final bytes = _reply(packets);
    asks.forEach((ask, expected) {
      test('$name, $ask', () async {
        Future<void> check(String how, List<int> cuts) async {
          server.reply = _cut(bytes, cuts);
          expect(await ask(connection), expected, reason: how);
          expect(connection.connected, isTrue, reason: how);
        }

        await check('in one piece', const []);
        for (var at = 1; at < bytes.length; at++) {
          await check('cut at byte $at of ${bytes.length}', [at]);
        }
        await check('byte by byte', [for (var i = 1; i < bytes.length; i++) i]);
        await check('in one piece again', const []);
      }, timeout: const Timeout(Duration(minutes: 2)));
    });
  });

  test('a prepare cut at every byte', () async {
    final prepare = server.prepareReply;
    for (var at = 0; at < prepare.length; at++) {
      server
        ..prepare = _cut(prepare, [if (at > 0) at])
        ..reply = [
          _reply([_ok(affected: 1)])
        ];
      final statement = await connection.prepare('SELECT ?');
      expect(statement.numOfParams, 1, reason: 'cut at byte $at');
      final result = await statement.execute([1]);
      expect(result.affectedRows, BigInt.one, reason: 'cut at byte $at');
      await statement.deallocate();
    }
  });

  group('a payload of 0xffffff bytes or more', () {
    // One value whose row takes [payload] bytes: 0xfd and its length (3
    // bytes), then the bytes.
    Uint8List rowOf(int payload) {
      final row = Uint8List(payload);
      final length = payload - (payload - 4 > 0xffffff ? 9 : 4);
      if (length > 0xffffff) {
        row[0] = 0xfe;
        row.setAll(1, _int64(length));
        row.fillRange(9, payload, 0x61);
      } else {
        row[0] = 0xfd;
        row.setAll(1, [length & 255, length >> 8 & 255, length >> 16]);
        row.fillRange(4, payload, 0x61);
      }
      return row..last = 0x7a;
    }

    const max = mysqlMaxPacketPayloadLength;
    for (final payload in [max - 1, max, max + 1, 2 * max, 2 * max + 5]) {
      test('$payload bytes', () async {
        final before = _reply(small);
        final row = frameLargePayload(rowOf(payload), 4);
        final after = _reply([
          _textRow([ascii.encode('next')]),
          _eof(),
        ]);
        final bytes = Uint8List.fromList([...before, ...row, ...after]);
        // Around both ends of each part: its header and what follows it.
        final edges = [
          for (var at = before.length; at < before.length + row.length;)
            () {
              final here = at;
              at += 4 + (row.length - (at - before.length) - 4).clamp(0, max);
              return here;
            }(),
        ];
        for (final cuts in [
          <int>[],
          for (final edge in edges)
            for (final by in [-1, 1, 3, 4, 5])
              if (edge + by < bytes.length) [edge + by],
          [for (var i = 1 << 20; i < bytes.length; i += 1 << 20) i],
        ]) {
          server.reply = _cut(bytes, cuts);
          final result = await connection.execute('SELECT');
          final values = [for (final row in result.rows) row.colAt(0)];
          expect(values, hasLength(2), reason: 'cut at $cuts');
          final long = values.first as String;
          expect(long.length, payload - (payload - 4 > 0xffffff ? 9 : 4));
          expect(long.codeUnitAt(0), 0x61);
          expect(long.codeUnitAt(long.length - 1), 0x7a);
          expect(values.last, 'next');
        }
        // Up to 17 replies of 33 MB.
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  });

  group('a broken server ends the command and the connection', () {
    void breaks(String name, List<List<int>> packets, Matcher error) {
      for (final pieces in ['one piece', 'bytes']) {
        test('$name, in $pieces', () async {
          final bytes = _reply(packets);
          server.reply = _cut(bytes, [
            if (pieces == 'bytes')
              for (var i = 1; i < bytes.length; i++) i,
          ]);
          await expectLater(
              connection.execute('SELECT').timeout(_deadline), throwsA(error));
          expect(connection.connected, isFalse);
          await expectLater(connection.execute('SELECT').timeout(_deadline),
              throwsA(isA<MySQLClientException>()));
        });
      }
    }

    final protocol = isA<MySQLProtocolException>();
    breaks(
        'no column',
        [
          [0]
        ],
        protocol);
    breaks(
        'more columns than MySQL can have',
        [
          [0xfd, 0, 0, 1],
        ],
        protocol);
    breaks(
        '2^64 - 1 columns',
        [
          [0xfe, ...List.filled(8, 0xff)],
        ],
        protocol);
    breaks(
        'a definition cut short',
        [
          [1],
          _definition('n', 8).sublist(0, 9),
        ],
        protocol);
    breaks(
        'a value longer than its row',
        [
          ...small,
          [5, 0x31],
        ],
        protocol);
    breaks(
        'a value of 2^63 bytes',
        [
          ...small,
          [0xfe, 0, 0, 0, 0, 0, 0, 0, 0x80, 0x31],
        ],
        protocol);
    breaks(
        'a row without its second value',
        [
          [2],
          _definition('a', 8),
          _definition('b', 8),
          _eof(),
          _textRow([ascii.encode('1')]),
        ],
        protocol);
    breaks('an empty packet between the rows', [...small, <int>[]], protocol);
    breaks(
        'a row in place of the end of the definitions',
        [
          ...small.take(2),
          _textRow([ascii.encode('1')]),
        ],
        isA<MySQLException>());
  });

  test('packets after the end of a reply close the connection', () async {
    server.reply = [
      _reply([
        ...small,
        _textRow([ascii.encode('1')]),
        _eof(),
        _ok(affected: 5),
      ])
    ];
    final result = await connection.execute('SELECT');
    expect(result.rows.single.colAt(0), '1');
    await expectLater(
        connection.execute('SELECT'), throwsA(isA<MySQLClientException>()));
    expect(connection.connected, isFalse);
  });

  // Cancelling closes a connection that still has rows to receive. A reply
  // that arrived whole was read whole: nothing is left to skip.
  for (final whole in [true, false]) {
    test('a stream cancelled ${whole ? 'after' : 'before'} the last row came',
        () async {
      final row = _textRow([ascii.encode('1')]);
      final reply = _reply(
          [...small, for (var i = 0; i < 9; i++) row, if (whole) _eof()]);
      server.reply = [reply];
      final result = await connection.execute('SELECT', null, true);
      server.reply = [
        _reply([_ok(affected: 7)])
      ];
      final queued = connection.execute('SELECT 2').then<Object>(
          (result) => result.affectedRows,
          onError: (Object error) => error.runtimeType);
      expect(await result.rowsStream.take(3).length, 3);
      expect(await queued.timeout(_deadline),
          whole ? BigInt.from(7) : MySQLClientException);
      expect(connection.connected, whole);
    });
  }

  // The server has rolled back and is in autocommit: what is sent after such
  // an error would stay. The turn passes on in the pass that reads the error.
  for (final code in [1213, 1020]) {
    for (final pieces in ['one piece', 'bytes']) {
      for (final caught in [true, false]) {
        test(
            'error $code in $pieces, ${caught ? 'caught' : 'not caught'}: '
            'nothing queued behind it is sent', () async {
          final reply = _reply([
            [0xff, code & 255, code >> 8, ...ascii.encode('#40001lost')]
          ]);
          server.replyTo['FAILS'] = pieces == 'bytes'
              ? _cut(reply, [for (var i = 1; i < reply.length; i++) i])
              : [reply];
          server.commands.clear();
          final queued = <Future<Object?>>[];
          final lost = isA<MySQLServerException>()
              .having((error) => error.errorCode, 'errorCode', code);
          await expectLater(connection.transactional((c) async {
            await c.execute('BEFORE');
            final failing = c.execute('FAILS');
            for (var i = 0; i < 20; i++) {
              queued.add(c
                  .execute(
                      i.isEven ? 'BEHIND' : 'BEHIND ?', i.isEven ? null : [i])
                  .then<Object?>((_) => null,
                      onError: (Object error) => error));
            }
            if (!caught) {
              await failing;
            }
            await expectLater(failing, throwsA(lost));
            await expectLater(c.execute('LATER'), throwsA(lost));
          }), throwsA(lost));
          expect(await Future.wait(queued), everyElement(lost));
          expect(server.commands,
              ['START TRANSACTION', 'BEFORE', 'FAILS', 'ROLLBACK']);
          await connection.execute('NEXT');
          expect(server.commands.last, 'NEXT');
        });
      }
    }
  }

  test('a paused stream stops reading from the server', () async {
    // 64 MiB in one result, far more than the system's buffers hold.
    final row = _textRow([Uint8List(1 << 16)..fillRange(0, 1 << 16, 0x61)]);
    const count = 1024;
    server.reply = [
      _reply(small),
      for (var i = 0; i < count; i++) _reply([row], 4 + i),
      _reply([_eof()], 4 + count),
    ];
    final result = await connection.execute('SELECT', null, true);
    var seen = 0;
    final done = Completer<void>();
    // ignore: cancel_subscriptions, it ends with its stream.
    final subscription = result.rowsStream.listen((_) => seen++,
        onError: done.completeError, onDone: done.complete);
    while (seen == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    subscription.pause();
    final queued = connection.execute('SELECT 2');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final written = server.written;
    expect(written, lessThan(count * (1 << 16)),
        reason: 'the server could send everything to a paused reader');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.written, written);
    server.reply = [
      _reply([_ok(affected: 7)])
    ];
    subscription.resume();
    await done.future.timeout(_deadline);
    expect(seen, count);
    expect((await queued).affectedRows, BigInt.from(7));
  });
}

/// A way to run a command, with its result reported as text: the rows with
/// the type of every value, each further result after `--`, and the error
/// that ended it.
class _Ask {
  _Ask(this.name, this.run, {this.stream = false});

  final String name;
  final Future<IResultSet> Function(MySQLConnection connection) run;
  final bool stream;

  @override
  String toString() => name;

  Future<String> call(MySQLConnection connection) async {
    final out = <String>[];
    try {
      final result = await run(connection).timeout(_deadline);
      if (stream) {
        if (result is! EmptyResultSet) {
          await for (final row in result.rowsStream.timeout(_deadline)) {
            out.add(_row(row.assoc()));
          }
        }
      } else {
        for (IResultSet? r = result; r != null; r = r.next) {
          if (!identical(r, result)) out.add('--');
          if (r is EmptyResultSet) {
            out.add('affected ${r.affectedRows}, id ${r.lastInsertID}');
          }
          out.addAll(r.rows.map((row) => _row(row.assoc())));
        }
      }
    } on MySQLServerException catch (error) {
      out.add('$error');
    }
    return out.join('\n');
  }
}

String _row(Map<String, dynamic> row) => row.entries
    .map((e) => '${e.key}: ${switch (e.value) {
          null => 'null',
          final Uint8List bytes => 'bytes ${base64.encode(bytes)}',
          final Object? value => '${value.runtimeType} $value',
        }}')
    .join(', ');

/// A column, its value in both protocols and as the client reads it.
typedef _Type = ({
  String name,
  List<int> definition,
  List<int> text,
  List<int> binary,
  Object value,
});

_Type _type(
  String name,
  int type,
  Object value,
  List<int> binary, {
  int charset = 45,
  int flags = 0,
}) {
  final bytes = value is String ? utf8.encode(value) : value as Uint8List;
  return (
    name: name,
    definition: _definition(name, type, charset: charset, flags: flags),
    text: bytes,
    binary: binary,
    value: value,
  );
}

final _long = 'é漢🙂 ' * 40;
final _types = <_Type>[
  _type('tiny', 0x01, '-5', [0xfb], charset: 63),
  _type('small', 0x02, '65535', [0xff, 0xff], charset: 63, flags: 0x20),
  _type('int', 0x03, '-70000', [0x90, 0xee, 0xfe, 0xff], charset: 63),
  _type('big', 0x08, '-9007199254740993', _int64(-9007199254740993),
      charset: 63),
  _type('ubig', 0x08, '18446744073709551615', List.filled(8, 0xff),
      charset: 63, flags: 0x20),
  _type('real', 0x05, '1.5', _float64(1.5), charset: 63),
  _type('money', 0xf6, '12.340', _lengthEncoded(ascii.encode('12.340')),
      charset: 63),
  _type('at', 0x0c, '2024-02-29 01:02:03.000450',
      [11, 0xe8, 7, 2, 29, 1, 2, 3, 0xc2, 1, 0, 0],
      charset: 63),
  _type('lasted', 0x0b, '-26:03:04', [8, 1, 1, 0, 0, 0, 2, 3, 4], charset: 63),
  _type('empty', 0xfd, '', [0]),
  _type('name', 0xfd, 'naïve', _lengthEncoded(utf8.encode('naïve'))),
  _type('long', 0xfc, _long, _lengthEncoded(utf8.encode(_long))),
  _type('blob', 0xfc, _blob, _lengthEncoded(_blob), charset: 63),
  _type('json', 0xf5, '{"a": [1]}', _lengthEncoded(ascii.encode('{"a": [1]}')),
      charset: 63),
  _type('last', 0xfe, 'z', [1, 0x7a]),
];
final _blob = Uint8List.fromList([for (var i = 0; i < 260; i++) i & 255]);

const _failure = 'MySQLServerException [1146]: no such table';
final _error = [0xff, 0x7a, 0x04, ...ascii.encode('#42S02no such table')];

List<int> _definition(String name, int type,
        {int charset = 63, int flags = 0}) =>
    [
      for (final s in ['def', 'db', 't', 'table', name, 'org_$name'])
        ..._lengthEncoded(utf8.encode(s)),
      0x0c,
      ...[charset & 255, charset >> 8],
      ...[255, 0, 0, 0],
      type,
      ...[flags & 255, flags >> 8],
      ...[0, 0, 0],
    ];

List<int> _eof({bool more = false}) => [0xfe, 0, 0, more ? 0x0a : 2, 0];

List<int> _ok({int affected = 0, int id = 0, bool more = false}) => [
      0,
      ..._length(affected),
      ..._length(id),
      more ? 0x0a : 2,
      ...[0, 0, 0],
    ];

List<int> _textRow(List<List<int>?> values) => [
      for (final value in values)
        if (value == null) 0xfb else ..._lengthEncoded(value),
    ];

List<int> _binaryRow(List<List<int>?> values) {
  final nulls = Uint8List((values.length + 9) >> 3);
  for (var i = 0; i < values.length; i++) {
    if (values[i] == null) nulls[(i + 2) >> 3] |= 1 << ((i + 2) & 7);
  }
  return [
    0,
    ...nulls,
    for (final value in values)
      if (value != null) ...value,
  ];
}

List<int> _length(int n) => n < 251
    ? [n]
    : n < 1 << 16
        ? [0xfc, n & 255, n >> 8]
        : [0xfd, n & 255, n >> 8 & 255, n >> 16];

List<int> _lengthEncoded(List<int> bytes) =>
    [..._length(bytes.length), ...bytes];

Uint8List _int64(int value) =>
    Uint8List(8)..buffer.asByteData().setInt64(0, value, Endian.little);

Uint8List _float64(double value) =>
    Uint8List(8)..buffer.asByteData().setFloat64(0, value, Endian.little);

Uint8List _reply(List<List<int>> payloads, [int sequence = 1]) {
  final out = BytesBuilder();
  for (final payload in payloads) {
    out
      ..add([
        payload.length & 255,
        payload.length >> 8 & 255,
        payload.length >> 16,
        sequence++ & 255,
      ])
      ..add(payload);
  }
  return out.takeBytes();
}

List<Uint8List> _cut(Uint8List bytes, List<int> at) => [
      for (var i = 0; i <= at.length; i++)
        Uint8List.sublistView(
            bytes, i == 0 ? 0 : at[i - 1], i == at.length ? null : at[i]),
    ];

/// Accepts any login, answers a prepare with [prepare] and every other
/// command with [reply], one write per piece.
class _Server {
  _Server._(this._socket) {
    prepare = [prepareReply];
    _socket.listen(_serve);
  }

  static Future<_Server> start() async =>
      _Server._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _socket;
  final _clients = <Socket>[];

  int get port => _socket.port;

  List<Uint8List> reply = [
    _reply([_ok()])
  ];
  late List<Uint8List> prepare;

  /// The replies to these statements, in place of [reply].
  final replyTo = <String, List<Uint8List>>{};

  /// The statements that came as text, and `execute` for each other one.
  final commands = <String>[];

  /// The bytes of the last reply the system took.
  int written = 0;

  /// Statement 1 with one parameter and one column.
  final Uint8List prepareReply = _reply([
    [0, 1, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0],
    _definition('?', 0xfd),
    _eof(),
    _definition('n', 0x08),
    _eof(),
  ]);

  Future<void> close() async {
    for (final client in _clients) {
      client.destroy();
    }
    await _socket.close();
  }

  void _serve(Socket client) {
    _clients.add(client);
    client
      ..setOption(SocketOption.tcpNoDelay, true)
      ..done.ignore()
      ..add(_reply([
        [
          10,
          ...ascii.encode('8.4.0-fake'),
          0,
          ...[1, 0, 0, 0],
          ...List.filled(8, 0x41),
          0,
          // Protocol 4.1, multiple results, plugin authentication.
          ...[0x0f, 0x82, 45, 2, 0, 0x0f, 0],
          21,
          ...List.filled(10, 0),
          ...List.filled(12, 0x42),
          0,
          ...ascii.encode('mysql_native_password'),
          0,
        ]
      ], 0));
    var loggedIn = false;
    var pending = <int>[];
    client.listen((data) {
      pending = [...pending, ...data];
      while (pending.length >= 4) {
        final end = 4 + (pending[0] | pending[1] << 8 | pending[2] << 16);
        if (pending.length < end) return;
        final command = pending[4];
        final sql =
            command == 0x03 ? utf8.decode(pending.sublist(5, end)) : 'execute';
        pending = pending.sublist(end);
        if (!loggedIn) {
          loggedIn = true;
          client.add(_reply([_ok()], 2));
        } else if (command == 0x16) {
          unawaited(_send(client, prepare));
        } else if (command == 0x03 || command == 0x17) {
          commands.add(sql);
          unawaited(_send(client, replyTo[sql] ?? reply));
        }
      }
    }, onError: (_) {}, onDone: client.destroy);
  }

  Future<void> _send(Socket client, List<Uint8List> pieces) async {
    written = 0;
    try {
      for (final piece in pieces) {
        client.add(piece);
        await client.flush();
        written += piece.length;
        // Lets the client read this piece before the next one is written.
        if (pieces.length < 1000) await Future<void>.delayed(Duration.zero);
      }
    } catch (_) {
      // The client closed the connection, as some tests expect.
    }
  }
}
