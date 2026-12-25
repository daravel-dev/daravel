import 'dart:async';
import 'dart:collection' show ListQueue;
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// The table whose inserts a run is about.
const String tracedTable = 'trace_rows';

/// The view that the reads which share a connection are of.
const String tracedView = 'trace_naps';

/// Cuts the bytes of one direction of a connection into its messages. The
/// first of a client, a login or a cancel, has no type.
final class _Messages {
  _Messages({required this.ofClient});

  final bool ofClient;
  bool _isFirst = true;
  Uint8List _rest = Uint8List(0);

  static const int login = 0;
  static const int cancel = 1;

  Iterable<Uint8List> add(List<int> bytes) sync* {
    final all = Uint8List.fromList([..._rest, ...bytes]);
    var at = 0;
    while (true) {
      final head = ofClient && _isFirst ? 0 : 1;
      if (all.length - at < head + 4) {
        break;
      }
      final next = at + head + ByteData.sublistView(all).getInt32(at + head);
      if (next > all.length) {
        break;
      }
      yield Uint8List.sublistView(all, at, next);
      at = next;
      _isFirst = false;
    }
    _rest = all.sublist(at);
  }

  /// What the first message of a client is.
  static int kindOf(Uint8List first) =>
      ByteData.sublistView(first).getInt32(4) == 80877102 ? cancel : login;
}

/// What the client writes up to one Sync: the statement of it that counts, the
/// last, and what goes in front.
final class PgUnit {
  PgUnit._({
    required this.op,
    required this.who,
    required this.fronts,
    required this.front,
    required this.isNamed,
    required this.isKept,
    required this.bytes,
  });

  /// `Write`, `Work`, `Undo`, `Commit`, `Rollback`, `OwnCommit`, `OwnRollback`,
  /// `Reset`, `Read`, or null for what is none of the model's.
  final String? op;

  /// The value it was bound with.
  final String who;

  /// `off`, `kept` or `new`: the front of a kept write.
  final String front;

  /// How many statements are in front of it.
  final List<String> fronts;

  /// Whether the server keeps it, and whether it did so before.
  final bool isNamed;
  final bool isKept;
  final List<Uint8List> bytes;

  bool get begins => fronts.contains('BEGIN');
  bool get sets => fronts.any((sql) => sql.startsWith('SAVEPOINT'));
}

typedef _Bound = ({String name, String sql, String value});

final class _Units {
  final Map<String, String> _sql = {}; // By name, of one connection.
  final Set<String> _parsed = {}; // The names in this unit.
  final List<_Bound> _run = [];
  final List<Uint8List> _bytes = [];
  _Bound? _bound;

  static final RegExp _insert = RegExp('^INSERT INTO "?$tracedTable');
  static final RegExp _select = RegExp('^SELECT .* FROM "?$tracedView');

  /// The unit that ends with [message], or null when there is more to come.
  PgUnit? add(Uint8List message) {
    _bytes.add(message);
    (String, int) text(int from) {
      final end = message.indexOf(0, from);
      return (utf8.decode(message.sublist(from, end)), end + 1);
    }

    switch (String.fromCharCode(message.first)) {
      case 'P':
        final (name, next) = text(5);
        _sql[name] = text(next).$1;
        _parsed.add(name);
      case 'B':
        final (name, next) = text(text(5).$2);
        _bound = (
          name: name,
          sql: _sql[name]!,
          value: _lastValue(message, next),
        );
      case 'E':
        _run.add(_bound!);
      case 'Q':
        for (final sql in text(5).$1.split(';')) {
          if (sql.trim().isNotEmpty) {
            _run.add((name: '', sql: sql.trim(), value: ''));
          }
        }
        return _unit();
      case 'S':
        return _unit();
    }
    return null;
  }

  PgUnit _unit() {
    final last = _run.lastOrNull ?? (name: '', sql: '', value: '');
    final fronts = _run.isEmpty ? _run : _run.sublist(0, _run.length - 1);
    // What the client puts there of its own.
    final own = fronts.where((front) => front.sql.startsWith('SELECT'));
    final unit = PgUnit._(
      op: switch (last.sql) {
        'COMMIT' => 'Commit',
        'ROLLBACK' => 'Rollback',
        'COMMIT WORK' => 'OwnCommit',
        'ROLLBACK WORK' => 'OwnRollback',
        'DISCARD ALL' => 'Reset',
        final sql when sql.startsWith('ROLLBACK TO') => 'Undo',
        final sql when _insert.hasMatch(sql) => 'Write',
        final sql when _select.hasMatch(sql) => 'Read',
        _ => null,
      },
      who: last.value,
      fronts: [for (final front in fronts) front.sql],
      front: own.isEmpty
          ? 'off'
          : own.any((front) => _parsed.contains(front.name))
          ? 'new'
          : 'kept',
      isNamed: last.name.isNotEmpty,
      isKept: last.name.isNotEmpty && !_parsed.contains(last.name),
      bytes: [..._bytes],
    );
    _run.clear();
    _parsed.clear();
    _bytes.clear();
    return unit;
  }

