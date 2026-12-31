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
import 'package:daravel_native/src/core/core.dart' show CoreSocketEvents;
import 'package:daravel_native/src/core/stream_socket.dart';
import 'package:test/test.dart';

import '../support/backend.dart';
import '../support/without_stderr.dart';

const _soon = Duration(seconds: 2);

/// The request that a list ends while it is read.
ServerTransportExchange? _held;

/// A stream that delivers [_first] before `listen` returns, as a source may
/// that has something at hand.
final class _Eager extends Stream<List<int>> {
  _Eager(
    this._first, {
    this.more = const [],
    this.ends = false,
    this.talks = false,
  });

  final List<int> _first;
  final List<List<int>> more;

  /// Whether it ends before `listen` returns too.
  final bool ends;

  /// Whether [onError] and [onDone] go past the subscription.
  final bool talks;
  void Function(Object error, StackTrace stackTrace)? onError;
  void Function()? onDone;
  // Closed by the tests that need its end.
  // ignore: close_sinks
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
    if (talks) {
      this.onError = onError! as void Function(Object, StackTrace);
      this.onDone = onDone;
    }
    [_first, ...more].forEach(rest.add);
    if (ends) onDone?.call();
    return subscription;
  }
}

/// Bytes whose number cannot be asked for, from the [_after]th time on.
final class _Unsure extends ListBase<int> {
  _Unsure(this._after);

  int _after;

  @override
  int get length => _after-- > 0 ? 3 : throw StateError('no length');
  @override
  set length(int _) => throw UnsupportedError('');
  @override
  int operator [](int index) => 120;
  @override
  void operator []=(int index, int value) => throw UnsupportedError('');
}

/// The bytes of [text] in a list of an application's making, which does
/// something else when it is asked for the [_before]th time, whatever for.
final class _Meddler extends ListBase<int> {
  _Meddler(String text, this._before, this._act) : _bytes = utf8.encode(text);

  final Uint8List _bytes;
  final void Function() _act;
  int _before;
  bool acted = false;

  void _asked() {
    if (acted || _before-- > 0) return;
    acted = true;
    _act();
  }

  @override
  int get length {
    _asked();
    return _bytes.length;
  }

  @override
  set length(int _) => throw UnsupportedError('');
  @override
  int operator [](int index) {
    _asked();
    return _bytes[index];
  }

  @override
  void operator []=(int index, int value) => throw UnsupportedError('');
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

/// An address of an application's making, which does something as it is read.
final class _Address implements InternetAddress {
  _Address(this._read);

  final void Function() _read;

  @override
  Uint8List get rawAddress {
    _read();
    return InternetAddress.loopbackIPv4.rawAddress;
  }

  @override
  String get host => 'an address';

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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

  test('each request has the address of its own client, on a server for both '
      'kinds of address too', () async {
    final server = await CoreTransport().bind(
      const ServeOptions(host: '::', port: 0),
      (exchange) => exchange.respond(
        ServerTransportResponse(
          status: 200,
          headers: Headers(),
          bytes: utf8.encode('from ${exchange.remoteAddress}'),
        ),
      ),
    );
    addTearDown(server.forceClose);
    // Only Linux has all of 127.0.0.0/8, and a container may have no ::1.
    final other = Platform.isLinux ? '127.0.0.2' : '::1';
    Future<String> ask(String address) async {
      final socket = await Socket.connect(
        address,
        server.port,
        sourceAddress: address,
      );
      addTearDown(socket.destroy);
      socket.write('GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n');
      return latin1.decode([for (final part in await socket.toList()) ...part]);
    }

    for (final address in ['127.0.0.1', other, '127.0.0.1', other]) {
      expect(await ask(address).timeout(_soon), endsWith(address));
    }
  });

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

  test('a core that the address to listen on closes, as it is read, is not '
      'listened on', () async {
    await serve((_) {}); // Has the isolate's core, so the next is another.
    final own = NativeCore.forServer()!;
    expect(
      () => own.listen(
        _Address(own.close),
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
      ),
      throwsStateError,
    );
  });

