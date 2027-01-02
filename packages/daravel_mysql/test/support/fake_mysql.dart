import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'no_delay.dart';

/// A server for tests that say themselves what is answered, and when. It
/// takes any login. A prepared statement has one integer parameter and gives
/// it back as the column `n`. `SELECT 1` gives a row, `@@aurora_version` and an
/// unknown command their errors, and every other text OK.
final class FakeMySql {
  FakeMySql._(this._server);

  static Future<FakeMySql> start() async {
    final fake = FakeMySql._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    fake._server.listen((socket) {
      if (fake.open >= fake.room) {
        final (code, message) = fake.refusal(++fake.refused);
        socket
          ..done.ignore()
          ..add(MySqlReply.error(code, message, 0))
          ..close().ignore();
        return;
      }
      _Session(fake, socket);
    });
    return fake;
  }

  final ServerSocket _server;
  final List<Socket> _sockets = [];

  /// What it calls itself in its greeting.
  String version = '8.4.0-fake';

  int get port => _server.port;

  /// The values asked for, in the order they came; a PING is null.
  final List<int?> asked = [];

  /// How many writes of a client held them.
  int reads = 0;

  /// What goes out instead of [right], the answer to a value or a PING (null).
  List<int> Function(int? value, List<int> right) answer = (_, right) => right;

  /// Waited for before each answer.
  Future<void> Function(int? value) before = (_) async {};

  /// Waited for before each answer to something else than a value.
  Future<void> Function(String text) beforeText = (_) async {};

  /// What a client that asks for something else than a value is told, if not
  /// the usual; with [MySqlReply.hangUp] its connection ends instead.
  List<int>? Function(int command, String text) other = (_, _) => null;

  /// Whether a connection says nothing more from this command on. It stays
  /// open.
  bool Function(int command, String text) mutes = (_, _) => false;

  /// The texts that came.
  final List<String> texts = [];

  /// The statements that were executed, by the number each got when it was
  /// prepared.
  final List<int> executed = [];

  /// The texts that were prepared.
  final List<String> prepared = [];

  /// How many statements it keeps for all connections
  /// (`max_prepared_stmt_count`), and which are open.
  int statementRoom = 1 << 30;
  final Set<(Object, int)> statements = {};

  /// Whether each EXECUTE had the types of its parameters.
  final List<bool> typed = [];

  /// What each EXECUTE said of its parameter: its type in two bytes, and the
  /// value.
  final List<List<int>> values = [];

  /// How often it was asked to KILL a statement.
  int get kills => texts.where((text) => text.startsWith('KILL QUERY')).length;

  /// The values that are answered once with the error of a killed statement.
  final Set<int?> fails = {};

  /// That error: most servers give 1317, some another one for a sort.
  (int, String) killError = (1317, 'Query execution was interrupted');

  /// How many connections were opened.
  int connections = 0;

  /// How many of them are open now.
  int open = 0;

  /// How many it lets in at once (`max_connections`), and how often it
  /// refused one more.
  int room = 1 << 30;
  int refused = 0;

  /// The error of the nth refusal, from 1.
  (int, String) Function(int nth) refusal = (_) =>
      (1040, 'Too many connections');

  void drop() {
    for (final socket in _sockets) {
      socket.destroy();
    }
  }

  Future<void> close() async {
    drop();
    await _server.close();
  }
}

/// The packets of answers.
abstract final class MySqlReply {
  /// No answer: the connection ends.
  static const List<int> hangUp = [-1];

  static List<int> packet(int sequence, List<int> payload) => [
    payload.length & 0xff,
    payload.length >> 8 & 0xff,
    payload.length >> 16,
    sequence,
    ...payload,
  ];

  static List<int> ok([int sequence = 1, int status = 2, int changed = 0]) =>
      packet(sequence, [0, changed, 0, status, 0, 0, 0]);

  static List<int> error(int code, String message, [int sequence = 1]) =>
      packet(sequence, [
        ...[0xff, code & 0xff, code >> 8, 0x23],
        ...ascii.encode('HY000$message'),
      ]);

  static List<int> eof(int sequence, [int status = 2]) =>
      packet(sequence, [0xfe, 0, 0, status & 0xff, status >> 8]);