  /// The last value of a Bind, as text.
  static String _lastValue(Uint8List message, int from) {
    final data = ByteData.sublistView(message);
    var at = from + 2 + 2 * data.getInt16(from);
    final count = data.getInt16(at);
    at += 2;
    var value = '';
    for (var i = 0; i < count; i++) {
      final length = data.getInt32(at);
      at += 4;
      if (length > 0) {
        value = utf8.decode(
          message.sublist(at, at + length),
          allowMalformed: true,
        );
        at += length;
      }
    }
    return value;
  }
}

/// A message of a server.
Uint8List _message(String type, List<int> body) {
  final message = Uint8List(5 + body.length);
  message[0] = type.codeUnitAt(0);
  ByteData.sublistView(message).setInt32(1, 4 + body.length);
  message.setAll(5, body);
  return message;
}

Uint8List _tag(String tag) => _message('C', [...utf8.encode(tag), 0]);

Uint8List _error(String severity, String code, [String message = 'made up']) =>
    _message('E', [
      for (final field in [
        'S$severity',
        'V$severity',
        'C$code',
        'M$message',
      ]) ...[...utf8.encode(field), 0],
      0,
    ]);

Map<String, String> _fields(Uint8List error) => {
  for (final field
      in utf8.decode(error.sublist(5), allowMalformed: true).split('\x00'))
    if (field.isNotEmpty) field[0]: field.substring(1),
};

/// A guard of the client that is made of no use: the client is shown something
/// else than the server said, and does what it would do without that guard.
/// The run has what the server said.
enum Blind {
  /// The client takes the body's own ROLLBACK for a COMMIT.
  tag,

  /// It does not learn that a statement of its transaction was refused.
  poison,

  /// It takes a connection that just ended for one that the server ended, and
  /// said that nothing is saved.
  uncertain,

  /// It takes a COMMIT without an answer for one that was refused.
  detach,

  /// It takes a write that has run for one refused for its kept statement.
  bound,

  /// It takes the cancel for passed on as soon as it is written.
  channel,
}

/// Writes down what goes over the sockets of the client, in the words of
/// `test_models/postgres/RecoveryTrace.tla` and `ReadsTrace.tla`. It takes the
/// place of `dart:io` in [ClientSockets], so the client knows nothing of it, and
/// there is nothing of it in `lib`.
final class PgRecorder {
  PgRecorder({this.blind});

  final Blind? blind;

  /// The run, once [begin] was called.
  final List<List<Object?>> run = [];

  /// Whether the statements are of a transaction, `Work` and no `Write`.
  bool isTransaction = false;

  /// Reads that share the connection of the first of them, 1 to 3, and who has
  /// it after them, 0. Nothing is said of the other connections.
  bool isShared = false;

  /// Whose turn it is: that of A, and then of B.
  String who = 'A';

  bool _isOn = false;
  bool _keepsWrite = false;
  _RecordedSocket? _last;

  /// Whether the server keeps the write, for the connection it went over last.
  bool get keepsWrite => _keepsWrite;

  /// What came before is none of the run.
  void begin() {
    if (isShared) {
      _last = null;
    }
    _isOn = true;
  }

  void note(List<Object?> event) {
    if (_isOn) {
      run.add(event);
    }
  }

  String _opOf(String op) =>
      op == 'Write' && isTransaction && who == 'A' ? 'Work' : op;

  /// Takes the connections to [port].
  void watch(int port) => ClientSockets.use((host, to, {timeout}) async {
    final raw = await RawSocket.connect(host, to, timeout: timeout);
    return to == port ? _RecordedSocket(raw, this) : raw;
  });

  static void stop() => ClientSockets.use(null);
}

/// What the client has of one [PgUnit].
final class _Awaited {
  _Awaited(this.unit, this.isScript);
  final PgUnit unit;
  final bool isScript;
  late int fronts = unit.fronts.length;
  bool isBound = false;

  /// Of a read that shares its connection, and the last word it had.
  int? number;
  String? word;

