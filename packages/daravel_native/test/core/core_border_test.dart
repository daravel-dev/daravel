// What Dart hands to the core and hears of it, where an application or an
// end comes in between: throws, ends inside a callback, sizes.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' hide HttpException;
import 'dart:io' as io show HttpException;
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

const _soon = Duration(seconds: 2);

/// A stream that delivers [_first] before `listen` returns, as a source may
/// that has something at hand.
final class _Eager extends Stream<List<int>> {
  _Eager(this._first);

  final List<int> _first;
  final StreamController<List<int>> rest = StreamController(sync: true);

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final subscription = rest.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    rest.add(_first);
    return subscription;
  }
}

/// More bytes than a record can say.
final class _Huge extends ListBase<int> {
  @override
  int get length => 1 << 32;
  @override
  set length(int _) => throw UnsupportedError('');
  @override
  int operator [](int index) => throw StateError('read');
  @override
  void operator []=(int index, int value) => throw UnsupportedError('');
}

ServerTransportResponse _whole(
  Object? body, {
  int status = 200,
  int? contentLength,
}) => ServerTransportResponse(
  status: status,
  headers: Headers(),
  bytes: body is String ? utf8.encode(body) : body as List<int>?,
  contentLength: contentLength,
);

ServerTransportResponse _parts(Stream<List<int>> stream) =>
    ServerTransportResponse(status: 200, headers: Headers(), stream: stream);

