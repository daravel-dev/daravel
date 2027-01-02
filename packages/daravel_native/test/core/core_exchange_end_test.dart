// Every future and every stream of an exchange ends when the exchange does,
// whoever ends it and whatever is open then: nobody else will end them.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' hide HttpException;
import 'dart:io' as io show HttpException;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

const _soon = Duration(seconds: 2);

/// A limit that runs out within a test. The core looks at its clock four
/// times a second.
const _short = Duration(milliseconds: 200);

const _get = 'GET / HTTP/1.1\r\nHost: a\r\n\r\n';

/// Half of a body.
const _post = 'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 64\r\n\r\nhalf';

ServerTransportResponse _whole(String text) => ServerTransportResponse(
  status: 200,
  headers: Headers(),
  bytes: utf8.encode(text),
);

ServerTransportResponse _parts(Stream<List<int>> stream) =>
    ServerTransportResponse(status: 200, headers: Headers(), stream: stream);

/// What is open of an exchange when it ends.
enum _Open {
  /// Nobody listens to the body yet; somebody will, after the end.
  bodyNotRead(_post),
  bodyHalfRead(_post),

  /// Its reader has it paused, and goes on after the end.
  bodyPaused(_post),

  /// The first part of an answer is out, and its source says nothing more.
  answerHalfWritten(_get),

  /// The client takes nothing, so the source of the answer is paused.
  answerPaused(_get),

  /// Both ways at once.
  bodyAndAnswer(_post);

  const _Open(this.request);

  final String request;

  bool get hasBody => request == _post;
  bool get hasAnswer => index >= answerHalfWritten.index;
}

/// Who ends an exchange.
enum _End {
  clientGone,
  abort,
  abortTwice,
  wholeAnswer,
  handlerThrows,
  timeLimit,
  forceClose;

  /// Whether there is such an end of an exchange with [open].
  bool goesWith(_Open open) => switch (this) {
    // An answer is given once, and a handler that gave it has returned.
    wholeAnswer || handlerThrows => !open.hasAnswer,
    // The body's, and that of a client that takes nothing. An answer goes on
    // after the first, and its source may say nothing for as long as it likes.
    timeLimit => !open.hasAnswer || open == _Open.answerPaused,
    _ => true,
  };
}

/// An exchange with [open], and all of it that has to end.
final class _Case {
  _Case(this.open);

  final _Open open;
  late final ServerTransportExchange exchange;
  final Completer<void> isReady = Completer<void>();

  /// The end of the body as its reader sees it: an error, or `null`.
  final Completer<Object?> body = Completer<Object?>();
  // Never cancelled: that it ends by itself is the test.
  // ignore: cancel_subscriptions
  StreamSubscription<List<int>>? _reader;

  /// The end of [ServerTransportExchange.respond].
  Future<Object?>? answer;

  /// The end of the source of the answer.
  final Completer<void> source = Completer<void>();

  void _read({void Function()? onData}) {
    Object? failed;
    _reader = exchange.bodyStream!.listen(
      (_) => onData?.call(),
      onError: (Object error) => failed = error,
      onDone: () => body.complete(failed),
    );
  }

  void begin(ServerTransportExchange exchange) {
    this.exchange = exchange;
    final ready = [
      if (open.hasBody && open != _Open.bodyNotRead) Completer<void>(),
      if (open.hasAnswer) Completer<void>(),
    ];
    switch (open) {
      case _Open.bodyHalfRead || _Open.bodyAndAnswer:
        _read(
          onData: () {
            if (!ready.first.isCompleted) ready.first.complete();
          },
        );
      case _Open.bodyPaused:
        _read(
          onData: () {
            _reader!.pause();
            ready.first.complete();
          },
        );
      case _:
        break;
    }
    if (open.hasAnswer) {
      // Never closed, nor is the one below: the exchange ends them.
      // ignore: close_sinks
      late final StreamController<List<int>> parts;
      parts = StreamController<List<int>>(
        onListen: () =>
            parts.add(Uint8List(open == _Open.answerPaused ? 24 << 20 : 5)),
        // It begins to wait before all is out.
        onPause: open == _Open.answerPaused ? ready.last.complete : null,
        onCancel: source.complete,
      );
      if (open != _Open.answerPaused) ready.last.complete();
      answer = exchange
          .respond(_parts(parts.stream))
          .then<Object?>((_) => null, onError: (Object error) => error);
    }
    ready.map((one) => one.future).wait.then((_) => isReady.complete());
  }