  /// The client is shown another answer than there was.
  bool isOther = false;
}

final class _RecordedSocket extends Stream<RawSocketEvent>
    implements RawSocket {
  _RecordedSocket(this._inner, this._recorder);

  final RawSocket _inner;
  final PgRecorder _recorder;
  final StreamController<RawSocketEvent> _events = StreamController(sync: true);
  final _Messages _written = _Messages(ofClient: true);
  final _Messages _read = _Messages(ofClient: false);
  final _Units _units = _Units();
  final ListQueue<_Awaited> _awaited = ListQueue();
  final BytesBuilder _ready = BytesBuilder();
  bool _isCancel = false;
  bool _isFirst = true;
  bool _hasEnded = false;
  bool _saysGoodbye = false;

  Blind? get _blind => _recorder._isOn ? _recorder.blind : null;

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    final taken = _inner.write(buffer, offset, count);
    for (final message in _written.add(
      buffer.sublist(offset, offset + taken),
    )) {
      if (_isFirst) {
        _isFirst = false;
        if (_Messages.kindOf(message) == _Messages.cancel) {
          _isCancel = true;
          _recorder.note(['cancel']);
          if (_blind == Blind.channel) {
            scheduleMicrotask(() => _events.add(RawSocketEvent.readClosed));
          }
        }
        continue;
      }
      if (message.first == 0x70 || message.first == 0x58) {
        _saysGoodbye |= message.first == 0x58; // X; p is a password.
        continue;
      }
      if (_units.add(message) case final unit?) {
        _wrote(unit, isScript: message.first == 0x51);
      }
    }
    if (_together.isNotEmpty) {
      _recorder.note([
        'send',
        [..._together],
      ]);
      _together.clear();
    }
    return taken;
  }

  void _wrote(PgUnit unit, {required bool isScript}) {
    final awaited = _Awaited(unit, isScript);
    _awaited.add(awaited);
    if (_recorder.isShared) {
      _shares(awaited);
    } else if (unit.op == 'Reset') {
      _recorder.note(['reset']);
    } else if (unit.op case final op?) {
      final last = _recorder._last;
      final isNew = last != null && !identical(last, this);
      _recorder._last = this;
      if (op == 'Write') {
        _recorder._keepsWrite = unit.isNamed;
      }
      _recorder.note([
        'send', _recorder.who, _recorder._opOf(op), //
        unit.front, unit.isKept, unit.begins, unit.sets, isNew,
      ]);
    }
  }

  /// The numbers of the shared reads in one write.
  final List<int> _together = [];

  void _shares(_Awaited awaited) {
    final number = int.tryParse(awaited.unit.who);
    if (!_recorder._isOn || number == null || number > 3) {
      return;
    }
    if (number == 1) {
      _recorder._last ??= this;
    }
    if (identical(_recorder._last, this)) {
      awaited.number = number;
      _together.add(number);
    }
  }

  /// What the client gets for [message], and what the run says of it.
  Iterable<Uint8List> _hears(Uint8List message) sync* {
    final type = String.fromCharCode(message.first);
    final awaited = _awaited.firstOrNull;
    final op = awaited?.unit.op;
    if (awaited == null ||
        op == null ||
        op == 'Reset' ||
        _recorder.isShared && awaited.number == null) {
      if (type == 'Z' && _awaited.isNotEmpty) {
        _awaited.removeFirst();
      }
      yield message;
      return;
    }
    void says(String word) {
      if (awaited.number case final number?) {
        if (word == 'Z') {
          _recorder.note(['read', number, awaited.word]);
        }
        awaited.word = word == 'ok' ? 'rows' : word;
      } else {
        _recorder.note(['read', word]);
      }
    }

    switch (type) {
      case '2' when awaited.fronts == 0:
        says('bound');
        awaited.isBound = true;
        if (_blind == Blind.bound && op == 'Write') {
          awaited.isOther = true;
          return;
        }
      case 'D' when awaited.isOther:
        return;
      case 'C' when awaited.fronts > 0:
        if (--awaited.fronts == 0) {
          says('front');
        }
      case 'C':
        // A script has no word for it, and has come as far.
        if (awaited.isScript) {
          says('bound');
        }
        final tag = utf8.decode(message.sublist(5, message.length - 1));
        says(tag == 'COMMIT' || tag == 'ROLLBACK' && op != 'Undo' ? tag : 'ok');
        if (_blind == Blind.tag && tag == 'ROLLBACK' && op.startsWith('Own')) {
          yield _tag('COMMIT');
          return;
        }
        if (_blind == Blind.bound && awaited.isOther) {
          yield _error('ERROR', '26000');
          return;
        }
      case 'E':
        final fields = _fields(message);
        final word = _wordOf(fields);
        final isLast = word == 'F' || word == 'P';
        if (awaited.isScript && !isLast) {
          says('bound');
        }
        says(word);
        if (_blind == Blind.poison && op == 'Write') {
          awaited.isOther = true;
          if (!awaited.isBound) {
            yield _message('2', const []);
          }
          yield _tag('INSERT 0 1');
          return;
        }
        if (isLast) {
          _hasEnded = true; // The client hangs up too.
        }
      case 'Z':
        says('Z');
        _awaited.removeFirst();
        if (_blind == Blind.poison && awaited.isOther) {
          yield _message('Z', [0x54]); // T
          return;
        }
    }
    yield message;
  }

  static String _wordOf(Map<String, String> fields) {
    final code = fields['C']!;
    return switch (code) {
      // PostgreSQL names the routine as well.
      '08P01' when fields['R'] == null => 'P',
      _ when fields['V'] == 'FATAL' => 'F',
      '57014' => fields['M']!.contains('user request') ? '57014' : 'timeout',
      '26000' || '40P01' || '40001' => code,
      '0A000' => '42',
      '42501' => 'error',
      _ => code.startsWith('42') ? '42' : 'error',
    };
  }

  void _ended() {
    if (_hasEnded) {
      return;
    }
    _hasEnded = true;
    if (_isCancel) {
      _recorder.note(['cancelEnd']);
      return;
    }
    final op = _awaited.firstOrNull?.unit.op;
    if (op == null || _recorder.isShared && !identical(_recorder._last, this)) {
      return;
    }
    _recorder.note(['end']);
    final made = switch (_blind) {
      Blind.uncertain when op == 'Write' => _error('FATAL', '57P01'),
      Blind.detach when op == 'Commit' => _error('ERROR', '40001'),
      _ => null,
    };
    if (made != null) {
      _ready.add(made);
      _events.add(RawSocketEvent.read);
    }
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final source = _inner.listen(
      (event) {
        switch (event) {
          case RawSocketEvent.read:
            final bytes = _inner.read();
            if (bytes != null) {
              for (final message in _read.add(bytes)) {
                _hears(message).forEach(_ready.add);
              }
              if (_ready.isNotEmpty) {
                _events.add(RawSocketEvent.read);
              }
            }
          case RawSocketEvent.readClosed || RawSocketEvent.closed:
            _ended();
            _events.add(event);
          default:
            _events.add(event);
        }
      },
      onError: (Object error, StackTrace stack) {
        _ended();
        _events.addError(error, stack);
      },
      onDone: () => unawaited(_events.close()),
    );
    _events.onCancel = source.cancel;
    return _events.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Uint8List? read([int? len]) {
    final bytes = _ready.takeBytes();
    if (len != null && len < bytes.length) {
      _ready.add(Uint8List.sublistView(bytes, len));
      return Uint8List.sublistView(bytes, 0, len);
    }
    return bytes.isEmpty ? null : bytes;
  }

  @override
  Future<RawSocket> close() async {
    if (!_hasEnded) {
      _hasEnded = true;
      // Not when the client takes its leave in peace, of a connection that
      // nobody waits for.
      if (!_isCancel && identical(_recorder._last, this)) {
        if (_recorder.isShared) {
          _recorder.note(['closed']);
        } else if (!_saysGoodbye) {
          _recorder.note(['shut']);
        }
      }
    }
    await _inner.close();
    return this;
  }

  @override
  int available() => _ready.length;
  @override
  void shutdown(SocketDirection direction) => _inner.shutdown(direction);
  @override
  bool get readEventsEnabled => _inner.readEventsEnabled;
  @override
  set readEventsEnabled(bool value) => _inner.readEventsEnabled = value;
  @override
  bool get writeEventsEnabled => _inner.writeEventsEnabled;
  @override
  set writeEventsEnabled(bool value) => _inner.writeEventsEnabled = value;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);
  @override
  void setRawOption(RawSocketOption option) => _inner.setRawOption(option);

  // The client uses no more of it.
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What the proxy does wrong with one [PgUnit], once.
enum Fault {
  /// The connection ends, and the server never has it.
  loseRequest,

