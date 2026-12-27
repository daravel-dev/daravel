import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// A handler that runs on past its timeout, or a `terminate()`, may be the
/// first to ask for the body. The server has let go of it with the answer: an
/// empty body in its place would be a lie about what the client sent, which
/// validation then refuses or a handler saves.
void main() {
  late ServerEngine engine;
  late Completer<void> answered;
  late Completer<Object?> outcome;
  late Future<Object?> Function(Request request) read;
  late Future<Object?> Function(Request request)? early;

  /// What [read] gives, or the error it throws, twice: the second read is no
  /// other than the first.
  Future<void> tell(Request request) async {
    Future<Object?> once() async {
      try {
        return await read(request);
      } on Object catch (error) {
        return error;
      }
    }

    final first = await once();
    final second = await once();
    outcome.complete(
      '$first' == '$second' ? first : 'first $first, then $second',
    );
  }

  setUp(() async {
    answered = Completer();
    outcome = Completer();
    early = null;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_NATIVE_CHUNKED_BODIES': 'true',
          'HTTP_NATIVE_INLINE_BODY': '1024',
        })
        .withLogLevel(LogLevel.emergency)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            Future<Object?> late(Request request) async {
              await early?.call(request);
              await answered.future;
              await tell(request);
              return 'late';
            }

            router
                .post('/late', late)
                .timeout(const Duration(milliseconds: 100));
            router
                .get('/late', late)
                .timeout(const Duration(milliseconds: 100));
            router.post('/ignored', (_) => 'ignored').middleware([
              _Afterwards(tell),
            ]);
            router.post(
              '/echo',
              (Request request) => Response.stream(
                request.bodyStream(),
                contentType: 'application/octet-stream',
              ),
            );
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.emergency),
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  /// Sends [head] and [body], waits for the status line of the answer and then
  /// lets the handler go on.
  Future<Object?> send(
    String requestLine, {
    String body = '',
    String type = 'application/json',
    String? length,
    int status = 503,
  }) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final line = Completer<String>();
    final text = StringBuffer();
    void end([Object? _]) {
      if (!line.isCompleted) {
        line.complete('$text');
      }
    }

    socket.listen(
      (bytes) {
        text.write(latin1.decode(bytes));
        if ('$text'.contains('\r\n\r\n')) {
          end();
        }
      },
      onError: end,
      onDone: end,
    );
    socket.write(
      '$requestLine HTTP/1.1\r\nHost: localhost\r\n'
      'Accept: application/json\r\n'
      '${length == null ? '' : 'Content-Type: $type\r\n$length\r\n'}'
      '\r\n$body',
    );
    await socket.flush();
    expect(
      await line.future.timeout(const Duration(seconds: 10)),
      startsWith('HTTP/1.1 $status '),
    );
    answered.complete();
    return outcome.future.timeout(const Duration(seconds: 10));
  }

  final isGone = isA<StateError>().having(
    (error) => error.message,
    'message',
    allOf(contains('body of POST /'), contains('was answered')),
  );

  final reads = <String, Future<Object?> Function(Request)>{
    'bytes()': (request) => request.bytes(),
    'body()': (request) => request.body(),
    'all()': (request) => request.all(),
    'input()': (request) => request.input<Object>('n'),
    'file()': (request) => request.file('photo'),
    'validate()': (request) => request.validate({'n': 'required|integer'}),
    'bodyStream()': (request) => request.bodyStream().toList(),
    'merge()': (request) => request.merge({'m': 1}),
  };

  group('a body still on its way when the request was answered:', () {
    for (final MapEntry(key: name, value: how) in reads.entries) {
      test(name, () async {
        read = how;
        expect(
          await send(
            'POST /late',
            body: '{"n":',
            length: 'Content-Length: 1000000',
          ),
          isGone,
        );
      });
    }

    test('chunked', () async {
      read = (request) => request.all();
      expect(
        await send(
          'POST /late',
          body: '5\r\n{"n":\r\n',
          length: 'Transfer-Encoding: chunked',
        ),
        isGone,
      );
    });

    test('a form with files', () async {
      read = (request) => request.all();
      expect(
        await send(
          'POST /late',
          body: '--b\r\n',
          type: 'multipart/form-data; boundary=b',
          length: 'Content-Length: 1000000',
        ),
        isGone,
      );
    });

    test('over the limit it stays a 413', () async {
      read = (request) {
        request.maxBodyBytes = 10;
        return request.bytes();
      };
      expect(
        await send(
          'POST /late',
          body: '{"n":',
          length: 'Content-Length: 1000000',
        ),
        isA<PayloadTooLargeHttpException>(),
      );
    });

    test('in terminate(), of a handler that did not read it', () async {
      read = (request) => request.all();
      expect(
        await send(
          'POST /ignored',
          body: '{"n":',
          length: 'Content-Length: 1000000',
          status: 200,
        ),
        isGone,
      );
    });
  });

  // What has come of it is not what the client sent: a handler would save
  // the half of a file, or an empty one, as the whole.
  group('a read that is waiting when the request is answered fails:', () {
    final starts = <String, Future<Object?> Function(Request)>{
      'bytes()': (request) => request.bytes(),
      'all()': (request) => request.all(),
      'bodyStream()': (request) => request.bodyStream().toList(),
    };
    for (final MapEntry(key: name, value: start) in starts.entries) {
      for (final (framing, head, body) in [
        ('a part of its length', 'Content-Length: 1000000', 'a' * 5000),
        ('nothing of its length', 'Content-Length: 1000000', ''),
        (
          'chunks without the last',
          'Transfer-Encoding: chunked',
          '1388\r\n${'a' * 5000}\r\n',
        ),
        ('no chunk', 'Transfer-Encoding: chunked', ''),
      ]) {
        test('$name, $framing', () async {
          late Future<Object?> reading;
          early = (request) async {
            reading = start(request)..ignore();
            return null;
          };
          read = (_) => reading;
          expect(
            await send(
              'POST /late',
              body: body,
              type: 'application/octet-stream',
              length: head,
            ),
            isA<ClientDisconnectedException>(),
          );
        });
      }
    }
  });

  for (final (framing, head, first, rest) in [
    ('of a length', 'Content-Length: 40000', 'x' * 20000, 'y' * 20000),
    (
      'in chunks',
      'Transfer-Encoding: chunked',
      '4e20\r\n${'x' * 20000}\r\n',
      '4e20\r\n${'y' * 20000}\r\n0\r\n\r\n',
    ),
  ]) {
    test(
      'an answer made of a body $framing as it comes has all of it',
      () async {
        final socket = await Socket.connect('127.0.0.1', engine.port!);
        addTearDown(socket.destroy);
        final answer = StringBuffer();
        final ended = Completer<void>();
        socket.listen(
          (bytes) {
            answer.write(latin1.decode(bytes));
            if ('$answer'.endsWith('0\r\n\r\n') && !ended.isCompleted) {
              ended.complete();
            }
          },
          onError: (_) {},
          onDone: () {
            if (!ended.isCompleted) {
              ended.completeError('cut off after ${answer.length} characters');
            }
          },
        );
        socket.write(
          'POST /echo HTTP/1.1\r\nHost: localhost\r\n'
          'Content-Type: application/octet-stream\r\n$head\r\n\r\n$first',
        );
        await socket.flush();
        // The handler has answered before the rest of the body comes.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        socket.write(rest);
        await socket.flush();
        await ended.future.timeout(const Duration(seconds: 10));
        expect('$answer', startsWith('HTTP/1.1 200 '));
        final body = '$answer'.substring('$answer'.indexOf('\r\n\r\n'));
        expect('x'.allMatches(body).length, 20000);
        expect('y'.allMatches(body).length, 20000);
      },
      skip: testEngine == 'io'
          ? 'dart:io reads a request to its end before the head of an answer'
          : null,
    );
  }

  // The native engine reads a body of up to HTTP_NATIVE_INLINE_BODY before it
  // hands the request over: it is there for as long as the request is, and is
  // what the client sent. Those above are longer.
  test('a small body: gone, or there because it came whole', () async {
    read = (request) => request.all();
    expect(
      await send('POST /late', body: '{"n":3}', length: 'Content-Length: 7'),
      testEngine == 'io' ? isGone : {'n': 3},
    );
  });

  test('a body read in time is still there', () async {
    early = (request) => request.bytes();
    read = (request) => request.all();
    expect(
      await send('POST /late', body: '{"n":3}', length: 'Content-Length: 7'),
      {'n': 3},
    );
  });

  test('a request without a body has none', () async {
    read = (request) async => [
      await request.bytes(),
      await request.body(),
      await request.all(),
      await request.bodyStream().expand((chunk) => chunk).toList(),
    ];
    expect('${await send('GET /late?a=1')}', '[[], null, {a: 1}, []]');
  });

  test('nor has one of no length', () async {
    read = (request) => request.all();
    expect(await send('POST /late', length: 'Content-Length: 0'), isEmpty);
  });
}

/// Reads the request after its answer.
final class _Afterwards implements TerminableMiddleware {
  const _Afterwards(this.then);

  final Future<void> Function(Request request) then;

  @override
  Future<Response> handle(Request request, Next next) => next(request);

  @override
  Future<void> terminate(Request request, Response response) => then(request);
}
