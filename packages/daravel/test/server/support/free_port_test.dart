import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

import 'free_port.dart';

void main() {
  test('nobody gets a port that somebody else got before and does not listen '
      'on yet', () async {
    final given = <int>{};
    for (var i = 0; i < 20; i++) {
      final first = await freePort(4, (from: 19000, to: 19200));
      for (var port = first; port < first + 4; port++) {
        expect(given.add(port), isTrue, reason: 'port $port, a second time');
      }
    }
  });

  test('where none is free that is an error, and not a search without '
      'end', () async {
    final port = await freePort();
    await expectLater(
      freePort(1, (from: port, to: port + 1)),
      throwsA(
        isA<StateError>()
            .having((e) => e.message, 'message', contains('from $port to'))
            .having((e) => e.message, 'message', contains('SocketException')),
      ),
    );
  });

  group('while programs are started,', () {
    /// Runs [body] while isolates beside this one start programs, as the other
    /// files of a run do: `Process.start` holds up its own isolate until the
    /// program runs.
    Future<void> whileStarting(Future<void> Function() body) async {
      final beside = [for (var i = 0; i < 4; i++) await _Starting.beside()];
      try {
        await body();
      } finally {
        await Future.wait([for (final each in beside) each.stop()]);
      }
    }

    Future<bool> accepts(int port) async {
      try {
        (await Socket.connect(InternetAddress.loopbackIPv4, port)).destroy();
        return true;
      } on SocketException {
        return false;
      } on OSError {
        // Accepted, and reset at once.
        return true;
      }
    }

    test('nobody accepts on the ports that are given', () async {
      final accepting = <int>[];
      await whileStarting(() async {
        for (var i = 0; i < 50; i++) {
          final first = await freePort(2);
          for (final port in [first, first + 1]) {
            if (await accepts(port)) {
              accepting.add(port);
            }
          }
        }
      });
      expect(accepting, isEmpty);
    });

    test('nobody does once a listener is closed and waited for', () async {
      var accepting = 0;
      await whileStarting(() async {
        for (var i = 0; i < 100; i++) {
          final server = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final port = server.port;
          await server.close();
          await untilNobodyListens(port);
          accepting += await accepts(port) ? 1 : 0;
        }
      });
      expect(accepting, 0);
    });
  }, skip: Platform.isWindows ? 'a process is not forked there' : false);
}

/// An isolate that starts one program after the other.
final class _Starting {
  _Starting._(this._stop, this._ended);

  static Future<_Starting> beside() async {
    final ready = ReceivePort();
    final ended = ReceivePort();
    await Isolate.spawn(_start, ready.sendPort, onExit: ended.sendPort);
    return _Starting._(await ready.first as SendPort, ended);
  }

  final SendPort _stop;
  final ReceivePort _ended;

  Future<void> stop() async {
    _stop.send(null);
    await _ended.first;
  }

  static Future<void> _start(SendPort ready) async {
    final stop = ReceivePort();
    ready.send(stop.sendPort);
    var isOver = false;
    unawaited(stop.first.then((_) => isOver = true));
    while (!isOver) {
      await Process.run('true', const []);
    }
  }
}
