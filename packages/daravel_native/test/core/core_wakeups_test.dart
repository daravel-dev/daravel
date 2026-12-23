// How often an idle isolate goes to sleep and is woken: each time costs more
// than a short answer does.
// ignore_for_file: experimental_member_use
@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

const _requests = 100;

/// Asks [_requests] times, each time a moment after the answer, or the next
/// request would be there before the server looks. From an isolate of its
/// own: in that of the server it could not ask while the server waits.
Future<void> _ask(int port) => Isolate.run(() {
  final socket = RawSynchronousSocket.connectSync('127.0.0.1', port);
  final request = utf8.encode('GET / HTTP/1.1\r\nHost: a\r\n\r\n');
  for (var i = 0; i < _requests; i++) {
    sleep(const Duration(microseconds: 200));
    socket.writeFromSync(request);
    final answer = <int>[];
    while (!latin1.decode(answer).endsWith('\r\n\r\ndone')) {
      answer.addAll(socket.readSync(4096)!);
    }
  }
  socket.closeSync();
});

/// How often the helper threads of the cores in this process went to sleep.
int _sleeps() {
  var sleeps = 0;
  for (final task in Directory('/proc/self/task').listSync()) {
    try {
      final status = File('${task.path}/status').readAsStringSync();
      if (!status.startsWith('Name:\tdaravel-idle')) continue;
      sleeps += int.parse(
        RegExp(r'\nvoluntary_ctxt_switches:\s+(\d+)').firstMatch(status)![1]!,
      );
    } on FileSystemException {
      // It ended.
    }
  }
  return sleeps;
}

void main() {
  if (testCore() == null) {
    test('the core', () {}, skip: 'no library of the core');
    return;
  }
  late ServerTransportListener server;

  setUp(() async {
    server = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) => unawaited(
        exchange.respond(
          ServerTransportResponse(
            status: 200,
            headers: Headers(),
            bytes: utf8.encode('done'),
          ),
        ),
      ),
    );
  });

  tearDown(() => server.close());

  test('one client that asks on is served without a thread between', () async {
    // A machine with too much to do keeps the client from asking in time.
    var fewest = 1 << 30;
    for (var i = 0; i < 20 && fewest >= _requests; i++) {
      final before = _sleeps();
      await _ask(server.port);
      fewest = min(fewest, _sleeps() - before);
    }
    // Two for each request when the helper hears of all of them.
    expect(fewest, lessThan(_requests));
  });
}
