/// On `dart:io` nobody waits in line while the event loop is only a little
/// late: a request that stands in it lives on with all that was made of it.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

const int _ms = 1000;

void main() {
  late ServerEngine engine;

  /// By how much the first request of a burst makes the event loop late.
  late int lateUs;

  /// How many of the others were begun as they came, and how many by the line.
  late int atOnce;
  late int fromLine;
  var isFirst = true;
  late bool isFirstAtOnce;

  Future<void> serve({Duration limit = const Duration(seconds: 5)}) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/work', (request) {
            if (isFirst) {
              isFirst = false;
              isFirstAtOnce = RequestFramingSocket.handing != null;
              // The others are here by then.
              sleep(const Duration(milliseconds: 20));
              ServeClock.heldAt = ServeClock.heldAt! + lateUs;
            } else if (RequestFramingSocket.handing == null) {
              fromLine++;
            } else {
              atOnce++;
            }
            return 'done';
          }),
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
        engine: 'io',
        maxQueueDelay: limit,
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(engine.stop);
    addTearDown(() => ServeClock.heldAt = null);
  }

  Future<void> burst() async {
    atOnce = fromLine = 0;
    isFirst = true;
    // The lag timer begins with the first of them, and ticks 5 ms later.
    ServeClock.heldAt = null;
    while (engine.lagTimerActive) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    ServeClock.heldAt = ServeClock.read() + 60 * _ms;
    await _askAll(engine.port!, 20);
    expect(atOnce + fromLine, 19);
    expect(isFirstAtOnce, isTrue, reason: 'nothing was late, or did anything');
  }

  for (final (most, limit, what) in [
    (50, const Duration(seconds: 5), '50 ms'),
    // A lag that stays above the limit would be refused by nobody: that takes
    // somebody who waits in line.
    (10, const Duration(milliseconds: 10), 'a limit of less than that'),
  ]) {
    test('up to $what they are begun as they come', () async {
      await serve(limit: limit);
      lateUs = (5 + most) * _ms;
      for (var n = 0; n < 5; n++) {
        await burst();
        expect(fromLine, 0);
      }
    });

    test('beyond $what they wait in line', () async {
      await serve(limit: limit);
      lateUs = (5 + most) * _ms + 1;
      // Unless the timer ticks in between, on a machine that is busy.
      for (var n = 0; n < 20 && (n == 0 || fromLine == 0); n++) {
        await burst();
      }
      expect(fromLine, greaterThan(0));
    });
  }
}

/// Asks [count] times in one go, on connections that the server has accepted.
/// From another isolate, for this one is busy.
Future<void> _askAll(int port, int count) => Isolate.run(() async {
  final sockets = await Future.wait([
    for (var n = 0; n < count; n++) Socket.connect('127.0.0.1', port),
  ]);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  final all = [
    for (final socket in sockets) socket.first.whenComplete(socket.destroy),
  ];
  for (final socket in sockets) {
    socket.write('GET /work HTTP/1.1\r\nHost: a\r\n\r\n');
  }
  await Future.wait(all);
});
