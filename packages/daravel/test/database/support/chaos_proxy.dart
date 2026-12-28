import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../support/no_delay.dart';

/// A program of its own between a PostgreSQL client and a real server, which
/// hurts what passes through it at a byte that a test names.
///
/// `dart chaos_proxy.dart <host> <port> [<own port>]` listens on a loopback
/// port, a free one when none is given, and takes one JSON command per line on standard input, answering each with one
/// line on standard output. `chaos_client.dart` is the test's side of that.
///
/// - `arm`: counts bytes from 0 again and sets the faults of the next step.
/// - `heal`: no faults any more; what a fault held back goes on its way, in
///   the pieces that were asked for.
/// - `drop`: ends every connection, and answers when each client has heard of
///   it, however long that takes: it has closed its side too.
/// - `shut`: lets no new connection open until `heal` (Linux): the kernel
///   leaves its first packet without an answer, and it comes again after a
///   second.
/// - `stats`: what passed since `arm`, and what is open.
Future<void> main(List<String> args) async {
  final proxy = _Proxy(args[0], int.parse(args[1]));
  final server = await ServerSocket.bind(
    InternetAddress.loopbackIPv4,
    args.length > 2 ? int.parse(args[2]) : 0,
  );
  proxy.listen(server);
  stdout.writeln(jsonEncode({'port': server.port}));
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final command = jsonDecode(line) as Map<String, Object?>;
    if (command['do'] == 'shut') {
      await proxy.shut(server.port);
    }
    if (command['do'] == 'drop') {
      await proxy.drop();
    }
    stdout.writeln(jsonEncode(proxy.obey(command)));
  }
  // The test that started it has gone.
  exit(0);
}

/// One fault: at byte [at] of all that passes in the direction [up] on the
/// sessions, or on the cancel requests with [cancels].
final class _Rule {
  _Rule(Map<String, Object?> json)
    : up = json['dir'] == 'up',
      cancels = json['kind'] == 'cancel',
      at = json['at']! as int,
      act = json['act']! as String,
      wait = Duration(milliseconds: json['ms'] as int? ?? 0);

  final bool up;
  final bool cancels;
  final int at;

  /// `cut` (both sides are closed), `glue` (as `cut`, with the end in the same
  /// packet as the last bytes, on Linux), `reset` (both get an RST), `half` (the
  /// receiver sees the end, the other direction goes on), `orphan` (the client
  /// is cut off and the server hears of it only after [wait]), `stall` (goes
  /// on after [wait]), `hole` (nothing more until `heal`), `freeze` (nothing
  /// in either direction until `heal`), `await-cancel` (goes on [wait] after a
  /// cancel request has reached the server).
  final String act;
  final Duration wait;
  bool fired = false;
}

final class _Proxy {
  _Proxy(this.host, this.port);

  final String host;
  final int port;

  List<_Rule> rules = [];
  Random random = Random(0);

  /// How bytes are handed on: `whole` as they come, `bytes` one at a time,
  /// `chop` in pieces of a random size, `merge` as much as comes in 3 ms.
  String mode = 'whole';

  /// What becomes of a cancel request: `pass`, `refuse` (closed before it is
  /// read), `swallow` (never handed on, never closed), `held` (handed on when
  /// the proxy is healed), `late` (handed on
  /// after [cancelWait]), `linger` (handed on, and its connection closed only
  /// after [cancelWait]).
  String cancel = 'pass';
  Duration cancelWait = Duration.zero;

  /// By kind and direction: sessions up, down, cancels up, down.
  final List<int> passed = [0, 0, 0, 0];
  final List<Object> messages = [];
  bool traces = false;
  int cancelsSeen = 0;
  int cancelsDone = 0;

  /// Completes at `heal`, and with each cancel that has reached the server.
  Completer<void> healed = Completer<void>();
  Completer<void> cancelled = Completer<void>();

  final Set<_Link> links = {};