void main() {
  final core = testCore();
  if (core == null) {
    test('the border', () {}, skip: 'No library of the core here.');
    return;
  }

  Future<ServerTransportListener> serve(
    void Function(ServerTransportExchange exchange) onExchange,
  ) async {
    final server = await CoreTransport(inlineBody: 16)
        .bind(const ServeOptions(host: '127.0.0.1', port: 0), onExchange);
    addTearDown(server.forceClose);
    return server;
  }

  /// What comes back for [request], until the end or [until].
  Future<String> say(int port, String request, {String? until}) async {
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    socket.write(request);
    var got = '';
    try {
      await for (final bytes in socket.timeout(_soon)) {
        got += latin1.decode(bytes);
        if (until != null && got.endsWith(until)) break;
      }
    } on SocketException {
      got += '<reset>';
    } on TimeoutException {
      got += '<nothing more>';
    }
    return got;
  }

  const get = 'GET / HTTP/1.1\r\nHost: a\r\n\r\n';
  const getAndClose = 'GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n';

  test('a core that was closed refuses what needs it', () async {
    await serve((_) {}); // Has the isolate's core, so the next is another.
    final own = NativeCore.forServer()!;
    expect(own.isShared, isFalse);
    int listen() => own.listen(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
      headBytes: 1024,
      headFields: 10,
      inlineBody: 0,
      maxConnections: 0,
      idle: _soon,
      head: _soon,
      body: _soon,
      stall: _soon,
    );
    expect(listen(), isPositive);
    own.close();
    final closed = throwsA(
      isA<StateError>().having(
        (error) => error.message,
        'message',
        'The native core is closed',
      ),
    );
    expect(listen, closed);
    expect(own.connections, 0);
    await expectLater(
      CoreSocket.connect(own, '127.0.0.1', 1).timeout(_soon),
      closed,
    );
  });

  test('a stream that delivers much before listen returns waits for the '
      'client', () async {
    final source = _Eager(Uint8List(64 << 10));
    final paused = Completer<bool>();
    final server = await serve((exchange) {
      exchange.respond(_parts(source)).ignore();
      paused.complete(source.rest.isPaused);
    });
    final all = say(server.port, getAndClose);
    expect(await paused.future, isTrue);
    // And goes on when the client has it.
    source.rest.add(utf8.encode('the rest'));
    unawaited(source.rest.close());
    expect(await all, endsWith('the rest\r\n0\r\n\r\n'));
  });

  group('a body that ends inside the listener', () {
    void whenWhole(ServerTransportExchange exchange, void Function() then) {
      var length = 0;
      exchange.bodyStream!.listen((bytes) {
        length += bytes.length;
        if (length == 32) then();
      });
    }

    final post =
        'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 32\r\n\r\n${'x' * 32}';

    test('keeps the connection', () async {
      final server = await serve(
        (exchange) => exchange.bodyStream == null
            ? exchange.respond(_whole('second'))
            : whenWhole(exchange, () => exchange.respond(_whole('first'))),
      );
      final got = await say(server.port, '$post$get', until: 'second');
      expect(got, isNot(contains('connection: close')));
      expect(got, endsWith('second'));
    });

    test('lets the request be upgraded', () async {
      final server = await serve(
        (exchange) => whenWhole(
          exchange,
          () => (exchange as ServerTransportUpgradable)
              .detach(utf8.encode('mine'))
              .destroy(),
        ),
      );
      expect(await say(server.port, post), 'mine');
    });
  });

  group('an answer that cannot be sent', () {
    for (final (name, response, error) in [
      (
        'its bytes are none',
        () => _whole(<Object>[1, 'x'].cast<int>()),
        isA<TypeError>(),
      ),
      (
        'its status is none',
        () => _whole('x', status: 1000),
        isA<ArgumentError>(),
      ),
      ('it is too long', () => _whole(_Huge()), isA<RangeError>()),
    ]) {
      test('leaves the exchange to another one: $name', () async {
        final server = await serve((exchange) {
          expect(() => exchange.respond(response()), throwsA(error));
          exchange.respond(_whole('sorry', status: 500));
        });
        final got = await say(server.port, getAndClose);
        expect(got, startsWith('HTTP/1.1 500 '));
        expect(got, endsWith('\r\n\r\nsorry'));
        expect(core.openRequests, 0);
      });
    }

    test('ends the connection when it lacks the bytes it declares', () async {
      final failed = Completer<Object?>();
      final server = await serve(
        (exchange) => failed.complete(
          Future.sync(() => exchange.respond(_whole(null, contentLength: 5)))
              .then<Object?>((_) => null, onError: (Object error) => error),
        ),
      );
      expect(await say(server.port, get), isNot(endsWith('<nothing more>')));
      expect(await failed.future, isA<io.HttpException>());
      expect(core.openRequests, 0);
    });

    test('ends the connection when a part of it is no bytes', () async {
      final failed = Completer<Object?>();
      final server = await serve(
        (exchange) => failed.complete(
          exchange
              .respond(
                _parts(
                  Stream.fromIterable([
                    utf8.encode('good'),
                    <Object>['x'].cast<int>(),
                  ]),
                ),
              )
              .then<Object?>((_) => null, onError: (Object error) => error),
        ),
      );
      expect(await say(server.port, get), isNot(endsWith('<nothing more>')));
      expect(await failed.future.timeout(_soon), isA<TypeError>());
      expect(core.openRequests, 0);
    });
  });

  group('requests that came with the one that ends it all are not served', () {
    /// [clients] requests in one batch.
    Future<void> together(int port, int clients) async {
      final sockets = [
        for (var i = 0; i < clients; i++)
          await RawSocket.connect('127.0.0.1', port),
      ];
      for (final socket in sockets) {
        addTearDown(socket.close);
        socket.listen((_) {}, onError: (Object _) {});
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      for (final socket in sockets) {
        socket.write(latin1.encode(get));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    test('the server ends', () async {
      await serve((_) {}); // Has the isolate's core.
      var served = 0;
      late final ServerTransportListener server;
      server = await serve((_) {
        served++;
        unawaited(server.forceClose());
      });
      await together(server.port, 5);
      expect(served, 1);
    });

    test('the core fails', () async {
      core.log = (_) {};
      addTearDown(() => core.log = stderr.writeln);
      final peer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(peer.close);
      peer.listen((socket) => socket.listen(null, onError: (Object _) {}));
      final client = await CoreSocket.connect(core, '127.0.0.1', peer.port);
      client.listen((_) {}, onError: (Object _) {});
      var served = 0;
      final server = await serve((exchange) {
        if (served++ == 0) {
          core.fail();
          unawaited(client.close()); // Says so at once.
        }
        exchange.respond(_whole('late'));
      });
      await together(server.port, 5);
      expect(served, 1);
      expect(await say(server.port, getAndClose), endsWith('late'));
      expect(core.openRequests, 0);
    });
  });

  test('a time to connect that no record can say is the longest', () async {
    // Nobody accepts, so a connect past the backlog waits.
    final peer = await RawServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      backlog: 1,
    );
    final tasks = [
      for (var i = 0; i < 5; i++)
        await RawSocket.startConnect('127.0.0.1', peer.port),
    ];
    for (final task in tasks) {
      task.socket.ignore();
      addTearDown(task.cancel);
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    Object? ended;
    final connect = CoreSocket.connect(
      core,
      '127.0.0.1',
      peer.port,
      timeout: const Duration(milliseconds: (1 << 32) + 100),
    ).then<Object>((_) => 'connected', onError: (Object e) => e);
    unawaited(connect.then((end) => ended = end));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(ended, isNull);
    await peer.close();
    await connect;
  });
}