  static List<int> column(
    int sequence,
    String name,
    int type, {
    int length = 20,
  }) => packet(sequence, [
    ...[3, ...ascii.encode('def'), 0, 0, 0],
    ...[name.length, ...ascii.encode(name), 0],
    // utf8mb4 for a text, binary for a number.
    ...[12, type == 253 ? 45 : 63, 0, length, 0, 0, 0, type, 0, 0, 0, 0, 0],
  ]);

  /// What a MariaDB is asked behind a statement that its limit may have hit,
  /// and its answer: how many it has hit in that session.
  static const String asksHits =
      'SELECT CONNECTION_ID(), VARIABLE_VALUE '
      'FROM information_schema.SESSION_STATUS '
      "WHERE VARIABLE_NAME = 'Max_statement_time_exceeded'";
  static List<int> hits(int hits, {int session = 1}) =>
      texts({'CONNECTION_ID()': '$session', 'VARIABLE_VALUE': '$hits'});

  /// No row, in the binary protocol.
  static List<int> none() => [
    ...packet(1, [1]),
    ...column(2, 'n', 8),
    ...eof(3),
    ...eof(4),
  ];

  /// One row with one text, in the text protocol.
  static List<int> text(String value) => texts({'n': value});

  /// One row with these texts under their names, in the text protocol.
  static List<int> texts(Map<String, String> row) {
    var sequence = 1;
    return [
      ...packet(sequence++, [row.length]),
      for (final name in row.keys) ...column(sequence++, name, 253),
      ...eof(sequence++),
      ...packet(sequence++, [
        for (final value in row.values) ...[
          value.length,
          ...ascii.encode(value),
        ],
      ]),
      ...eof(sequence++),
    ];
  }

  /// One row of integers in the binary protocol, or NULLs.
  static List<int> row(
    List<int?> values, {
    List<String>? names,
    int type = 8,
    int length = 20,
    int status = 2,
  }) {
    var sequence = 1;
    final known = values.nonNulls.toList();
    final data = ByteData(known.length * 8);
    for (final (i, value) in known.indexed) {
      data.setInt64(i * 8, value, Endian.little);
    }
    final nulls = List.filled((values.length + 9) ~/ 8, 0);
    for (final (i, value) in values.indexed) {
      if (value == null) {
        nulls[(i + 2) >> 3] |= 1 << (i + 2 & 7);
      }
    }
    return [
      ...packet(sequence++, [values.length]),
      for (var i = 0; i < values.length; i++)
        ...column(sequence++, names?[i] ?? 'n', type, length: length),
      ...eof(sequence++, status),
      ...packet(sequence++, [
        ...[0, ...nulls],
        if (type == 8)
          ...data.buffer.asUint8List()
        else // A text of one byte each.
          for (final _ in known) ...[1, 0x78],
      ]),
      ...eof(sequence++, status),
    ];
  }
}

final class _Session {
  _Session(this._fake, this._socket) {
    _fake._sockets.add(_socket);
    _fake
      ..connections += 1
      ..open += 1;
    noDelay(_socket);
    _socket
      ..done.ignore()
      ..add(
        MySqlReply.packet(0, [
          ...[10, ...ascii.encode(_fake.version), 0, 1, 0, 0, 0],
          ...[...List.filled(8, 65), 0, 0x01, 0xa2, 45, 2, 0, 0x08, 0, 21],
          ...[...List.filled(10, 0), ...List.filled(12, 65), 0],
          ...[...ascii.encode('mysql_native_password'), 0],
        ]),
      );
    _socket.listen(
      _read,
      onError: (_) {},
      onDone: () {
        _fake.open--;
        _fake.statements.removeWhere((one) => one.$1 == this);
        _socket.destroy();
      },
    );
  }

  final FakeMySql _fake;
  final Socket _socket;
  Uint8List _bytes = Uint8List(0);
  bool _isOpen = false;
  bool _isMute = false;
  Future<void> _last = Future<void>.value();
  int _lastStatement = 0;