  /// The connection ends when the server has answered, before the answer.
  loseAnswer,

  /// The connection ends in front of the ReadyForQuery of the answer.
  loseReady,

  /// What is in front of it is refused, as unknown to the server, each time.
  forget,

  /// In place of the answer stand the words of a PgBouncer whose server was
  /// lost, as up to 1.12: no FATAL, and the connection stays open.
  crash,

  /// The server has it twice; the client is given one answer.
  twice,

  /// `ROLLBACK` in the answer becomes `COMMIT`.
  tag,

  /// An error in the answer is left out.
  hideError,
}

/// What the proxy does with the cancels.
enum CancelWay {
  /// Hands one on, and ends its connection when the server does.
  pass,

  /// Hands it on when the story says so.
  hold,

  /// Hands it on; its connection ends when the story says so.
  holdEnd,

  /// Ends its connection at once, and hands it on when the story says so.
  early,
}

/// The way of the client to the server.
final class FaultyProxy {
  FaultyProxy._(this._listener, this._host, this._port, this._recorder);

  static Future<FaultyProxy> start(
    String host,
    int port,
    PgRecorder recorder,
  ) async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = FaultyProxy._(listener, host, port, recorder);
    listener.listen((client) => unawaited(proxy._serve(client)));
    return proxy;
  }

  final ServerSocket _listener;
  final String _host;
  final int _port;
  final PgRecorder _recorder;
  final List<Socket> _sockets = [];
  Completer<void> _go = Completer();
  Completer<void> _came = Completer();

  int get port => _listener.port;

  /// For the next one with this [PgUnit.op].
  final Map<String, Fault> faults = {};
  CancelWay cancels = CancelWay.pass;

  /// A cancel has come.
  Future<void> get cancelCame => _came.future;

  /// What was held goes on.
  void release() => _go.complete();

  Future<void> close() async {
    await _listener.close();
    for (final socket in _sockets) {
      socket.destroy();
    }
  }

  Future<Socket> _connect() async {
    final server = await Socket.connect(_host, _port)
      ..setOption(SocketOption.tcpNoDelay, true);
    server.done.ignore();
    _sockets.add(server);
    return server;
  }

  Future<void> _serve(Socket client) async {
    client.setOption(SocketOption.tcpNoDelay, true);
    client.done.ignore();
    _sockets.add(client);
    final messages = _Messages(ofClient: true);
    final units = _Units();
    var isFirst = true;
    Socket? server;
    Fault? fault;
    var skips = false;

    void hears(Uint8List message) {
      final type = String.fromCharCode(message.first);
      if (skips) {
        skips = type != 'Z';
        return;
      }
      switch (fault) {
        case Fault.loseAnswer:
          if (type == 'Z') {
            client.destroy();
          }
          return;
        case Fault.crash:
          if (type == 'Z') {
            client.add(_error('ERROR', '08P01', 'server conn crashed?'));
          }
          return;
        case Fault.loseReady when type == 'Z':
          client.destroy();
          return;
        case Fault.hideError when type == 'E':
          return;
        case Fault.tag when type == 'C':
          client.add(_tag('COMMIT'));
          return;
        case Fault.twice when type == 'Z':
          skips = true;
        case _:
      }
      if (type == 'Z') {
        fault = null;
      }
      client.add(message);
    }

    // ignore: cancel_subscriptions (it ends with the connection)
    final sub = client.listen(null);
    sub
      ..onError((Object _) {})
      ..onDone(() => server?.destroy())
      ..onData((bytes) async {
        final whole = [...messages.add(bytes)];
        for (final message in whole) {
          if (isFirst) {
            isFirst = false;
            if (_Messages.kindOf(message) == _Messages.cancel) {
              unawaited(_cancel(client, message));
              return;
            }
            sub.pause();
            final answers = _Messages(ofClient: false);
            server = await _connect();
            server!.listen(
              (bytes) => answers.add(bytes).forEach(hears),
              onDone: () =>
                  unawaited(client.close().then<void>((_) {}, onError: (_) {})),
              onError: (Object _) {},
            );
            server!.add(message);
            sub.resume();
            continue;
          }
          if (message.first == 0x70 || message.first == 0x58) {
            server!.add(message); // p, a password, and X.
            continue;
          }
          final unit = units.add(message);
          if (unit == null) {
            continue;
          }
          fault = faults.remove(unit.op) ?? fault;
          if (fault == Fault.loseRequest) {
            client.destroy();
            server!.destroy();
            return;
          }
          if (fault == Fault.forget) {
            if (unit.front != 'off') {
              client
                ..add(_error('ERROR', '26000'))
                ..add(_message('Z', [0x49])); // I
              continue;
            }
            fault = null;
          }
          unit.bytes.forEach(server!.add);
          if (fault == Fault.twice) {
            unit.bytes.forEach(server!.add);
          }
        }
      });
  }

  Future<void> _cancel(Socket client, Uint8List message) async {
    final way = cancels;
    _came.complete();
    if (way == CancelWay.early) {
      client.destroy();
    }
    if (way == CancelWay.early || way == CancelWay.hold) {
      await _go.future;
    }
    // ignore: close_sinks (the server closes it; else [close] does)
    final server = await _connect();
    _recorder.note(['handed']);
    server.add(message);
    await server.drain<void>().catchError((_) {});
    if (way == CancelWay.holdEnd) {
      await _go.future;
    }
    client.destroy();
    _go = Completer();
    _came = Completer();
  }
}