  Map<String, Object?> obey(Map<String, Object?> command) {
    switch (command['do']) {
      case 'arm':
        _release();
        healed = Completer<void>();
        cancelled = Completer<void>();
        rules = [
          for (final rule in command['rules'] as List? ?? const [])
            _Rule((rule as Map).cast()),
        ];
        random = Random(command['seed'] as int? ?? 0);
        mode = command['mode'] as String? ?? 'whole';
        cancel = command['cancel'] as String? ?? 'pass';
        cancelWait = Duration(milliseconds: command['cancelMs'] as int? ?? 0);
        traces = command['trace'] == true;
        passed.fillRange(0, 4, 0);
        messages.clear();
        cancelsSeen = cancelsDone = 0;
      case 'heal':
        rules = [];
        cancel = 'pass';
        traces = false;
        _open();
        _release();
    }
    return {
      'up': passed[0],
      'down': passed[1],
      'fired': [
        for (final rule in rules)
          if (rule.fired) '${rule.act}@${rule.at}',
      ],
      'cancels': cancelsSeen,
      'clients': links.where((l) => !l.clientGone && !l.isCancel).length,
      'cancelClients': links.where((l) => !l.clientGone && l.isCancel).length,
      if (command['do'] == 'stats' && traces) 'messages': [...messages],
    };
  }

  Future<void> drop() => Future.wait([for (final link in links) link.drop()]);

  late StreamSubscription<Socket> _door;

  /// While it is [shut]: the port, where nobody is let in, and those that wait
  /// there, as many as the kernel takes.
  ServerSocket? _shut;
  final List<Socket> _crowd = [];

  void listen(ServerSocket server) =>
      _door = server.listen((client) => unawaited(accept(client)));

  Future<void> shut(int port) async {
    await _door.cancel();
    // Dart takes in who comes as soon as somebody listens, paused or not.
    _shut = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      port,
      backlog: 1,
    );
    try {
      while (true) {
        _crowd.add(
          await Socket.connect(
            InternetAddress.loopbackIPv4,
            port,
            timeout: const Duration(milliseconds: 100),
          ),
        );
      }
    } on SocketException {
      // It is full.
    }
  }

  void _open() {
    if (_shut case final server?) {
      _shut = null;
      for (final socket in _crowd) {
        socket.destroy();
      }
      _crowd.clear();
      listen(server);
    }
  }

  void _release() {
    if (!healed.isCompleted) {
      healed.complete();
    }
  }

  Future<void> accept(Socket client) async {
    noDelay(client);
    final link = _Link(this, client);
    links.add(link);
    unawaited(client.done.then<void>((_) {}, onError: (_) {}));
    await link.run();
    links.remove(link);
  }
}

/// A client's connection and the one made for it to the server.
final class _Link {
  _Link(this.proxy, this.client);

  final _Proxy proxy;
  final Socket client;
  Socket? server;
  bool isCancel = false;

  /// Whether the client has closed its side.
  bool clientGone = false;
  bool _ended = false;
  final Completer<void> _over = Completer<void>();

  late final _Pipe up = _Pipe(this, isUp: true);
  late final _Pipe down = _Pipe(this, isUp: false);

  Future<void> run() async {
    up.readFrom(client);
    // The first message says what the client wants.
    final first = await up.peek(8);
    if (first != null && ByteData.sublistView(first).getInt32(4) == 80877102) {
      isCancel = true;
      proxy.cancelsSeen++;
      switch (proxy.cancel) {
        case 'refuse':
          end();
        case 'swallow':
          await Future.any([proxy.healed.future, _over.future]);
          end();
        case 'late':
          await Future<void>.delayed(proxy.cancelWait);
        case 'held':
          await Future.any([proxy.healed.future, _over.future]);
      }
      if (_ended) {
        return;
      }
    }
    try {
      final socket = server = await Socket.connect(proxy.host, proxy.port);
      noDelay(socket);
      unawaited(socket.done.then<void>((_) {}, onError: (_) {}));
      if (_ended) {
        socket.destroy();
        return;
      }
      down.readFrom(socket);
      unawaited(up.pump(socket));
      unawaited(down.pump(client));
      await _over.future;
    } on SocketException {
      end();
    }
  }

  /// The server's side ends, the client is told, and then ends its own.
  Future<void> drop() {
    server?.destroy();
    return _over.future;
  }

