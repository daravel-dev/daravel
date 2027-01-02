// The turn after a batch that is answered whole comes at once; what it brings
// is handed out through the event loop all the same.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

ServerTransportResponse _whole(String text) => ServerTransportResponse(
  status: 200,
  headers: Headers(),
  bytes: utf8.encode(text),
);

String _get(int n, {bool last = false}) =>
    'GET /$n HTTP/1.1\r\nHost: a\r\n${last ? 'Connection: close\r\n' : ''}\r\n';

/// Runs [round] until one says that the core held a batch, which is the only
/// one whose order says anything: whether the next request is there as the one
/// before is answered is the system's, for all that they were sent at once.
/// With a core that never fetches at once none does, and that fails.
Future<void> _untilHeld(Future<bool> Function() round) async {
  for (var i = 0; i < 200; i++) {
    if (await round()) return;
  }
  fail('No turn came at once in 200 rounds.');
}

void main() {
  final skip = testCore() == null ? 'no library of the core' : null;

  Future<ServerTransportListener> serve(
    void Function(ServerTransportExchange exchange) onExchange,
  ) => CoreTransport().bind(
    const ServeOptions(host: '127.0.0.1', port: 0),
    onExchange,
  );

  /// What a client hears that sends [requests] at once, up to the end.
  Future<String> send(int port, String requests) async {
    final client = await Socket.connect('127.0.0.1', port);
    try {
      client.add(utf8.encode(requests));
      return await utf8.decodeStream(client);
    } finally {
      client.destroy();
    }
  }

  test('the work of an answered request ends before the next one of its '
      'connection begins, and a timer has its turn', () async {
    const requests = 20;
    final core = NativeCore.instance!;
    await _untilHeld(() async {
      final said = <String>[];
      var held = 0;
      final server = await serve((exchange) {
        final n = exchange.target.path.substring(1);
        said.add('$n begins');
        unawaited(exchange.respond(_whole(n)));
        Timer.run(() => said.add('$n timer'));
        unawaited(() async {
          await null;
          // The turn after the answer brought the next one already.
          if (core.holdsBatch) held++;
          for (var i = 0; i < 50; i++) {
            await null;
          }
          said.add('$n ends');
        }());
      });
      final answers = await send(
        server.port,
        [for (var n = 1; n <= requests; n++) _get(n, last: n == requests)]
            .join(),
      );
      await server.forceClose();

      expect('HTTP/1.1 200'.allMatches(answers), hasLength(requests));
      final work = said.where((one) => !one.endsWith('timer'));
      expect(work, [
        for (var n = 1; n <= requests; n++) ...['$n begins', '$n ends'],
      ]);
      // Not one turn after the other until no request is left.
      expect(
        said.sublist(0, said.indexOf('$requests begins')),
        contains('1 timer'),
      );
      return held > 0;
    });
  }, skip: skip);

  test('a server that ends with requests fetched and not handed out hands '
      'them to nobody, and the next one serves', () async {
    final core = NativeCore.instance!;
    await _untilHeld(() async {
      final heard = <String>[];
      var held = false;
      late ServerTransportListener first;
      final ended = Completer<void>();
      first = await serve((exchange) {
        heard.add('first ${exchange.target.path}');
        unawaited(exchange.respond(_whole('first')));
        if (ended.isCompleted) return;
        // After the turn that follows the answer, and before what it brought
        // is handed out.
        scheduleMicrotask(() {
          held = core.holdsBatch;
          ended.complete(first.forceClose());
        });
      });
      final cut = send(
        first.port,
        _get(1) + _get(2) + _get(3),
      ).then((_) {}, onError: (Object _) {});
      await ended.future;

      final second = await serve((exchange) {
        heard.add('second ${exchange.target.path}');
        unawaited(exchange.respond(_whole('second')));
      });
      final answer = await send(second.port, _get(4, last: true));
      await cut;
      await second.forceClose();

      expect(answer, endsWith('second'));
      expect(heard, ['first /1', 'second /4']);
      return held;
    });
  }, skip: skip);

  test('a server that stops hands out nothing it holds before the work of the '
      'request before has ended', () async {
    final core = NativeCore.instance!;
    await _untilHeld(() async {
      final said = <String>[];
      var held = false;
      late ServerTransportListener server;
      final stopped = Completer<void>();
      server = await serve((exchange) {
        final path = exchange.target.path;
        said.add('$path begins');
        unawaited(exchange.respond(_whole(path)));
        if (path != '/1') return;
        scheduleMicrotask(() {
          held = core.holdsBatch;
          said.add('stops');
          stopped.complete(server.close());
        });
        scheduleMicrotask(() => said.add('/1 ends'));
      });
      final answers = await send(server.port, _get(1) + _get(2));
      await stopped.future;
      await server.forceClose();
      if (!held) return false;

      expect(said, ['/1 begins', 'stops', '/1 ends', '/2 begins']);
      // It was fetched before the server stopped, so it is served.
      expect('HTTP/1.1 200'.allMatches(answers), hasLength(2));
      return true;
    });
  }, skip: skip);

  test('a core that fails in the turn that comes at once says so after the '
      'work of the request before has ended', () async {
    final core = NativeCore.instance!;
    final said = <String>[];
    final failed = Completer<void>();
    final log = core.log;
    core.log = (_) {
      said.add('failed');
      failed.complete();
    };
    addTearDown(() => core.log = log);
    final server = await serve((exchange) {
      said.add('begins');
      unawaited(exchange.respond(_whole('lost')));
      // Goes over with the answer, in the turn after this batch.
      core.fail();
      scheduleMicrotask(() => said.add('ends'));
    });
    addTearDown(() => server.forceClose());
    await send(server.port, _get(1)).then((_) {}, onError: (Object _) {});
    await failed.future;

    expect(said, ['begins', 'ends', 'failed']);
  }, skip: skip);

  /// Has the core fail in the turn that comes at once after the answer to a
  /// request, and runs [then] before anybody has heard of that.
  Future<void> failUnheard(
    Future<void> Function(ServerTransportListener server) then,
  ) async {
    final core = NativeCore.instance!;
    final log = core.log;
    core.log = (_) {};
    addTearDown(() => core.log = log);
    final done = Completer<void>();
    late final ServerTransportListener server;
    server = await serve((exchange) {
      unawaited(exchange.respond(_whole('lost')));
      core.fail();
      scheduleMicrotask(() {
        expect(core.holdsBatch, isTrue);
        done.complete(then(server));
      });
    });
    addTearDown(() => server.forceClose());
    await send(server.port, _get(1)).then((_) {}, onError: (Object _) {});
    await done.future;
  }

  test('a socket that connects before anybody has heard of a failure is on '
      'the new core', () async {
    final echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(echo.close);
    echo.listen((peer) => peer.listen(peer.add, onError: (Object _) {}));
    await failUnheard((_) async {
      final socket = await CoreSocket.connect(
        NativeCore.instance!,
        InternetAddress.loopbackIPv4,
        echo.port,
      );
      expect(
        NativeCore.instance!.holdsBatch,
        isFalse,
        reason: 'it is told, and keeps no server',
      );
      addTearDown(socket.close);
      socket.write([7]);
      await socket
          .firstWhere((event) => event == RawSocketEvent.read)
          .timeout(const Duration(seconds: 5));
    });
  }, skip: skip);

  test('a server that begins before anybody has heard of a failure listens '
      'once', () async {
    final core = NativeCore.instance!;
    final logged = <String>[];
    await failUnheard((first) async {
      core.log = logged.add;
      unawaited(first.forceClose());
      final second = await serve(
        (exchange) => unawaited(exchange.respond(_whole('second'))),
      );
      addTearDown(() => second.forceClose());
      final answer = await send(second.port, _get(2, last: true));
      expect(answer, endsWith('second'));
    });
    expect(logged, [contains('The native core failed')]);
  }, skip: skip);
}