  test('a core that closes while a name of two addresses connects ends that '
      'once, and tells its other sockets', () async {
    await serve((_) {}); // Has the isolate's core, so the next is another.
    final own = NativeCore.forServer()!;
    final peer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(peer.close);
    peer.listen((socket) => socket.listen(null, onError: (Object _) {}));
    final open = await CoreSocket.connect(own, '127.0.0.1', peer.port);
    final heard = open.drain<void>().then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    final here = InternetAddress.loopbackIPv4;
    final pending = CoreSocket.connectAny(own, [here, here], peer.port, _soon);
    final ended = expectLater(
      pending.timeout(_soon),
      throwsA(isA<SocketException>()),
    );
    expect(own.close, returnsNormally);
    await ended;
    expect(await heard.timeout(_soon), isA<SocketException>());
  });

  test('a listener that throws as its core closes keeps no other from hearing '
      'of it', () async {
    await serve((_) {});
    final own = NativeCore.forServer()!;
    final told = <int>[];
    final errors = <Object>[];
    runZonedGuarded(() {
      for (var i = 0; i < 3; i++) {
        own.connectSocket(
          InternetAddress.loopbackIPv4,
          1,
          _soon,
          CoreSocketEvents(
            opened: (error, _) {
              told.add(error);
              throw StateError('$i');
            },
            data: (_) {},
            ended: (_) {},
            written: () {},
          ),
        );
      }
      own.close();
    }, (error, _) => errors.add(error));
    expect(told, [for (var i = 0; i < 3; i++) isNot(0)]);
    expect(errors, hasLength(3));
  });

  for (final how in ['close', 'close, then forceClose', 'forceClose']) {
    test('$how of the second server of an isolate: what an upgraded '
        'connection was sent last arrives', () async {
      await serve((_) {}); // Has the isolate's core, so the next is another.
      final upgraded = Completer<Socket>();
      final server = await serve(
        (exchange) => upgraded.complete(
          (exchange as ServerTransportUpgradable).detach(const []),
        ),
      );
      final client = await Socket.connect('127.0.0.1', server.port);
      addTearDown(client.destroy);
      client.write(get);
      final socket = await upgraded.future.timeout(_soon);
      Future<void> stop() async {
        if (how != 'forceClose') await server.close();
        if (how != 'close') await server.forceClose();
      }

      // Before the connection ends, or with it.
      await stop().timeout(_soon);
      // Nobody reads this, which the system answers with a reset.
      client.add(Uint8List(500 << 10));
      await client.flush();
      socket.write('bye');
      await socket.flush();
      socket.destroy();
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        client.add(Uint8List(1 << 10));
      }
      client.done.ignore();
      expect(await latin1.decodeStream(client).timeout(_soon), 'bye');
    });
  }

