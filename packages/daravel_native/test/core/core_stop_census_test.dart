// What the core tells of its connections when the server stops
// ([ServerEngine.stopCensus]), against what the clients saw: all of it since
// 0.2.0 of the core, and on one from before `unknown` for what that does not
// count.
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

void main() {
  if (testCore() == null) {
    test('the census', () {}, skip: 'No library of the core here.');
    return;
  }

  final counts = testCore()!.census() != null;
  const later = 'The library is from before 0.2.0 of the core.';

  late ServerEngine engine;
  late List<Completer<void>> held;
  setUp(() => held = []);

  Future<int> serve({
    Duration shutdownTimeout = const Duration(seconds: 5),
    int? maxInFlight,
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_NATIVE_BACKEND': 'core',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/ping', (_) => 'pong')
            ..get('/hold', (_) async {
              final hold = Completer<void>();
              held.add(hold);
              await hold.future;
              return 'held';
            })
            ..get(
              '/large',
              (_) => Response.bytes(
                Uint8List(64 << 20),
                contentType: 'application/octet-stream',
              ),
            )
            ..get(
              '/breaks',
              (_) => Response.stream(() async* {
                yield utf8.encode('begun');
                final hold = Completer<void>();
                held.add(hold);
                await hold.future;
                throw StateError('no more');
              }(), contentType: 'text/plain'),
            )
            ..get(
              '/parts',
              (_) => Response.stream(() async* {
                yield utf8.encode('begun');
                final hold = Completer<void>();
                held.add(hold);
                await hold.future;
                yield utf8.encode(' and done');
              }(), contentType: 'text/plain'),
            )
            ..ws('/ws', (socket, _) => socket.add('hello')),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'native',
        drainGrace: const Duration(milliseconds: 200),
        shutdownTimeout: shutdownTimeout,
        maxInFlight: maxInFlight,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: const []),
    );
    await engine.start();
    addTearDown(() => engine.stop(force: true));
    expect(engine.engineName, 'native');
    return engine.port!;
  }

  Future<List<_Client>> clients(int port, int count, [String? path]) async {
    final all = <_Client>[];
    for (var n = 0; n < count; n++) {
      final client = _Client(await Socket.connect('127.0.0.1', port));
      addTearDown(client.socket.destroy);
      if (path != null) {
        client.ask(path);
      }
      all.add(client);
    }
    return all;
  }

  Future<void> until(bool Function() isSo) async {
    while (!isSo()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Map<String, Object?> said() =>
      engine.stopCensus!.toJson()..remove('elapsed_ms');

  /// What the server has to say: [known], and zeros; `unknown` from a library
  /// that does not count the rest.
  Map<String, Object?> census(Map<String, Object?> known) => {
    'engine': 'native',
    'timed_out': false,
    'open': 0,
    'answered': 0,
    'refused': 0,
    'upgraded': 0,
    'dropped_handling': 0,
    'unresolved': 0,
    for (final name in const [
      'accepted',
      'idle_closed',
      'never_used',
      'gone',
      'dropped_waiting',
      'dropped_unread',
      'write_failed',
    ])
      name: counts ? 0 : 'unknown',
    for (final MapEntry(:key, :value) in known.entries)
      if (counts || !_since020.contains(key)) key: value,
  };

  /// Every connection has one end.
  void balances() {
    final json = said();
    expect(
      json['unresolved'],
      0,
      reason: 'the core knows the end of each: $json',
    );
    expect(
      [for (final name in StopCensus.ends) json[name]! as int]
          .fold(0, (sum, n) => sum + n),
      (json['open']! as int) + (json['accepted']! as int),
      reason: '$json',
    );
  }

  test('what was open, idle ones and WebSockets too, and who was '
      'answered', () async {
    final port = await serve();
    final idle = await clients(port, 4, '/ping');
    await until(() => idle.every((client) => client.answers == 1));
    final slow = await clients(port, 3, '/hold');
    await until(() => held.length == 3);
    final socket = await WebSocket.connect('ws://127.0.0.1:$port/ws');
    addTearDown(() => socket.close());
    socket.listen(null);
    await until(() => engine.openWebSockets == 1);
    final stopping = engine.stop();
    // One of the idle ones asks once more, and is answered for the last time.
    idle.first.ask('/ping');
    for (final hold in held) {
      hold.complete();
    }
    await stopping;
    await until(() => [...idle, ...slow].every((client) => client.isEnded));
    expect(idle.first.answers, 2);
    expect(slow.map((client) => client.answers), everyElement(1));
    expect(
      said(),
      census({'open': 8, 'answered': 4, 'idle_closed': 3, 'upgraded': 1}),
    );
    expect(engine.stopCensus!.hasLosses, isFalse);
  });

  test('connections that nobody used are no loss, half a request is '
      'one', () async {
    final port = await serve();
    await clients(port, 3);
    final half = (await clients(port, 1)).single..socket.write('GET /ping HTT');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await engine.stop();
    expect(said(), census({'open': 4, 'never_used': 3, 'dropped_unread': 1}));
    expect(engine.stopCensus!.hasLosses, counts);
    await until(() => half.isEnded);

    final again = await serve();
    await clients(again, 3);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await engine.stop();
    // The core goes on counting; the line is of this stop alone.
    expect(said(), census({'open': 3, 'never_used': 3}));
    expect(engine.stopCensus!.hasLosses, isFalse);
  });

  test('also a forced end looks whether something waits', () async {
    final port = await serve();
    final used = (await clients(port, 1, '/ping')).single;
    await until(() => used.answers == 1);
    await clients(port, 2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await engine.stop(force: true);
    expect(
      said(),
      counts
          ? census({'open': 3, 'idle_closed': 1, 'never_used': 2})
          : census({'open': 3, 'unresolved': 3}),
    );
  });

  test('a WebSocket that is there from before the stop to its end, and never '
      'answers the close', () async {
    final port = await serve(
      shutdownTimeout: const Duration(milliseconds: 600),
    );
    final client = (await clients(port, 1)).single..socket.write(_handshake);
    await until(() => client.status == 101 && engine.openWebSockets == 1);
    await engine.stop();
    expect(said(), census({'open': 1, 'upgraded': 1}));
  });

  test('a stop between the moment in which a connection leaves HTTP and the '
      'one in which it is a WebSocket of the server', () async {
    addTearDown(() => ServerEngine.webSocketUpgradeOverride = null);
    ServerEngine.webSocketUpgradeOverride =
        (
          request, {
          compression = CompressionOptions.compressionDefault,
          maxPayloadLength,
        }) async {
          final socket = await WebSocketTransformer.upgrade(
            request,
            compression: compression,
            maxPayloadLength: maxPayloadLength!,
          );
          unawaited(engine.stop());
          return socket;
        };
    final port = await serve();
    final client = (await clients(port, 1)).single..socket.write(_handshake);
    await until(() => client.status == 101);
    await engine.done;
    expect(said(), census({'open': 1, 'upgraded': 1}));
  });

  for (final isForced in [false, true]) {
    test('a stop${isForced ? ' with force' : ''} at any moment of an upgrade: '
        'the connection is in one number', () async {
      final seen = <String>{};
      for (var turns = 0; turns < 24; turns++) {
        final port = await serve();
        final client = (await clients(port, 1)).single;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        client.socket.write(_handshake);
        for (var n = 0; n < turns ~/ 2; n++) {
          await Future<void>.delayed(Duration.zero);
        }
        if (turns.isOdd) {
          await Future<void>.microtask(() {});
        }
        await engine.stop(force: isForced);
        final json = said();
        expect(json['open'], 1, reason: '$turns: $json');
        if (counts) {
          balances();
        }
        seen.addAll(json.keys.where((k) => k != 'open' && json[k] == 1));
        await until(() => client.isEnded);
      }
      if (counts && !isForced) {
        expect(seen, {'upgraded'});
      } else {
        expect(seen, contains('upgraded'));
      }
    });
  }

  test('a request behind an answer that began before the stop, and could not '
      'say that it was the last', () async {
    for (final (:asks, :end) in [
      (asks: false, end: 'answered'),
      (asks: true, end: 'dropped_unread'),
    ]) {
      final port = await serve();
      final client = (await clients(port, 1, '/parts')).single;
      await until(() => held.length == 1);
      final stopping = engine.stop();
      if (asks) {
        client.ask('/ping');
      }
      // The grace is over, in which it would be served.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      held.removeLast().complete();
      await stopping;
      await until(() => client.isEnded);
      expect((client.any, client.isLast), (1, false));
      expect(said(), census({'open': 1, end: 1}));
    }
  }, skip: counts ? null : later);

  test('those that come during the stop, are refused, leave or become a '
      'WebSocket', () async {
    final port = await serve(maxInFlight: 1);
    final leaves = (await clients(port, 1)).single;
    final hold = (await clients(port, 1, '/hold')).single;
    await until(() => held.length == 1);
    final stopping = engine.stop();
    final refused = await clients(port, 2, '/ping');
    await until(() => refused.every((client) => client.isEnded));
    expect(refused.map((client) => client.status), everyElement(503));
    held.single.complete();
    await until(() => hold.isEnded);
    leaves.socket.destroy();
    final socket = await WebSocket.connect('ws://127.0.0.1:$port/ws');
    addTearDown(() => socket.close());
    socket.listen(null);
    await stopping;
    expect(
      said(),
      census({
        'open': 2,
        'accepted': 3,
        'answered': 1,
        'refused': 2,
        'gone': 1,
        'upgraded': 1,
      }),
    );
  });

  test('an answer that breaks off failed, by the handler, the client or the '
      'time', () async {
    final port = await serve(
      shutdownTimeout: const Duration(milliseconds: 900),
    );
    await clients(port, 1, '/breaks');
    await until(() => held.length == 1);
    // Neither reads. One leaves, the other is there when the time is over.
    final slow = await clients(port, 2);
    for (final client in slow) {
      client
        ..reading.pause()
        ..ask('/large');
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final stopping = engine.stop();
    held.single.complete();
    slow.first.left = true;
    Platform.isLinux ? slow.first.reset() : slow.first.socket.destroy();
    await stopping;
    expect(said(), census({'timed_out': true, 'open': 3, 'write_failed': 3}));
    expect(engine.stopCensus!.lost, 3);
  }, skip: counts ? null : later);

  test('a crowd that does everything at once: the server counts what the '
      'clients saw', () async {
    final port = await serve(maxInFlight: 40);
    final dice = Random(7);
    final all = <_Client>[];
    var going = true;
    Future<void> one(int n) async {
      final client = (await clients(port, 1)).single;
      all.add(client);
      switch (n % 6) {
        case 0:
          return;
        case 1:
          client.socket.write('GET /ping HTTP/1.1\r\nHo');
        case 2:
          await Future<void>.delayed(Duration(milliseconds: dice.nextInt(300)));
          client
            ..left = true
            ..socket.destroy();
        case 3:
          client.ask('/hold');
        default:
          // Asks until an answer says that it is the last.
          for (var asked = 0; going && !client.isEnded; asked++) {
            client.ask('/ping');
            await until(() => client.isEnded || client.any > asked);
          }
      }
    }

    final asking = [for (var n = 0; n < 240; n++) one(n)];
    await until(() => all.length == 240);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final stopping = engine.stop();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    for (final hold in [...held]) {
      hold.complete();
    }
    held.clear();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    for (final hold in held) {
      hold.complete();
    }
    await stopping;
    going = false;
    await Future.wait(asking);
    await until(() => all.every((client) => client.isEnded || client.left));
    balances();
    final json = said();
    final last = [
      for (final client in all)
        if (!client.left && client.isLast) client.status,
    ];
    expect(json['refused'], last.where((s) => s == 503).length);
    expect(json['answered'], last.where((s) => s == 200).length);
    expect(json['never_used'], 40);
    expect(json['dropped_unread'], 40);
    expect(json['dropped_handling'], 0);
    expect(json['write_failed'], 0);
    expect(engine.stopCensus!.lost, 40);
  }, skip: counts ? null : later);

  /// It starts anew without the connections it had, whatever the version.
  for (final (:step, :what) in [
    (step: 0, what: 'before the stop'),
    (step: 1, what: 'as the stop begins'),
    (step: 2, what: 'during the stop'),
  ]) {
    test('a core that fails $what', () async {
      final port = await serve();
      final core = testCore()!;
      core.log = (_) {};
      addTearDown(() => core.log = stderr.writeln);
      final idle = await clients(port, 3, '/ping');
      await until(() => idle.every((client) => client.answers == 1));
      if (step < 2) {
        core.fail();
        if (step == 0) {
          await until(() => idle.every((client) => client.isEnded));
        }
      }
      final stopping = engine.stop();
      if (step == 2) {
        core.fail();
      }
      await stopping;
      await until(() => idle.every((client) => client.isEnded));
      if (step == 0) {
        // They were lost, and not by the stop: the core said so.
        expect(said(), census(const {}));
        return;
      }
      expect(said(), {
        for (final name in said().keys) name: 'unknown',
        'engine': 'native',
        'timed_out': false,
        if (step == 2) 'open': 3,
      });
      expect(engine.stopCensus!.hasLosses, isTrue);
    });
  }

  for (final isForced in [true, false]) {
    test('${isForced ? 'a forced stop' : 'SHUTDOWN_TIMEOUT'} says how many '
        'handlers it cut off', () async {
      final port = await serve(
        shutdownTimeout: const Duration(milliseconds: 500),
      );
      final cut = await clients(port, 3, '/hold');
      await until(() => held.length == 3);
      // It left before: nobody was cut off there. (One that only closes may
      // read yet, for all that the server knows.)
      if (Platform.isLinux) {
        cut.first.reset();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final left = Platform.isLinux ? 2 : 3;
      await engine.stop(force: isForced);
      expect(
        said(),
        census({
          'timed_out': !isForced,
          'open': left,
          'dropped_handling': left,
        }),
      );
      expect(engine.stopCensus!.hasLosses, isTrue);
      await until(() => cut.every((client) => client.isEnded));
      expect(cut.map((client) => client.answers), everyElement(0));
      for (final hold in held) {
        hold.complete();
      }
    });
  }
}

const String _handshake =
    'GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n'
    'Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n'
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n';

/// What only a core since 0.2.0 tells.
const Set<String> _since020 = {
  'accepted',
  'idle_closed',
  'never_used',
  'gone',
  'dropped_waiting',
  'dropped_unread',
  'write_failed',
};

final class _Client {
  _Client(this.socket) {
    reading = socket.listen(
      _bytes.addAll,
      onDone: _end,
      onError: (_) => _end(),
    );
    socket.done.ignore();
  }

  final Socket socket;
  // Ends with the socket.
  // ignore: cancel_subscriptions
  late final StreamSubscription<Uint8List> reading;

  /// Whether it closed the connection itself.
  bool left = false;
  final List<int> _bytes = [];
  bool isEnded = false;

  /// Closes it with a reset, on Linux: `SO_LINGER` of no time.
  void reset() =>
      (socket..setRawOption(
            RawSocketOption(
              1,
              13,
              Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
            ),
          ))
          .destroy();

  void _end() {
    isEnded = true;
    socket.destroy();
  }

  void ask(String path) =>
      socket.write('GET $path HTTP/1.1\r\nHost: x\r\n\r\n');

  int get answers => 'HTTP/1.1 200'.allMatches(latin1.decode(_bytes)).length;

  /// All answers, whatever the status, and that of the last.
  int get any => _statuses.length;
  int? get status => _statuses.lastOrNull;
  List<int> get _statuses => [
    for (final match in RegExp(
      r'HTTP/1\.1 (\d{3})',
    ).allMatches(latin1.decode(_bytes)))
      int.parse(match[1]!),
  ];

  /// Whether an answer said that it was the last.
  bool get isLast =>
      latin1.decode(_bytes).toLowerCase().contains('connection: close');
}
