import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/graceful_server_socket.dart';
import 'package:test/test.dart';

/// How many times one isolate listens on its port: once while it has time for
/// all who come, [GracefulServerSocket.listeners] times when some wait.
void main() {
  group('on a port of the test', () {
    late _Port port;
    late GracefulServerSocket socket;

    /// How long whoever is handed on keeps the event loop.
    late Duration work;
    late int taken;
    late bool hasEnded;

    Future<void> bind({bool isLinux = true, bool shared = true}) async {
      port = _Port();
      taken = 0;
      hasEnded = false;
      work = Duration.zero;
      socket = await IOOverrides.runZoned(
        () => GracefulServerSocket.bind(
          '127.0.0.1',
          0,
          shared: shared,
          isLinux: isLinux,
        ),
        serverSocketBind: (
          address,
          at, {
          backlog = 0,
          v6Only = false,
          shared = false,
        }) => port.bind(backlog, isShared: shared),
      );
      addTearDown(socket.finish);
      socket.listen((_) {
        taken++;
        sleep(work);
      }, onDone: () => hasEnded = true);
    }

    /// [count] connect at once, and [each] is the work with one of them.
    /// Completes when that turn has been looked at.
    Future<void> connect(int count, {Duration each = Duration.zero}) async {
      work = each;
      final all = taken + count;
      for (var n = 0; n < count; n++) {
        port.first.connections.add(_Connection());
      }
      while (taken < all) {
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    Future<void> untilListening(int count) async {
      final clock = Stopwatch()..start();
      while (port.listening != count) {
        expect(clock.elapsed, lessThan(const Duration(seconds: 10)));
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    const long = Duration(milliseconds: 10);
    const all = GracefulServerSocket.listeners;

    /// Until [held] is asked for: connections wait, and then none do.
    Future<void> untilItBinds(_Held held) async {
      for (var round = 0; !held.asked.isCompleted; round++) {
        expect(round, lessThan(4));
        await connect(4, each: long);
        if (!held.asked.isCompleted) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          await connect(1);
        }
      }
    }

    test('it listens once, also in a long turn in which few come', () async {
      await bind();
      expect(port.listening, 1);
      await connect(3, each: long);
      expect(port.listening, 1);
      expect(port.bound, 1);
    });

    test('it listens as often as it may once so many come in a long turn that '
        'others wait, and once again when nobody has waited for a '
        'while', () async {
      await bind();
      for (var round = 0; round < 3; round++) {
        await connect(4, each: long);
        expect(port.listening, all);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await connect(1);
        await untilListening(1);
        expect(port.bound, 1);
        // Each time with the queue that it had.
        expect(port.backlogs, hasLength(1));
      }
      expect(taken, 15);
    });

    test('it listens as often as it may while it refuses requests', () async {
      await bind();
      socket.isHurried = true;
      await pumpEventQueue(times: 1);
      expect(port.listening, all);
      socket.isHurried = false;
      expect(port.listening, all);
    });

    test('it listens as often as it may on the last call of a stop, and then '
        'no more', () async {
      await bind();
      var most = 0;
      await socket.stopAccepting(
        room: () => 60000,
        queue: () {
          most = port.listening;
          return 0;
        },
      );
      expect(most, all);
      expect(port.bound, 0);
      socket.isHurried = true;
      await pumpEventQueue();
      expect(port.bound, 0);
      expect(port.isOpenedAnew, isFalse);
    });

    test('it keeps listening as often as it may when a timer from before it '
        'refused comes late', () async {
      await bind();
      port.first.connections.add(_Connection());
      while (taken < 1) {
        await Future<void>.value();
      }
      socket.isHurried = true;
      await pumpEventQueue(times: 1);
      sleep(const Duration(milliseconds: 300));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(port.listening, all);
    });

    test('its end waits for one that is being bound, which would open the '
        'port anew', () async {
      await bind();
      socket.isHurried = true;
      await socket.finish();
      expect(port.bound, 0);
      expect(port.isOpenedAnew, isFalse);
    });

    for (final isForced in [false, true]) {
      test('a stop does not wait for a bind that never answers'
          '${isForced ? ', nor when it is cut short' : ''}', () async {
        await bind();
        final held = port.holdNextBind();
        await untilItBinds(held);
        final clock = Stopwatch()..start();
        final stopped = socket.stopAccepting(
          within: Duration(seconds: isForced ? 60 : 5),
          room: () => 0,
        );
        final finished = isForced ? socket.finish() : null;
        await stopped.timeout(const Duration(seconds: 10));
        await finished?.timeout(const Duration(seconds: 10));
        expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
        expect(port.bound, 0);
        // It answers after all: closed, and never listened to.
        held.letGo();
        await pumpEventQueue();
        expect(port.last, isNot(port.first));
        expect(port.last.hasListened, isFalse);
        expect(port.bound, 0);
        await socket.finish().timeout(const Duration(seconds: 10));
      });
    }

    test('its end waits for those that it closed before', () async {
      await bind();
      await connect(4, each: long);
      expect(port.listening, all);
      final closing = port.holdClosing();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await connect(1);
      await untilListening(1);
      // The first of them closes at once.
      port.closing = null;
      var isOver = false;
      final stopped = socket
          .stopAccepting(room: () => 0)
          .then((_) => isOver = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(isOver, isFalse);
      closing.letGo();
      await stopped;
      await socket.finish();
      expect(port.bound, 0);
    });

    test('its stream ends also when it is closing some of them just '
        'then', () async {
      await bind();
      await connect(4, each: long);
      final closing = port.holdClosing();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await connect(1);
      await untilListening(1);
      port.closing = null;
      final finished = socket.finish();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(hasEnded, isFalse);
      closing.letGo();
      await finished;
      expect(port.bound, 0);
      expect(hasEnded, isTrue);
    });

    test('it binds again under the same load what it could not '
        'bind', () async {
      await bind();
      port.isFailing = true;
      for (var round = 0; round < 2; round++) {
        await connect(4, each: long);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await connect(1);
      }
      await connect(4, each: long);
      expect(port.listening, 1);
      port.isFailing = false;
      await connect(4, each: long);
      expect(port.listening, all);
      expect(taken, 18);
    });

    test('it accepts no more once one of its listeners has ended', () async {
      await bind(isLinux: false);
      expect(socket.accepting, isTrue);
      await port.last.connections.close();
      await pumpEventQueue();
      expect(socket.accepting, isFalse);
    });

    test('that it cannot bind the others changes nothing for the '
        'first', () async {
      await bind();
      await connect(4, each: long);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      port.isFailing = true;
      await connect(1);
      await untilListening(1);
      await connect(4, each: long);
      await connect(40);
      expect(port.listening, 1);
      expect(taken, 49);
    });

    test('elsewhere than on Linux it always listens as often as it '
        'may', () async {
      await bind(isLinux: false);
      expect(port.listening, all);
      await connect(4, each: long);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await connect(1);
      expect(port.listening, all);
    });

    test('a port that is not shared is listened on once', () async {
      await bind(shared: false);
      await connect(4, each: long);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await connect(1);
      socket.isHurried = true;
      expect(port.bound, 1);
      expect(port.listening, 1);
    });
  });

  test('dart:io binds a port that it has bound without a turn of the event '
      'loop', () async {
    // A stop waits for it without a limit, and the last call begins with it.
    var bound = 0;
    final socket = await IOOverrides.runZoned(
      () => GracefulServerSocket.bind('127.0.0.1', 0, shared: true),
      serverSocketBind:
          (address, port, {backlog = 0, v6Only = false, shared = false}) async {
            final socket = await Zone.root.run(
              () => ServerSocket.bind(
                address,
                port,
                backlog: backlog,
                v6Only: v6Only,
                shared: shared,
              ),
            );
            bound++;
            return socket;
          },
    );
    addTearDown(socket.finish);
    socket.listen((connection) => connection.destroy());
    expect(bound, 1);
    socket.isHurried = true;
    await Future<void>.delayed(Duration.zero);
    expect(bound, GracefulServerSocket.listeners);
  }, testOn: 'linux');

  for (final (how, force, again) in [
    ('', false, false),
    (' when it is forced', true, false),
    (' when it is forced on the way', false, true),
  ]) {
    test('a server stops in its time where a bind never answers$how', () async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      var bound = 0;
      final engine = ServerEngine(
        app,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          engine: 'io',
          shutdownTimeout: Duration(seconds: again ? 60 : 4),
          handleSignals: false,
        ),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await IOOverrides.runZoned(
        engine.start,
        serverSocketBind:
            (address, port, {backlog = 0, v6Only = false, shared = false}) =>
                ++bound > 1
                ? Completer<ServerSocket>().future
                : Zone.root.run(
                    () => ServerSocket.bind(
                      address,
                      port,
                      backlog: backlog,
                      v6Only: v6Only,
                      shared: shared,
                    ),
                  ),
      );
      final port = engine.port!;
      final clock = Stopwatch()..start();
      final stopped = engine.stop(force: force);
      if (again) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        unawaited(engine.stop(force: true));
      }
      await stopped.timeout(const Duration(seconds: 10));
      expect(clock.elapsed, lessThan(const Duration(seconds: 4)));
      expect(bound, force ? 1 : 2);
      await expectLater(
        Socket.connect('127.0.0.1', port),
        throwsA(isA<SocketException>()),
      );
    }, testOn: 'linux');
  }

  test('nobody who connects is lost, however often it changes', () async {
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      shared: true,
    );
    addTearDown(socket.finish);
    var busy = Duration.zero;
    socket.listen((connection) {
      sleep(busy);
      connection.add([0x6f]);
      unawaited(connection.close());
    });
    // Busy with those that come for a quarter of a second, then with time for
    // all for three: long enough to listen once again.
    var quarter = 0;
    final loads = Timer.periodic(const Duration(milliseconds: 250), (_) {
      busy = Duration(milliseconds: quarter++ % 4 == 0 ? 2 : 0);
    });
    addTearDown(loads.cancel);
    final port = socket.port;
    final answers = await Isolate.run(() => _ask(port));
    expect(answers, {'answered': 1200});
    expect(socket.accepting, isTrue);
  });
}

/// 1,200 connections in 2.5 seconds, 12 at once: what became of them.
Future<Map<String, int>> _ask(int port) async {
  final ends = <String, int>{};
  Future<void> one() async {
    var end = 'answered';
    try {
      final socket = await Socket.connect('127.0.0.1', port);
      final heard = await socket
          .fold(0, (sum, data) => sum + data.length)
          .timeout(const Duration(seconds: 20));
      if (heard != 1) {
        end = 'closed';
      }
      socket.destroy();
    } on Object catch (error) {
      end = '${error.runtimeType}';
    }
    ends[end] = (ends[end] ?? 0) + 1;
  }

  final all = <Future<void>>[];
  for (var burst = 0; burst < 100; burst++) {
    for (var n = 0; n < 12; n++) {
      all.add(one());
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  await Future.wait(all);
  return ends;
}

/// A port as `dart:io` has it: one socket of the system for all who bind it
/// shared, which is closed when the last of them closes.
final class _Port {
  final List<_Listener> _listeners = [];
  final Set<int> backlogs = {};
  bool isOpenedAnew = false;
  bool isFailing = false;
  _Held? _held;

  _Listener get first => _listeners.first;
  _Listener get last => _listeners.last;

  /// When set, who is cancelled or closed is bound until it is let go.
  _Held? closing;
  int get bound => _listeners.where((one) => !one.isClosed).length;
  int get listening => _listeners
      .where((one) => !one.isClosed && one.connections.hasListener)
      .length;

  _Held holdNextBind() => _held = _Held();
  _Held holdClosing() => closing = _Held();

  Future<ServerSocket> bind(int backlog, {required bool isShared}) async {
    await null; // As dart:io, which looks at the address first.
    final held = _held;
    _held = null;
    if (held != null) {
      held.asked.complete();
      await held.goOn.future;
    }
    if (isFailing) {
      throw const SocketException('no more');
    }
    isOpenedAnew |= _listeners.isNotEmpty && bound == 0;
    expect(isShared || _listeners.isEmpty, isTrue);
    backlogs.add(backlog);
    final listener = _Listener(this, StreamController<Socket>());
    _listeners.add(listener);
    return listener;
  }
}

final class _Held {
  _Held() {
    addTearDown(letGo);
  }

  final Completer<void> asked = Completer<void>();
  final Completer<void> goOn = Completer<void>();

  void letGo() {
    if (!goOn.isCompleted) {
      goOn.complete();
    }
  }
}

final class _Listener extends StreamView<Socket> implements ServerSocket {
  _Listener(this._of, this.connections) : super(connections.stream) {
    connections
      ..onListen = (() => hasListened = true)
      // As in dart:io: who no longer listens has closed it.
      ..onCancel = close;
  }

  final _Port _of;
  final StreamController<Socket> connections;
  bool hasListened = false;
  bool isClosed = false;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<ServerSocket> close() => _closed;

  late final Future<ServerSocket> _closed = _close();

  Future<ServerSocket> _close() async {
    if (_of.closing case final closing?) {
      await closing.goOn.future;
    }
    isClosed = true;
    return this;
  }
}

final class _Connection implements Socket {
  @override
  void destroy() {}

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