  test('a core of its own ends with the last connection it upgraded', () async {
    await serve((_) {});
    final own = NativeCore.forServer()!;
    expect(own.isShared, isFalse);
    final peer = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(peer.close);
    peer.listen((client) => addTearDown(client.destroy));
    final socket = await CoreSocket.connect(own, '127.0.0.1', peer.port);
    own.closeWhenIdle();
    await Future<void>.delayed(Duration.zero);
    expect(own.isClosed, isFalse);
    await socket.close();
    await Future<void>.delayed(Duration.zero);
    expect(own.isClosed, isTrue);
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

  group('a body that was there before somebody listened, and is answered as '
      'its end is told,', () {
    final post =
        'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 32\r\n\r\n${'x' * 32}';
    final ways = <String, void Function(Stream<List<int>>, void Function())>{
      'listen': (body, then) => body.listen((_) {}, onDone: then),
      'onDone of the subscription': (body, then) =>
          body.listen((_) {}).onDone(then),
      'asFuture': (body, then) =>
          body.listen((_) {}).asFuture<void>().then((_) => then()),
      'a transformer': (body, then) => body
          .transform<List<int>>(
            StreamTransformer.fromHandlers(
              handleDone: (sink) {
                then();
                sink.close();
              },
            ),
          )
          .listen((_) {}),
      // It has all of the body, and does not wait for the end.
      'cancel': (body, then) {
        late final StreamSubscription<List<int>> reads;
        reads = body.listen((bytes) {
          expect(bytes, hasLength(32));
          unawaited(reads.cancel());
          then();
        });
      },
    };
    for (final MapEntry(key: name, value: listen) in ways.entries) {
      Future<ServerTransportListener> serveLate(
        void Function(ServerTransportExchange exchange) then,
      ) async {
        late final ServerTransportListener server;
        return server = await serve((exchange) async {
          final body = exchange.bodyStream;
          if (body == null) return exchange.respond(_whole('second')).ignore();
          // The request of another connection, which comes behind the body.
          expect(await say(server.port, getAndClose), endsWith('second'));
          listen(body, () => then(exchange));
        });
      }

      test('keeps the connection ($name)', () async {
        final server = await serveLate(
          (exchange) => exchange.respond(_whole('first')).ignore(),
        );
        final got = await say(server.port, '$post$get', until: 'second');
        expect(got, isNot(contains('connection: close')));
        expect(got, endsWith('second'));
      });

      test('lets the request be upgraded ($name)', () async {
        final server = await serveLate(
          (exchange) => (exchange as ServerTransportUpgradable)
              .detach(utf8.encode('mine'))
              .destroy(),
        );
        expect(await say(server.port, post), 'mine');
      });
    }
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

  test('an answer whose bytes cannot be counted costs nobody else '
      'anything', () async {
    final logged = <String>[];
    core.log = logged.add;
    addTearDown(() => core.log = stderr.writeln);
    // It is asked for more than once on the way.
    for (var after = 0; after < 6; after++) {
      final server = await serve((exchange) {
        try {
          exchange
              .respond(
                exchange.target.path == '/parts'
                    ? _parts(Stream.value(_Unsure(after)))
                    : _whole(_Unsure(after)),
              )
              .ignore();
        } on StateError {
          exchange.abort();
        }
      });
      await say(server.port, getAndClose);
      await say(server.port, getAndClose.replaceFirst('/', '/parts'));
    }
    expect(logged, isEmpty);
    expect(core.openRequests, 0);
  });

  // Between the begin and the end of what is said to the core, a list of the
  // application's could say something else, in the middle of it.
  group('bytes that end another request while they are read go out whole, and '
      'so does that end', () {
    final ways =
        <String, void Function(ServerTransportExchange, List<int> bytes)>{
          'a whole answer': (exchange, bytes) =>
              exchange.respond(_whole(bytes, contentLength: 5)),
          'a part of one': (exchange, bytes) =>
              exchange.respond(_parts(Stream.value(bytes))),
          'the head of an upgrade': (exchange, bytes) =>
              (exchange as ServerTransportUpgradable).detach(bytes).destroy(),
          'what an upgraded socket is sent': (exchange, bytes) {
            final socket = (exchange as ServerTransportUpgradable).detach(
              const [],
            );
            socket.add(bytes);
            socket.close().ignore();
          },
          'what a socket is sent': (exchange, bytes) {
            final head = Uint8List(0);
            final socket = CoreSocket.detached(
              core,
              // The number of the request is the transport's; this one is of
              // nobody, and the socket is told so.
              0,
              head,
              address: InternetAddress.loopbackIPv4,
              port: 1,
              remoteAddress: InternetAddress.loopbackIPv4,
              remotePort: 1,
            );
            socket
              ..listen((_) {}, onError: (Object _) {})
              ..write(bytes);
            exchange.respond(_whole('hello'));
          },
        };
    for (final MapEntry(key: name, value: answer) in ways.entries) {
      for (final closes in [false, true]) {
        test(
          '$name; ${closes ? 'a socket of a client' : 'a request'}',
          () async {
            final logged = <String>[];
            core.log = logged.add;
            addTearDown(() => core.log = stderr.writeln);
            final peer = await ServerSocket.bind('127.0.0.1', 0);
            addTearDown(peer.close);
            peer.listen(
              (client) => client.listen((_) {}, onError: (Object _) {}),
            );
            var tries = 0;
            for (var acted = true; acted; tries++) {
              final other = Completer<ServerTransportExchange>();
              final client = await CoreSocket.connect(
                core,
                '127.0.0.1',
                peer.port,
              );
              late _Meddler bytes;
              final server = await serve((exchange) {
                if (exchange.target.path == '/other') {
                  return other.complete(exchange);
                }
                bytes = _Meddler('hello', tries, () {
                  if (closes) unawaited(client.close());
                  _held!.abort();
                });
                answer(exchange, bytes);
              });
              final ended = say(server.port, get.replaceFirst('/', '/other'));
              _held = await other.future.timeout(_soon);
              final got = await say(server.port, getAndClose);
              expect(
                got.replaceFirst('5\r\nhello\r\n0\r\n\r\n', 'hello'),
                endsWith('hello'),
                reason: 'try $tries',
              );
              acted = bytes.acted;
              if (!acted) _held!.abort();
              expect(await ended, anyOf('', '<reset>'), reason: 'try $tries');
              await client.close();
              await server.forceClose();
            }
            expect(tries, greaterThan(2));
            expect(logged, isEmpty);
            expect(core.openRequests, 0);
          },
        );
      }
    }
  });

  test('a body that changes the headers while it is read: the answer is one '
      'of them, whole', () async {
    for (final handedOut in [false, true]) {
      var tries = 0;
      for (var acted = true; acted; tries++) {
        late _Meddler body;
        final server = await serve((exchange) {
          final headers = Headers({'x-mine': 'first', 'connection': 'x'});
          body = _Meddler('hello', tries, () {
            headers
              ..set('x-late', 'late')
              ..set('connection', 'close');
            if (handedOut) headers.entries.first.value[0] = 'second';
          });
          exchange.respond(
            ServerTransportResponse(
              status: 200,
              headers: headers,
              bytes: body,
              contentLength: 5,
            ),
          );
        });
        // To the end, or until nothing more comes for a while.
        final got = await say(server.port, 'GET / HTTP/1.1\r\nhost: x\r\n\r\n');
        acted = body.acted;
        final reason = '$handedOut, ask $tries: $got';
        // It closes the connection when it says so.
        expect(
          got,
          endsWith('\r\n\r\nhello${acted ? '' : '<nothing more>'}'),
          reason: reason,
        );
        expect(got, contains('\r\ncontent-length: 5\r\n'), reason: reason);
        expect(got.contains('\r\nx-late: late\r\n'), acted, reason: reason);
        expect(
          got,
          contains('\r\nconnection: ${acted ? 'close' : 'x'}\r\n'),
          reason: reason,
        );
        expect(
          got,
          contains(
            '\r\nx-mine: ${acted && handedOut ? 'second' : 'first'}\r\n',
          ),
          reason: reason,
        );
        await server.forceClose();
      }
      expect(tries, greaterThan(2));
    }
  });

  group('the socket of an upgraded connection takes a stream that delivers '
      'before listen returns', () {
    // More than it takes at once.
    final chunk = Uint8List(300 << 10)..fillRange(0, 300 << 10, 97);

    for (final (name, source, length) in [
      ('one chunk, and the end', () => _Eager(chunk, ends: true), 300 << 10),
      (
        'several, and the end',
        () => _Eager(chunk, more: [chunk, utf8.encode('zz')], ends: true),
        (600 << 10) + 2,
      ),
    ]) {
      test(name, () async {
        final ended = Completer<void>();
        final server = await serve((exchange) {
          final socket = (exchange as ServerTransportUpgradable).detach(
            const [],
          );
          socket.listen((_) {});
          ended.complete(
            socket.addStream(source()).then((_) => socket.close()),
          );
        });
        final got = await say(server.port, get);
        expect(got.replaceAll('a', ''), length > 600 << 10 ? 'zz' : '');
        expect(got.length, length);
        await ended.future.timeout(_soon);
      });
    }

    test('and one that goes on', () async {
      final source = _Eager(chunk);
      final paused = Completer<bool>();
      final server = await serve((exchange) {
        final socket = (exchange as ServerTransportUpgradable).detach(const []);
        socket.listen((_) {});
        socket.addStream(source).then((_) => socket.close()).ignore();
        paused.complete(source.rest.isPaused);
      });
      final all = say(server.port, get);
      expect(await paused.future, isTrue);
      source.rest.add(utf8.encode('zz'));
      unawaited(source.rest.close());
      expect((await all).length, (300 << 10) + 2);
    });
  });

  group('an upgraded socket goes on after a stream', () {
    /// What the client gets of what [write] does.
    Future<String> upgraded(Future<void> Function(Socket socket) write) async {
      final server = await serve((exchange) async {
        final socket = (exchange as ServerTransportUpgradable).detach(const []);
        socket.listen((_) {});
        await write(socket);
        await socket.close();
      });
      return say(server.port, get);
    }

    test('that cannot be listened to: the next one goes out', () async {
      Object? failed;
      final read = Stream.value(utf8.encode('x'))..drain<void>().ignore();
      final got = await upgraded((socket) async {
        try {
          await socket.addStream(read);
        } on StateError catch (error) {
          failed = error;
        }
        await socket.addStream(Stream.value(utf8.encode('next')));
      });
      expect(failed, isStateError);
      expect(got, 'next');
    });

    test('that speaks after its end', () async {
      final first = _Eager(utf8.encode('1'), ends: true, talks: true);
      final got = await upgraded((socket) async {
        await socket.addStream(first);
        final second = StreamController<List<int>>();
        final added = socket.addStream(second.stream);
        second.add(utf8.encode('2'));
        await Future<void>.delayed(Duration.zero);
        first.onError!(StateError('late'), StackTrace.empty);
        first.onDone!();
        second.add(utf8.encode('3'));
        await second.close();
        await added;
      });
      expect(got, '123');
    });
  });

  test('a name with an address of an interface is dart:io\'s', () async {
    // Which one a scope names, only that can say to the system.
    for (final (address, isCore) in [
      (InternetAddress('::1'), true),
      (InternetAddress('fe80::1%1'), false),
    ]) {
      final asked = <String>[];
      Object? how;
      try {
        final socket = await CoreSocket.connect(
          core,
          'db.local',
          1,
          timeout: const Duration(seconds: 1),
          lookup: (host) async {
            asked.add(host);
            return [address];
          },
          otherwise: (host, port, {timeout}) {
            how = host;
            return Future.error(const SocketException('for the test'));
          },
        );
        await socket.close();
      } on SocketException {
        // Nobody listens.
      }
      expect(asked, ['db.local']);
      expect(how, isCore ? isNull : 'db.local');
    }
  });

  group('a stream to a socket that is gone', () {
    /// A socket whose peer reads nothing.
    Future<(RawSocket, Socket)> pair() async {
      final peer = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(peer.close);
      peer.listen((client) {
        addTearDown(client.destroy);
        client.listen((_) {}, onError: (Object _) {}).pause();
      });
      final raw = await CoreSocket.connect(core, '127.0.0.1', peer.port);
      return (raw, StreamSocket(raw));
    }

    test('ends once the socket closes without an error', () async {
      final (raw, socket) = await pair();
      final ends = socket.addStream(
        Stream.fromIterable([for (var i = 0; i < 64; i++) Uint8List(1 << 20)]),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await raw.close();
      await ends.timeout(_soon);
    });

    test('is not listened to', () async {
      final (_, socket) = await pair();
      socket.destroy();
      var heard = 0;
      final late = StreamController<List<int>>(onListen: () => heard++);
      await socket.addStream(late.stream).timeout(_soon);
      expect(heard, 0);
      late.close().ignore();
    });
  });

  // The same as with dart:io, run on both.
  for (final native in [false, true]) {
    test('a request that waits behind one is not served once the server '
        'closes: ${native ? 'core' : 'dart:io'}', () async {
      final served = <String>[];
      final int port;
      if (native) {
        late final ServerTransportListener server;
        server = await serve((exchange) {
          served.add(exchange.target.path);
          exchange.respond(_whole('ok'));
          unawaited(server.close());
        });
        port = server.port;
      } else {
        final server = await HttpServer.bind('127.0.0.1', 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) {
          served.add(request.uri.path);
          request.response.write('ok');
          unawaited(request.response.close());
          unawaited(server.close());
        });
        port = server.port;
      }
      final got = await say(
        port,
        '${get.replaceFirst('/', '/1')}${get.replaceFirst('/', '/2')}',
      );
      expect(served, ['/1']);
      expect('200 OK'.allMatches(got), hasLength(1));
      expect(got, isNot(contains('<')));
    });
  }

  test('an upgraded socket fails with a chunk that is no bytes', () async {
    final failed = Completer<Object?>();
    final server = await serve((exchange) {
      final socket = (exchange as ServerTransportUpgradable).detach(const []);
      socket.listen((_) {});
      failed.complete(
        socket
            .addStream(Stream.value(<Object>['x'].cast<int>()))
            .then<Object?>((_) => null, onError: (Object error) => error)
            .whenComplete(socket.destroy),
      );
    });
    await say(server.port, get);
    expect(await failed.future.timeout(_soon), isA<TypeError>());
  });

  test('a core that fails as it listens says so to all it had', () async {
    final logged = <String>[];
    core.log = logged.add;
    addTearDown(() => core.log = stderr.writeln);
    final peer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(peer.close);
    peer.listen((socket) => socket.listen(null, onError: (Object _) {}));
    final client = await CoreSocket.connect(core, '127.0.0.1', peer.port);
    final heard = client.drain<void>().then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    final server = await serve((exchange) => exchange.respond(_whole('here')));
    expect(core.failToListen, throwsStateError);
    expect(await heard.timeout(_soon), isA<SocketException>());
    expect(logged.single, contains('connections of its clients'));
    expect(await say(server.port, getAndClose), endsWith('here'));
  });

  test(
    'a server that has to warn of another process on its port, and can '
    'neither log nor say it on stderr, serves',
    () async {
      final other = await Process.start(Platform.resolvedExecutable, [
        'test/fixtures/shared_port_server.dart',
      ]);
      addTearDown(() => other.kill(ProcessSignal.sigkill));
      final port = int.parse(
        await other.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first,
      );
      final container = Container()
        ..singleton<Logger>((_) => throw StateError('no log'));
      IOOverrides.global = WithoutStderr();
      addTearDown(() => IOOverrides.global = null);
      await container.runScoped('test', (_) async {
        final server = await CoreTransport().bind(
          ServeOptions(host: '127.0.0.1', port: port, shared: true),
          (exchange) => exchange.respond(_whole('here')),
        );
        addTearDown(server.forceClose);
        expect(core.isBeside, isTrue);
        other.kill(ProcessSignal.sigkill);
        await other.exitCode;
        expect(await say(port, getAndClose), endsWith('here'));
      });
    },
    testOn: 'linux',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  group('an answer says one thing of the connection, also when the core '
      'closes it for a stop, though the application says', () {
    for (final isChecked in [true, false]) {
      for (final (said, other) in [
        ('keep-alive', null),
        ('Keep-Alive, Upgrade', 'Upgrade'),
        ('upgrade', 'upgrade'),
        ('close', null),
        ('close, X-Private', 'X-Private'),
        ('X-Private, Keep-Alive', 'X-Private'),
      ]) {
        test('$said${isChecked ? '' : ', in a list it may change'}', () async {
          final held = Completer<ServerTransportExchange>();
          final server = await serve(held.complete);
          final got = say(server.port, get);
          final exchange = await held.future;
          final closed = server.close();
          final headers = Headers()..add('connection', said);
          if (!isChecked) headers.entries;
          await exchange.respond(
            ServerTransportResponse(
              status: 200,
              headers: headers,
              bytes: utf8.encode('here'),
              close: said.startsWith('X-Private'),
            ),
          );
          final fields = [
            for (final line in (await got).split('\r\n'))
              if (line.toLowerCase().startsWith('connection: '))
                line.substring(12),
          ];
          expect(fields, ['close', ?other]);
          await closed;
        });
      }
    }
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

    test('the server ends, and another takes its core', () async {
      final served = <String>[];
      final second = Completer<ServerTransportListener>();
      late final ServerTransportListener first;
      first = await serve((exchange) {
        served.add('first');
        unawaited(first.forceClose());
        exchange.respond(_whole('to nobody'));
        second.complete(serve((_) => served.add('second')));
      });
      await together(first.port, 5);
      await second.future;
      expect(served, ['first']);
      expect(core.openRequests, 0);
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
