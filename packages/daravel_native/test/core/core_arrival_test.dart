// A request that waits for its turn as the core wrote it down, and is read
// when it has that.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

const _soon = Duration(seconds: 10);

const _get = 'GET /a HTTP/1.1\r\nHost: a\r\n\r\n';

ServerTransportResponse _answer(String text) => ServerTransportResponse(
  status: 200,
  headers: Headers(),
  bytes: utf8.encode(text),
);

/// Leaves with a reset. Of a client that only closes the server cannot tell
/// that it does not wait for the answer.
void _leave(Socket client) {
  client
    ..setRawOption(
      RawSocketOption(
        RawSocketOption.levelSocket,
        Platform.isMacOS ? 0x80 : 13, // SO_LINGER, for no time.
        Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
      ),
    )
    ..destroy();
}

/// All that an exchange says of its request.
Map<String, Object?> _saidBy(ServerTransportExchange exchange) {
  return {
    'method': exchange.method,
    'target': '${exchange.target}',
    'fields': [
      for (final MapEntry(:key, :value) in exchange.headers.entries)
        '$key: $value',
    ],
    'address': exchange.remoteAddress,
    'version': exchange.protocolVersion,
    'body': exchange.body,
    'streams': exchange.bodyStream != null,
  };
}

void main() {
  final core = testCore();
  if (core == null) {
    test('a request not read', () {}, skip: 'No library of the core here.');
    return;
  }

  Future<ServerTransportListener> serve(
    void Function(ServerTransportArrival arrival) onArrival, {
    int? maxHeaderBytes,
    int? maxHeaders,
  }) async {
    final server = await CoreTransport(inlineBody: 16).bindArrivals(
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        maxHeaderBytes: maxHeaderBytes,
        maxHeaders: maxHeaders,
      ),
      onArrival,
    );
    addTearDown(server.forceClose);
    return server;
  }

  Future<Socket> ask(ServerTransportListener server, String request) async {
    final socket = await Socket.connect('127.0.0.1', server.port);
    addTearDown(socket.destroy);
    socket.done.ignore();
    socket.add(latin1.encode(request));
    return socket;
  }

  /// Everything until the connection ends, or until [end].
  Future<String> heard(Socket client, {String? end}) async {
    var got = '';
    try {
      await for (final bytes in client.timeout(_soon)) {
        got += latin1.decode(bytes);
        if (end != null && got.endsWith(end)) break;
      }
    } on SocketException {
      // Cut.
    }
    return got;
  }

  Future<void> until(bool Function() isSo) async {
    final time = Stopwatch()..start();
    while (!isSo()) {
      if (time.elapsed > _soon) throw TimeoutException('Never so');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  test('says when it is read what it would have said as it came', () async {
    final requests = [
      _get,
      'GET /users/12?page=2&q=%C3%A9 HTTP/1.1\r\nHost: a\r\nAccept: */*\r\n'
          'Cookie: a=b\r\ncookie: c=d\r\nX-None:\r\nX-Name: \xe9t\xe9\r\n\r\n',
      'HEAD /${'long/' * 40} HTTP/1.0\r\n\r\n',
      'POST /form HTTP/1.1\r\nHost: a\r\nContent-Length: 11\r\n\r\nhello\x00\xffabcd',
      'PROPFIND /~me/a;b=c HTTP/1.1\r\nHost: a\r\n\r\n',
    ];
    final atOnce = <Map<String, Object?>>[];
    final one = await serve((arrival) {
      final exchange = arrival.read()!;
      atOnce.add(_saidBy(exchange));
      exchange.respond(_answer('')).ignore();
    });
    final methods = <String>[];
    final kept = <ServerTransportKept>[];
    final other = await serve((arrival) {
      methods.add(arrival.method);
      kept.add(arrival.keep());
    });
    // Twice: a target that comes again is read from what the first was.
    final all = [...requests, ...requests];
    for (final (n, request) in all.indexed) {
      await (ask(one, request), ask(other, request)).wait;
      await until(() => atOnce.length > n && kept.length > n);
    }
    // Each batch was written over by the next.
    expect([for (final one in kept) _saidBy(one.read())], atOnce);
    expect(methods, [for (final said in atOnce) said['method']]);
    expect(atOnce.first['target'], '/a');
  });

  test('is told by its method and its path, if that stands there', () async {
    final told = <(String, String?)>[];
    final server = await serve((arrival) {
      told.add((arrival.method, arrival.path));
      arrival.read()?.respond(_answer('')).ignore();
    });
    for (final target in [
      'GET /a/b?c=/../d',
      'DELETE /',
      'GET /a%20b',
      'GET http://a/b',
      'OPTIONS *',
      'GET /a/../b',
    ]) {
      final before = told.length;
      await ask(server, '$target HTTP/1.1\r\nHost: a\r\n\r\n');
      await until(() => told.length > before);
    }
    expect(told, [
      ('GET', '/a/b'),
      ('DELETE', '/'),
      ('GET', null),
      ('GET', null),
      ('OPTIONS', null),
      ('GET', null),
    ]);
  });

  test('has no path if it cannot wait: a body that streams, or a head over a '
      'limit', () async {
    final told = <String?>[];
    final server = await serve(maxHeaderBytes: 200, maxHeaders: 3, (arrival) {
      told.add(arrival.path);
      arrival.read()?.respond(_answer('')).ignore();
    });
    for (final rest in [
      '\r\n',
      'Content-Length: 16\r\n\r\n${'x' * 16}',
      'Content-Length: 17\r\n\r\n${'x' * 17}',
      'Transfer-Encoding: chunked\r\n\r\n5\r\nhe',
      'X: ${'x' * 150}\r\n\r\n',
      'X: ${'x' * 200}\r\n\r\n',
      'X: 1\r\nY: 2\r\n\r\n',
      'X: 1\r\nY: 2\r\nZ: 3\r\n\r\n',
    ]) {
      final before = told.length;
      await ask(server, 'POST /a HTTP/1.1\r\nHost: a\r\n$rest');
      await until(() => told.length > before);
    }
    expect(told, ['/a', '/a', null, null, '/a', null, '/a', null]);
  });

  test('one that is none is answered for the application', () async {
    var isNone = false;
    final server = await serve((arrival) => isNone = arrival.read() == null);
    final client = await ask(server, 'GET /a/../b HTTP/1.1\r\nHost: a\r\n\r\n');
    expect(await heard(client), startsWith('HTTP/1.1 400 '));
    expect(isNone, isTrue);
    await server.close().timeout(_soon);
    expect(core.openRequests, 0);
  });

  test('its client leaves: it is read as one whose client has left', () async {
    final kept = <ServerTransportKept>[];
    final server = await serve(
      (arrival) => kept.add(arrival.keep()),
    ) as ServerTransportCounted;
    final client = await ask(server, _get);
    await until(() => kept.isNotEmpty);
    expect(server.unanswered, 1);
    _leave(client);
    await until(() => server.unanswered == 0);

    // Another has its place by now.
    final other = await ask(server, _get);
    await until(() => kept.length == 2);
    final [left, here] = [for (final one in kept) one.read()];
    expect((server.hasLeft(left), server.hasLeft(here)), (true, false));
    await left.respond(_answer('to who left'));
    await here.respond(_answer('to who is here'));
    expect(await heard(other, end: 'here'), endsWith('\r\n\r\nto who is here'));
    await server.close().timeout(_soon);
    expect(core.openRequests, 0);
  });

  test('its client leaves once it is read', () async {
    ServerTransportKept? kept;
    final server = await serve(
      (arrival) => kept = arrival.keep(),
    ) as ServerTransportCounted;
    final client = await ask(server, _get);
    await until(() => kept != null);
    final exchange = kept!.read();
    expect((server.unanswered, server.hasLeft(exchange)), (1, false));
    _leave(client);
    await until(() => server.hasLeft(exchange));
    exchange.abort();
    await server.close().timeout(_soon);
    expect(core.openRequests, 0);
  });

  test('a server that closes waits for it', () async {
    ServerTransportKept? kept;
    final server = await serve((arrival) => kept = arrival.keep());
    final client = await ask(server, _get);
    await until(() => kept != null);
    var isClosed = false;
    final closing = server.close().then((_) => isClosed = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(isClosed, isFalse);
    await kept!.read().respond(_answer('hello'));
    expect(await heard(client), endsWith('\r\n\r\nhello'));
    await closing.timeout(_soon);
    expect(core.openRequests, 0);
  });

  for (final (what, end) in <(String, void Function(ServerTransportListener))>[
    ('a server that is closed by force', (server) => server.forceClose()),
    ('a core that fails', (_) => core.fail()),
  ]) {
    test('$what lets go of it', () async {
      final log = core.log;
      addTearDown(() => core.log = log);
      core.log = (_) {};
      ServerTransportKept? kept;
      final server = await serve(
        (arrival) => kept = arrival.keep(),
      ) as ServerTransportCounted;
      final client = await ask(server, _get);
      await until(() => kept != null);
      end(server);
      expect(await heard(client), '');
      final exchange = kept!.read();
      expect((server.unanswered, server.hasLeft(exchange)), (0, true));
      await exchange.respond(_answer('to nobody'));
      expect(core.openRequests, 0);
    });
  }

  for (final (moment, make)
      in <(String, void Function(ServerTransportArrival))>[
        ('before it was read', (_) {}),
        ('once it is kept', (arrival) => arrival.keep()),
        ('once it is read', (arrival) => arrival.read()),
      ]) {
    test('who throws $moment has ended its connection', () async {
      final errors = <Object>[];
      final server = await runZonedGuarded(
        () => serve((arrival) {
          make(arrival);
          throw StateError(moment);
        }),
        (error, _) => errors.add(error),
      )!;
      expect(await heard(await ask(server, _get)), '');
      expect(errors.single, isStateError);
      await server.close().timeout(_soon);
      expect(core.openRequests, 0);
    });
  }

  test('an answer given before the error stays', () async {
    final errors = <Object>[];
    final server = await runZonedGuarded(
      () => serve((arrival) {
        arrival.read()!.respond(_answer('hello')).ignore();
        throw StateError('afterwards');
      }),
      (error, _) => errors.add(error),
    )!;
    final client = await ask(server, _get);
    expect(await heard(client, end: 'hello'), endsWith('\r\n\r\nhello'));
    expect(errors.single, isStateError);
    await server.close().timeout(_soon);
    expect(core.openRequests, 0);
  });
}