  /// All that has to end after the exchange did.
  Future<void> ends() async {
    if (open == _Open.bodyNotRead) _read();
    if (open == _Open.bodyPaused) _reader!.resume();
    if (open.hasBody) {
      expect(
        await body.future.timeout(_soon, onTimeout: () => fail('the body')),
        isA<Exception>(),
      );
    }
    if (open.hasAnswer) {
      await answer!.timeout(_soon, onTimeout: () => fail('the answer'));
      await source.future.timeout(
        _soon,
        onTimeout: () => fail('the source of the answer'),
      );
    }
  }
}

/// Serves in an isolate that ends without a word once an exchange is open.
Future<void> _vanish((String, SendPort) what) async {
  final (open, told) = what;
  final one = _Case(_Open.values.byName(open));
  final server = await CoreTransport(inlineBody: 16)
      .bind(const ServeOptions(host: '127.0.0.1', port: 0), one.begin);
  told.send(server.port);
  await one.isReady.future;
  Isolate.exit();
}

/// Begins a stream by ending the exchange that it is the answer to.
Stream<List<int>> _thatEnds(
  void Function() end, {
  required void Function() onCancel,
}) {
  // ignore: close_sinks
  late final StreamController<List<int>> parts;
  return (parts = StreamController<List<int>>(
    sync: true,
    onListen: () {
      end();
      parts.add(Uint8List(64 << 10)); // Enough to wait for the client.
    },
    onCancel: onCancel,
  )).stream;
}