  /// Closes both sides, with an RST when [reset].
  void end({bool reset = false, Duration serverLater = Duration.zero}) {
    if (_ended) {
      return;
    }
    _ended = true;
    clientGone = true;
    if (reset) {
      _linger(client);
      if (server case final socket?) _linger(socket);
    }
    client.destroy();
    if (serverLater == Duration.zero) {
      server?.destroy();
    } else {
      final socket = server;
      Timer(serverLater, () => socket?.destroy());
    }
    up.stop();
    down.stop();
    if (!_over.isCompleted) {
      _over.complete();
    }
  }

  /// SO_LINGER of 0 seconds: closing sends an RST.
  static void _linger(Socket socket) {
    try {
      socket.setRawOption(
        RawSocketOption(
          RawSocketOption.levelSocket,
          Platform.isMacOS ? 0x80 : 13,
          (ByteData(8)
                ..setInt32(0, 1, Endian.host)
                ..setInt32(4, 0, Endian.host))
              .buffer
              .asUint8List(),
        ),
      );
    } on Object {
      // Closed already.
    }
  }

  void pipeEnded() {
    if (up.isDone && down.isDone) {
      end();
    }
  }
}

/// One direction of a [_Link].
final class _Pipe {
  _Pipe(this.link, {required this.isUp});

  final _Link link;
  final bool isUp;
  _Proxy get proxy => link.proxy;

  StreamSubscription<Uint8List>? _source;
  final ListQueue<Uint8List> _queue = ListQueue();
  int _queued = 0;
  bool _ended = false;
  bool _stopped = false;
  bool isDone = false;
  Completer<void>? _wake;

  /// What it reads ahead of what it hands on: enough to see the end of an
  /// ordinary conversation, too little for the network to swallow a big one.
  static const int _ahead = 256 * 1024;

  void readFrom(Socket socket) {
    void ended([Object? _]) {
      _ended = true;
      if (isUp) {
        link.clientGone = true;
      }
      _awake();
    }

    _source = socket.listen(
      (data) {
        _queue.add(data);
        _queued += data.length;
        if (_queued > _ahead && !_source!.isPaused) {
          _source!.pause();
        }
        _awake();
      },
      onError: ended,
      onDone: ended,
      cancelOnError: true,
    );
  }

  void _awake() {
    final wake = _wake;
    _wake = null;
    wake?.complete();
  }

  void stop() {
    _stopped = true;
    unawaited(_source?.cancel());
    _awake();
  }

  /// The first [count] bytes, which stay; null when it ends before.
  Future<Uint8List?> peek(int count) async {
    while (_queued < count) {
      if (_ended || _stopped) {
        return null;
      }
      await (_wake = Completer<void>()).future;
    }
    final joined = Uint8List.fromList([for (final part in _queue) ...part]);
    _queue
      ..clear()
      ..add(joined);
    return joined;
  }

  int get _counter => (link.isCancel ? 2 : 0) + (isUp ? 0 : 1);

  Iterable<_Rule> get _due => proxy.rules.where(
    (rule) => !rule.fired && rule.up == isUp && rule.cancels == link.isCancel,
  );

  Future<void> pump(Socket sink) async {
    try {
      while (!_stopped) {
        if (_queue.isEmpty) {
          if (_ended) {
            if (link.isCancel && !isUp) {
              if (proxy.cancel == 'linger') {
                await Future<void>.delayed(proxy.cancelWait);
              }
              // The server has closed it: it has passed the cancel on.
              proxy.cancelsDone++;
              if (!proxy.cancelled.isCompleted) {
                proxy.cancelled.complete();
              }
            }
            await sink.close();
            break;
          }
          await (_wake = Completer<void>()).future;
          continue;
        }
        if (proxy.mode == 'merge') {
          await Future<void>.delayed(const Duration(milliseconds: 3));
        }
        await _hand(sink, _take());
      }
    } on Object {
      // The receiver is gone: so is the link.
      link.end();
    }
    isDone = true;
    link.pipeEnded();
  }

  Uint8List _take() {
    final Uint8List chunk;
    if (_queue.length == 1 || proxy.mode != 'merge') {
      chunk = _queue.removeFirst();
    } else {
      final all = BytesBuilder(copy: false);
      _queue.forEach(all.add);
      _queue.clear();
      chunk = all.takeBytes();
    }
    _queued -= chunk.length;
    if (_queued <= _ahead && (_source?.isPaused ?? false)) {
      _source!.resume();
    }
    return chunk;
  }