  void _read(Uint8List data) {
    _bytes = Uint8List.fromList([..._bytes, ...data]);
    var isCounted = false;
    while (_bytes.length >= 4) {
      final end = 4 + (_bytes[0] | _bytes[1] << 8 | _bytes[2] << 16);
      if (_bytes.length < end) {
        return;
      }
      final body = Uint8List.sublistView(_bytes, 4, end);
      _bytes = Uint8List.sublistView(_bytes, end);
      if (!_isOpen) {
        _isOpen = true;
        _socket.add(MySqlReply.ok(2));
        continue;
      }
      final value = switch (body[0]) {
        0x17 => _valueOf(body),
        _ => null,
      };
      if (body[0] == 0x17) {
        // Behind the command, the statement, two numbers and the NULLs.
        _fake.typed.add(body[11] == 1);
        _fake.values.add(body.sublist(12));
      }
      if (body[0] == 0x17 || body[0] == 0x0e) {
        if (!isCounted) {
          isCounted = true;
          _fake.reads++;
        }
        _fake.asked.add(value);
      }
      final text = latin1.decode(body.sublist(1));
      final closed = body[0] == 0x19
          ? ByteData.sublistView(body).getUint32(1, Endian.little)
          : 0;
      _last = _last.then((_) => _answer(body[0], value, text, closed));
    }
  }

  /// The type of the last parameter of each statement: it comes with the first
  /// EXECUTE, and when it changes.
  final Map<int, int> _types = {};

  /// The integer that an EXECUTE has as its value, in as few bytes as the client
  /// needs for it (below 128 one); of anything else the last byte.
  int _valueOf(Uint8List body) {
    final isTyped = body[11] == 1;
    final id = ByteData.sublistView(body).getUint32(1, Endian.little);
    _fake.executed.add(id);
    if (isTyped) {
      _types[id] = body[12];
    }
    final value = ByteData.sublistView(body, isTyped ? 14 : 12);
    return switch ((_types[id], value.lengthInBytes)) {
      (2, 2) => value.getInt16(0, Endian.little),
      (3, 4) => value.getInt32(0, Endian.little),
      (8, 8) => value.getInt64(0, Endian.little),
      _ => body.last,
    };
  }

  static List<int> _usual(int command, String text) => switch (text) {
    _ when command == 0x7f => MySqlReply.error(1047, 'Unknown command'),
    'SELECT 1' => MySqlReply.text('1'),
    _ when text.contains('@@aurora_version') => MySqlReply.error(
      1193,
      'Unknown system variable',
    ),
    _ => MySqlReply.ok(),
  };

  Future<void> _answer(int command, int? value, String text, int closed) async {
    _isMute = _isMute || _fake.mutes(command, text);
    if (_isMute) {
      return;
    }
    try {
      switch (command) {
        case 0x17 || 0x0e:
          await _fake.before(value);
          _socket.add(
            _fake.fails.remove(value)
                ? MySqlReply.error(_fake.killError.$1, _fake.killError.$2)
                : _fake.answer(
                    value,
                    value == null ? MySqlReply.ok() : MySqlReply.row([value]),
                  ),
          );
        case 0x16:
          if (_fake.statements.length >= _fake.statementRoom) {
            _socket.add(
              MySqlReply.error(1461, 'max_prepared_stmt_count is reached'),
            );
            return;
          }
          final id = ++_lastStatement;
          _fake.prepared.add(text);
          _fake.statements.add((this, id));
          _socket.add([
            ...MySqlReply.packet(1, [
              ...[0, id & 0xff, id >> 8, 0, 0],
              ...[1, 0, 1, 0, 0, 0, 0],
            ]),
            ...MySqlReply.column(2, '?', 253),
            ...MySqlReply.eof(3),
            ...MySqlReply.column(4, 'n', 8),
            ...MySqlReply.eof(5),
          ]);
        case 0x01:
          _socket.destroy();
        case 0x19: // A statement is closed: no answer, also to one it has not.
          _fake.statements.remove((this, closed));
        case _:
          _fake.texts.add(text);
          await _fake.beforeText(text);
          final reply = _fake.other(command, text) ?? _usual(command, text);
          if (identical(reply, MySqlReply.hangUp)) {
            _socket.destroy();
          } else {
            _socket.add(reply);
          }
      }
    } on Object {
      // The client has gone.
    }
  }
}