void main() {
  final core = testCore();
  if (core == null) {
    test('the end of an exchange', () {}, skip: 'No library of the core here.');
    return;
  }

  Future<ServerTransportListener> serve(
    void Function(ServerTransportExchange exchange) onExchange, {
    bool isImpatient = false,
  }) async {
    final server =
        await CoreTransport(
          inlineBody: 16,
          sendTimeout: isImpatient ? _short : const Duration(seconds: 60),
        ).bind(
          ServeOptions(
            host: '127.0.0.1',
            port: 0,
            requestTimeout: isImpatient ? _short : null,
          ),
          onExchange,
        );
    addTearDown(server.forceClose);
    return server;
  }

  /// A client that sent [request] and reads nothing unless asked to.
  Future<StreamIterator<Uint8List>> ask(int port, String request) async {
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    socket.done.ignore();
    socket.write(request);
    return StreamIterator(socket);
  }

  /// Everything until the connection ends.
  Future<String> rest(StreamIterator<Uint8List> client) async {
    final all = <int>[];
    try {
      while (await client.moveNext().timeout(_soon)) {
        all.addAll(client.current);
      }
    } on SocketException {
      // Cut.
    }
    return latin1.decode(all);
  }

  for (final end in _End.values) {
    group('ended by ${end.name}:', () {
      for (final open in _Open.values.where(end.goesWith)) {
        test(open.name, () async {
          final one = _Case(open);
          final thrown = Completer<Object>();
          late final ServerTransportListener server;
          await runZonedGuarded(
            () async => server = await serve((exchange) {
              one.begin(exchange);
              if (end == _End.handlerThrows) throw StateError('the handler');
            }, isImpatient: end == _End.timeLimit),
            // Of the handler only.
            (error, _) => thrown.complete(error),
          );
          final socket = await Socket.connect('127.0.0.1', server.port);
          addTearDown(socket.destroy);
          socket.done.ignore();
          socket.write(open.request);
          // One that throws has ended it before more of the body came.
          if (end != _End.handlerThrows) {
            await one.isReady.future.timeout(_soon);
          }
          switch (end) {
            case _End.clientGone:
              socket.destroy();
              if (open == _Open.bodyNotRead || open == _Open.bodyPaused) {
                await Future<void>.delayed(_short);
              }
            case _End.abort:
              one.exchange.abort();
            case _End.abortTwice:
              one.exchange
                ..abort()
                ..abort();
            case _End.wholeAnswer:
              await one.exchange.respond(_whole('early'));
            case _End.handlerThrows:
              expect(await thrown.future.timeout(_soon), isStateError);
            case _End.timeLimit:
              await Future<void>.delayed(_short);
            case _End.forceClose:
              await server.forceClose();
          }
          await one.ends();
          // The handler may still answer an exchange that ended without it,
          // and after that the server has nothing left of it.
          if (!open.hasAnswer &&
              const {
                _End.clientGone,
                _End.timeLimit,
                _End.forceClose,
              }.contains(end)) {
            await one.exchange.respond(_whole('late')).timeout(_soon);
          }
          expect(core.openRequests, 0);
          socket.destroy();
          await server.close().timeout(_soon);
        });
      }
    });
  }

  test('a client that left is told from the one that has its place in the '
      'core', () async {
    final all = <String, _Case>{};
    final next = Completer<ServerTransportExchange>();
    final server = await serve((exchange) {
      if (exchange.method == 'GET') return next.complete(exchange);
      (all[exchange.target.path] = _Case(_Open.bodyHalfRead)).begin(exchange);
    }) as ServerTransportCounted;
    Future<(Socket, _Case)> come(String path) async {
      final socket = await Socket.connect('127.0.0.1', server.port);
      addTearDown(socket.destroy);
      socket.done.ignore();
      socket.write(_post.replaceFirst('/', path));
      while (all[path] == null) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await all[path]!.isReady.future.timeout(_soon);
      return (socket, all[path]!);
    }

    Future<void> left(_Case one) async {
      while (!server.hasLeft(one.exchange)) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    // Each comes to the place that the one before has left, whose handler
    // still works.
    final gone = <_Case>[];
    for (final path in ['/1', '/2', '/3']) {
      final (socket, one) = await come(path);
      socket.destroy();
      await left(one).timeout(_soon);
      gone.add(one);
    }
    final (socket, last) = await come('/4');
    expect(core.openRequests, 4);
    expect(server.unanswered, 1);
    // In any order they are answered, which nobody hears.
    for (final one in [gone[1], gone[0], gone[2]]) {
      await one.ends();
      await one.exchange.respond(_whole('late')).timeout(_soon);
    }
    expect(core.openRequests, 1);
    expect(server.unanswered, 1);
    // The rest of the body comes to the last, and its client gets the answer.
    socket.write('${'x' * 60}GET /5 HTTP/1.1\r\nHost: a\r\n\r\n');
    expect(await last.body.future.timeout(_soon), isNull);
    await last.exchange.respond(_whole('to the last')).timeout(_soon);
    final behind = await next.future.timeout(_soon);
    expect(server.unanswered, 1);
    final client = StreamIterator(socket);
    expect(await client.moveNext().timeout(_soon), isTrue);
    expect(latin1.decode(client.current), endsWith('to the last'));
    await server.forceClose();
    expect(server.hasLeft(behind), isTrue);
    await behind.respond(_whole('late')).timeout(_soon);
    expect(core.openRequests, 0);
  });

  // All at once: a core that fails four times in a minute ends the process.
  test('ended by a core that fails: all of them', () async {
    core.log = (_) {};
    addTearDown(() => core.log = stderr.writeln);
    final all = [for (final open in _Open.values) _Case(open)];
    var next = 0;
    final server = await serve((exchange) => all[next++].begin(exchange));
    for (final one in all) {
      await ask(server.port, one.open.request);
      await one.isReady.future.timeout(_soon);
    }
    core.fail();
    await Future<void>.delayed(_short);
    for (final one in all) {
      await one.ends();
      if (!one.open.hasAnswer) await one.exchange.respond(_whole('late'));
    }
    expect(core.openRequests, 0);
  });

  group('ended with its isolate, the client sees it:', () {
    for (final open in _Open.values) {
      test(open.name, () async {
        final told = ReceivePort();
        await Isolate.spawn(_vanish, (open.name, told.sendPort));
        final client = await ask(await told.first as int, open.request);
        await rest(client);
      });
    }
  });

  group('an answer whose source ends the exchange as it is listened to is '
      'over:', () {
    for (final (name, end) in <(String, void Function(_Server))>[
      ('abort', (one) => one.exchange.abort()),
      ('forceClose', (one) => unawaited(one.server.forceClose())),
    ]) {
      test(name, () async {
        final over = Completer<void>();
        final source = Completer<void>();
        late final ServerTransportListener server;
        server = await serve((exchange) {
          exchange
              .respond(
                _parts(
                  _thatEnds(
                    () => end((exchange: exchange, server: server)),
                    onCancel: source.complete,
                  ),
                ),
              )
              .then((_) => over.complete(), onError: (_) => over.complete());
        });
        await rest(await ask(server.port, _get));
        await over.future.timeout(_soon);
        await source.future.timeout(_soon);
        expect(core.openRequests, 0);
      });
    }
  });

  test('a subscription that throws as it is cancelled holds up nothing of '
      'the exchange', () async {
    for (final end in [_End.abort, _End.forceClose]) {
      final answered = Completer<Object?>();
      final body = Completer<void>();
      late final ServerTransportExchange exchange;
      final uncaught = <Object>[];
      late final ServerTransportListener server;
      await runZonedGuarded(() async {
        server = await serve((it) {
          exchange = it;
          it.bodyStream!.listen(
            (_) {},
            onError: (Object _) {},
            onDone: body.complete,
          );
          answered.complete(
            it
                .respond(_parts(const _Stubborn()))
                .then<Object?>((_) => null, onError: (Object error) => error),
          );
        });
      }, (error, _) => uncaught.add(error));
      final client = await ask(server.port, _post);
      expect(await client.moveNext().timeout(_soon), isTrue);
      end == _End.abort ? exchange.abort() : await server.forceClose();
      await answered.future.timeout(_soon);
      await body.future.timeout(_soon);
      expect(core.openRequests, 0);
      expect(uncaught, [isUnsupportedError]);
    }
  });

  test('the last of a body that is answered at once is no body cut '
      'short', () async {
    final seen = <String>[];
    final server = await serve((exchange) {
      var length = 0;
      exchange.bodyStream!.listen(
        (bytes) {
          length += bytes.length;
          if (length == 64) exchange.respond(_whole('all')).ignore();
        },
        onError: (Object error) => seen.add('$error'),
        onDone: () => seen.add('done'),
      );
    });
    final client = await ask(server.port, '$_post${'x' * 60}');
    expect(await client.moveNext().timeout(_soon), isTrue);
    expect(latin1.decode(client.current), endsWith('all'));
    await Future<void>.delayed(Duration.zero);
    expect(seen, ['done']);
  });

  // The same as with dart:io, run on both.
  for (final native in [false, true]) {
    test('who reads a body when the answer is given hears that no more of it '
        'comes: ${native ? 'core' : 'dart:io'}', () async {
      final seen = <String>[];
      final over = Completer<void>();
      void read(Stream<List<int>> body, void Function() answer) => body.listen(
        (bytes) {
          seen.add(utf8.decode(bytes));
          answer();
        },
        onError: (Object error) =>
            seen.add(error is io.HttpException ? error.message : '$error'),
        onDone: over.complete,
      );
      final int port;
      if (native) {
        final server = await serve(
          (exchange) => read(
            exchange.bodyStream!,
            () => exchange.respond(_whole('early')).ignore(),
          ),
        );
        port = server.port;
      } else {
        final server = await HttpServer.bind('127.0.0.1', 0);
        addTearDown(() => server.close(force: true));
        server.listen(
          (request) => read(request, () {
            request.response.write('early');
            request.response.close().ignore();
          }),
        );
        port = server.port;
      }
      await ask(port, _post);
      await over.future.timeout(_soon);
      expect(seen, ['half', 'Connection closed while receiving data']);
    });
  }

  group('a body that breaks off, once an answer has begun, is called what it '
      'is:', () {
    const chunked =
        'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n'
        '4\r\nhalf\r\n';
    // The core says the same of a bad chunk and of a client that stops.
    const either = 'Malformed chunked body, or one that stopped half way';
    for (final (name, request, bad, message) in [
      (
        'one of a length that stops',
        _post,
        null,
        // As dart:io.
        'Connection closed while receiving data',
      ),
      ('one in chunks that stops', chunked, null, either),
      ('a chunk without a size', chunked, 'zz\r\n', either),
    ]) {
      test(name, () async {
        final heard = Completer<Object>();
        final answer = StreamController<List<int>>();
        final server = await serve((exchange) {
          exchange.respond(_parts(answer.stream)).ignore();
          answer.add(utf8.encode('begun'));
          exchange.bodyStream!.listen(
            (_) {},
            onError: heard.complete,
            // The answer that began goes out whole all the same.
            onDone: () => answer
              ..add(utf8.encode('ended'))
              ..close().ignore(),
          );
        });
        final socket = await Socket.connect('127.0.0.1', server.port);
        addTearDown(socket.destroy);
        final all = latin1.decodeStream(socket);
        socket.write(request);
        await socket.flush();
        // Once the request is with its handler: before that the core answers.
        await Future<void>.delayed(_short);
        bad == null ? await socket.close() : socket.write(bad);
        expect(
          await heard.future.timeout(_soon),
          isA<io.HttpException>().having((e) => e.message, 'message', message),
        );
        expect(await all.timeout(_soon), endsWith('ended\r\n0\r\n\r\n'));
      });
    }
  });

  test('a route that throws while something reads the body gets its 500, and '
      'the reader an end', () async {
    final read = Completer<Object?>();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'DARAVEL_ENGINE': 'native',
          'HTTP_NATIVE_BACKEND': 'core',
          'HTTP_NATIVE_INLINE_BODY': '16',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.post('/', (request) async {
            final begun = Completer<void>();
            read.complete(
              request
                  .bodyStream()
                  .forEach((_) => begun.isCompleted ? null : begun.complete())
                  .then<Object?>((_) => null, onError: (Object error) => error),
            );
            await begun.future;
            throw StateError('the route');
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final server = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'native',
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await server.start();
    addTearDown(() => server.stop(force: true));
    final client = await ask(server.port!, _post);
    expect(await client.moveNext().timeout(_soon), isTrue);
    expect(latin1.decode(client.current), startsWith('HTTP/1.1 500 '));
    expect(
      await read.future.timeout(_soon),
      isA<ClientDisconnectedException>(),
    );
  });
}

typedef _Server = ({
  ServerTransportExchange exchange,
  ServerTransportListener server,
});

/// A stream that says one thing, and whose subscription cannot be cancelled.
final class _Stubborn extends Stream<List<int>> {
  const _Stubborn();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    onData!(utf8.encode('begun'));
    return const _Uncancelled();
  }
}

final class _Uncancelled implements StreamSubscription<List<int>> {
  const _Uncancelled();

  @override
  Future<void> cancel() => throw UnsupportedError('cancel');

  @override
  void noSuchMethod(Invocation invocation) {}
}
