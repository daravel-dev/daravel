import 'dart:async';
import 'dart:io';
import 'dart:isolate';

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

    Future<void> bind({bool isLinux = true, bool shared = true}) async {
      port = _Port();
      taken = 0;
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
      });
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

    test('it listens once, also in a long turn in which few come', () async {
      await bind();
      expect(port.bound, all);
      expect(port.listening, 1);
      await connect(3, each: long);
      expect(port.listening, 1);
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
        // Ready for the next time, with the queue that it had.
        expect(port.bound, all);
        expect(port.backlogs, hasLength(1));
      }
      expect(taken, 15);
    });

    test('it listens as often as it may while it refuses requests', () async {
      await bind();
      socket.isHurried = true;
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
      expect(port.listening, 0);
    });

    test('a stop while it binds the others leaves none of them', () async {
      await bind();
      await connect(4, each: long);
      expect(port.listening, all);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final binding = port.holdNextBind();
      port.first.connections.add(_Connection());
      await binding.asked.future;
      final stopped = socket.finish();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // While it is still open: to bind it once it is closed opens it anew.
      expect(port.bound, greaterThan(0));
      binding.goOn.complete();
      await stopped;
      expect(port.bound, 0);
      expect(port.isOpenedAnew, isFalse);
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
  int get bound => _listeners.where((one) => !one.isClosed).length;
  int get listening => _listeners
      .where((one) => !one.isClosed && one.connections.hasListener)
      .length;

  _Held holdNextBind() => _held = _Held();

  Future<ServerSocket> bind(int backlog, {required bool isShared}) async {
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
    final listener = _Listener(StreamController<Socket>());
    _listeners.add(listener);
    return listener;
  }
}

final class _Held {
  final Completer<void> asked = Completer<void>();
  final Completer<void> goOn = Completer<void>();
}

final class _Listener extends StreamView<Socket> implements ServerSocket {
  _Listener(this.connections) : super(connections.stream) {
    // As in dart:io: who no longer listens has closed it.
    connections.onCancel = () => isClosed = true;
  }

  final StreamController<Socket> connections;
  bool isClosed = false;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<ServerSocket> close() async {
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