/// TLC on `test_models/postgres`: whether a run is one of its models.
final class PgModel {
  PgModel._(this._jar);

  final String _jar;

  static const String _models = 'test_models/postgres';

  /// Null, and [missing] says what, when something it needs is not there.
  /// `tla2tools.jar` is that of `TLA2TOOLS` or the one that
  /// `test_models/postgres/check.sh` has loaded.
  static PgModel? find({void Function(String what)? missing}) {
    final env = Platform.environment;
    final cache = env['XDG_CACHE_HOME'] ?? '${env['HOME']}/.cache';
    final jar = env['TLA2TOOLS'] ?? '$cache/daravel/tla2tools-v1.7.4.jar';
    try {
      if (!File('$_models/RecoveryTrace.tla').existsSync()) {
        missing?.call('$_models is not there');
      } else if (!File(jar).existsSync()) {
        missing?.call('no tla2tools.jar: TLA2TOOLS not set');
      } else if (Process.runSync('java', ['-version']).exitCode != 0) {
        missing?.call('java does not run');
      } else {
        return PgModel._(File(jar).absolute.path);
      }
    } on ProcessException {
      missing?.call('no java');
    }
    return null;
  }

  /// The number of the first step of [run], from 1, that [model] (`Recovery` or
  /// `Reads`) cannot make after those before it; null when it can make all.
  /// [start] is what `<model>Trace.tla` knows of its beginning.
  Future<int?> refuses(
    String model,
    Map<String, Object> start,
    List<List<Object?>> run,
  ) async {
    final dir = Directory.systemTemp.createTempSync('postgres_trace_');
    try {
      for (final file in [
        '$model.tla',
        '${model}Trace.tla',
        '${model}Trace.cfg',
      ]) {
        File('$_models/$file').copySync('${dir.path}/$file');
      }
      File('${dir.path}/TraceData.tla').writeAsStringSync(
        '---- MODULE TraceData ----\n'
        '${[for (final MapEntry(:key, :value) in start.entries) '$key == ${_tla(value)}\n'].join()}'
        'Trace == ${_tla(run)}\n'
        '====\n',
      );
      final tlc = await Process.start('java', [
        '-Djava.io.tmpdir=${dir.path}', '-XX:+UseSerialGC', '-Xmx512m', //
        '-cp', _jar, 'tlc2.TLC', '-workers', '1',
        '-config', '${model}Trace.cfg', '${model}Trace.tla',
      ], workingDirectory: dir.path);
      final late = Timer(const Duration(seconds: 60), tlc.kill);
      final errors = tlc.stderr.transform(utf8.decoder).join();
      final out = await tlc.stdout.transform(utf8.decoder).join();
      final code = await tlc.exitCode;
      late.cancel();
      // How far it got in each state there is: a prefix of the run.
      final reached = {
        for (final line in RegExp(
          r'^<<"prefix", (\d+)>>\r?$',
          multiLine: true,
        ).allMatches(out))
          int.parse(line[1]!),
      };
      if (code != 0 ||
          !out.contains('Model checking completed. No error has been found.') ||
          reached.isEmpty ||
          reached.length > run.length + 1 ||
          !reached.containsAll([for (var i = 0; i < reached.length; i++) i])) {
        throw StateError('TLC ended with $code:\n$out${await errors}');
      }
      return reached.length > run.length ? null : reached.length;
    } finally {
      dir.deleteSync(recursive: true);
    }
  }

  static String _tla(Object? value) => switch (value) {
    final bool value => value ? 'TRUE' : 'FALSE',
    final List<Object?> all => '<<${all.map(_tla).join(', ')}>>',
    _ => jsonEncode(value),
  };
}