  Future<void> _hand(Socket sink, Uint8List chunk) async {
    var at = 0;
    while (at < chunk.length && !_stopped) {
      // Before its first byte.
      if (proxy.passed[_counter] == 0) {
        await _fire(sink);
        if (_stopped) return;
      }
      final passed = proxy.passed[_counter];
      var size = switch (proxy.mode) {
        // Big ones only at their beginning: it would take minutes.
        'bytes' => passed < 8192 ? 1 : 65536,
        'chop' =>
          passed < 65536
              ? 1 + proxy.random.nextInt(60)
              : 1 + proxy.random.nextInt(100000),
        _ => chunk.length,
      };
      size = min(size, chunk.length - at);
      for (final rule in _due) {
        if (rule.at > passed) {
          size = min(size, rule.at - passed);
        }
      }
      while (_frozen && !_stopped) {
        await (_wake = Completer<void>()).future;
      }
      if (_stopped) return;
      final part = Uint8List.sublistView(chunk, at, at + size);
      at += size;
      if (proxy.traces && !link.isCancel) {
        _trace(part);
      }
      if (_due.any((rule) => rule.act == 'glue' && rule.at == passed + size)) {
        _cork(sink);
      }
      sink.add(part);
      proxy.passed[_counter] += size;
      if (proxy.mode != 'whole' || _due.isNotEmpty) {
        await sink.flush();
      }
      await _fire(sink);
    }
    await sink.flush();
  }

  /// TCP_CORK: the kernel keeps a packet that is not full until the end.
  static void _cork(Socket sink) {
    if (Platform.isLinux) {
      sink.setRawOption(
        RawSocketOption.fromInt(RawSocketOption.levelTcp, 3, 1),
      );
    }
  }

  Future<void> _fire(Socket sink) async {
    for (final rule in _due.toList()) {
      if (rule.fired || rule.at > proxy.passed[_counter]) {
        continue;
      }
      rule.fired = true;
      final healed = proxy.healed.future;
      switch (rule.act) {
        case 'cut' || 'glue':
          await sink.flush();
          link.end();
        case 'reset':
          await sink.flush();
          link.end(reset: true);
        case 'orphan':
          await sink.flush();
          link.end(serverLater: rule.wait);
        case 'half':
          await sink.flush();
          await sink.close();
          // What still comes is for nobody.
          while (!_stopped && !_ended) {
            _queue.clear();
            _queued = 0;
            if (_source?.isPaused ?? false) _source!.resume();
            await (_wake = Completer<void>()).future;
          }
          _queue.clear();
          _stopped = true;
        case 'stall':
          await Future.any([Future<void>.delayed(rule.wait), healed]);
        case 'hole':
          await Future.any([healed, link._over.future]);
        case 'freeze':
          final other = isUp ? link.down : link.up;
          other._frozen = true;
          await Future.any([healed, link._over.future]);
          other._frozen = false;
          other._awake();
        case 'await-cancel':
          await Future.any([
            proxy.cancelled.future.then((_) => Future<void>.delayed(rule.wait)),
            healed,
          ]);
      }
    }
  }

  bool _frozen = false;

  // The messages of a session, for a report: the type and where it begins.
  int _traced = 0;
  final BytesBuilder _head = BytesBuilder();
  int _skip = 0;

  void _trace(Uint8List part) {
    var i = 0;
    var at = proxy.passed[_counter];
    if (_traced == 0 && isUp) {
      // A startup message has no type; sessions opened in a trace are named
      // by it alone.
      _traced = 1;
      if (part[0] == 0) {
        proxy.messages.add(['up', 'startup', at]);
        return;
      }
    }
    while (i < part.length) {
      if (_skip > 0) {
        final n = min(_skip, part.length - i);
        _skip -= n;
        i += n;
        at += n;
        continue;
      }
      if (_head.isEmpty) {
        proxy.messages.add([
          if (isUp) 'up' else 'down',
          String.fromCharCode(part[i]),
          at,
        ]);
      }
      _head.addByte(part[i++]);
      at++;
      if (_head.length == 5) {
        final head = _head.takeBytes();
        _skip = ByteData.sublistView(head).getInt32(1) - 4;
      }
    }
  }
}
