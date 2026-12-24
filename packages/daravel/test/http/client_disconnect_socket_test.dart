import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:io' show Directory, Socket;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../http/support/engine.dart';

/// What a real connection can do to a request body, over a socket: stop in
/// the middle of it (#561), or carry bytes that are not UTF-8 (#563).
/// Neither is a server error.
void main() {
  late Application app;
  late ServerEngine engine;
  late MemoryHandler log;
  late List<Object> reported;

  setUp(() async {
    reported = <Object>[];
    log = MemoryHandler();
    final logger = Logger(handlers: [log]);
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withExceptions((exceptions) {
          exceptions.report<Object>((error, stackTrace, request) {
            reported.add(error);
          });
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
              ..get('/ping', (request) => 'pong')
              ..post(
                '/login',
                (Request request) async => {
                  'fields': (await request.all()).length,
                },
              )
              ..post(
                '/form',
                (Request request) async => {
                  'name': await request.string('name'),
                },
              )
              ..post(
                '/text',
                (Request request) async => {'body': await request.body()},
              )
              ..post('/kind', (Request request) async {
                final doc = (await request.all())['doc'];
                return {
                  'doc': doc is String
                      ? 'field'
                      : (doc is UploadedFile ? doc.clientName : '$doc'),
                };
              });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    app.exceptions.logger = logger;
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: logger,
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  Future<String> raw(List<int> bytes) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    socket.add(bytes);
    await socket.flush();
    final reply = await utf8.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 5));
    socket.destroy();
    return reply;
  }

  /// Waits until [done] holds, five seconds at most.
  Future<void> until(bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done() && waited.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  test('a client that goes away in the middle of its body is a '
      'ClientDisconnectedException (499), logged at info, not an unhandled '
      'error', () async {
    if (dartIoOnly(
          'relic_native reads a body up to 1 MiB before the request reaches the route',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    socket.add(
      latin1.encode(
        'POST /login?token=SECRET HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: application/json\r\nContent-Length: 500\r\n\r\n'
        '{"email": "ana@exam',
      ),
    );
    await socket.flush();
    // Let the handler start reading, then lose the connection.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    socket.destroy();

    await until(() => reported.isNotEmpty && engine.inFlight == 0);
    expect(reported, hasLength(1));
    final error = reported.single;
    expect(error, isA<ClientDisconnectedException>());
    error as ClientDisconnectedException;
    expect(error.status, 499);
    expect(error.cause, isA<io.IOException>());
    // The guard applications use for "not my alert" matches it:
    // `error is HttpException && error.status < 500`.
    expect(error, isA<HttpException>());
    expect(error.status, lessThan(500));

    expect(
      log.records.where((record) => record.level == LogLevel.error),
      isEmpty,
      reason: 'a client that goes away is not a server error',
    );
    final told = log.records.where(
      (record) => record.message.startsWith('Client disconnected'),
    );
    expect(told, hasLength(1));
    expect(told.single.level, LogLevel.info);
    expect(
      told.single.message,
      'Client disconnected before the body of POST /login had arrived',
    );
    expect(told.single.context['cause'], contains('Connection closed'));
    // The query string stays out of the log: `dart:io` ends its text with
    // the whole URI.
    for (final record in log.records) {
      expect('${record.message} ${record.context}', isNot(contains('SECRET')));
    }
    expect(
      log.records.where((record) => record.level == LogLevel.warning),
      isEmpty,
      reason: 'nothing is written to a client that is gone',
    );
    expect(engine.writeFailures, 0);
    expect(engine.inFlight, 0);

    // The server goes on serving.
    final reply = await raw(
      latin1.encode(
        'GET /ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n',
      ),
    );
    expect(reply, startsWith('HTTP/1.1 200'));
  });

  test('a chunked body that cannot be parsed is a bad request (400), not a '
      'client that went away', () async {
    if (dartIoOnly(
          'the native engine refuses a malformed chunked body itself (400)',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    socket.add(
      latin1.encode(
        'POST /login HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: application/json\r\n'
        'Transfer-Encoding: chunked\r\n\r\n'
        'zz\r\n{"email": "ana@example.com"}\r\n',
      ),
    );
    await socket.flush();
    // `dart:io` closes the connection once the read of such a body is
    // given up: the client gets no response, or a 400, never a 500.
    final reply = await latin1.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 5));
    socket.destroy();
    await until(() => reported.isNotEmpty && engine.inFlight == 0);
    expect(reply, anyOf(isEmpty, startsWith('HTTP/1.1 400')));

    expect(reported, hasLength(1));
    expect(reported.single, isA<BadRequestHttpException>());
    expect(reported.single, isNot(isA<ClientDisconnectedException>()));
    expect(
      log.records.where((record) => record.level == LogLevel.error),
      isEmpty,
    );
    expect(
      log.records.where(
        (record) => record.message.startsWith('Client disconnected'),
      ),
      isEmpty,
    );
  });

  test('dontReport silences the line of a client that went away', () async {
    final quiet = MemoryHandler();
    final handler = ExceptionHandler()
      ..logger = Logger(handlers: [quiet])
      ..dontReport<ClientDisconnectedException>();
    final response = await handler.handle(
      const ClientDisconnectedException(),
      StackTrace.current,
      Request.fake(method: 'POST', path: '/login'),
    );
    expect(response.status, 499);
    expect(quiet.records, isEmpty);
  });

  test('the line of a client that went away holds the first line of its '
      'cause, without the URI', () async {
    final told = MemoryHandler();
    final handler = ExceptionHandler()..logger = Logger(handlers: [told]);
    await handler.handle(
      const ClientDisconnectedException(
        'Client Closed Request',
        'HttpException: Connection closed while receiving data, '
            'uri = /login?token=SECRET\nsecond line',
      ),
      StackTrace.current,
      Request.fake(method: 'POST', path: '/login'),
    );
    expect(told.records.single.level, LogLevel.info);
    expect(
      told.records.single.context['cause'],
      'HttpException: Connection closed while receiving data',
    );
  });

  test('a multipart file name that is not UTF-8 is left out, not answered '
      'with 500', () async {
    final body = latin1.encode(
      '--b\r\n'
      'Content-Disposition: form-data; name="doc"; '
      "filename*=UTF-8''%FF.txt\r\n"
      'Content-Type: text/plain\r\n\r\n'
      'hi\r\n'
      '--b--\r\n',
    );
    final reply = await raw([
      ...latin1.encode(
        'POST /login HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: multipart/form-data; boundary=b\r\n'
        'Content-Length: ${body.length}\r\nConnection: close\r\n\r\n',
      ),
      ...body,
    ]);
    expect(reply, startsWith('HTTP/1.1 200'));
    expect(reported, isEmpty);

    // The part is a field when that was its only file name, and a file
    // under its `filename` when it has one, on either side of the other.
    Future<String> kind(String disposition) async {
      final part = latin1.encode(
        '--b\r\n'
        'Content-Disposition: form-data; name="doc"; $disposition\r\n'
        'Content-Type: text/plain\r\n\r\n'
        'hi\r\n'
        '--b--\r\n',
      );
      return raw([
        ...latin1.encode(
          'POST /kind HTTP/1.1\r\nHost: localhost\r\n'
          'Content-Type: multipart/form-data; boundary=b\r\n'
          'Content-Length: ${part.length}\r\nConnection: close\r\n\r\n',
        ),
        ...part,
      ]);
    }

    expect(await kind("filename*=UTF-8''%FF.txt"), endsWith('{"doc":"field"}'));
    expect(
      await kind("filename=\"a.txt\"; filename*=UTF-8''%FF.txt"),
      endsWith('{"doc":"a.txt"}'),
    );
    expect(
      await kind("filename*=UTF-8''%FF.txt; filename=\"a.txt\""),
      endsWith('{"doc":"a.txt"}'),
    );
    expect(reported, isEmpty);
  });

  test('a whole body is read as before', () async {
    const body = '{"email": "ana@example.com", "password": "secret"}';
    final reply = await raw(
      latin1.encode(
        'POST /login HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: application/json\r\n'
        'Content-Length: ${body.length}\r\nConnection: close\r\n\r\n$body',
      ),
    );
    expect(reply, startsWith('HTTP/1.1 200'));
    expect(reply, endsWith('{"fields":2}'));
    expect(reported, isEmpty);
  });

  test('a form or text body that is not UTF-8 is read with U+FFFD, not '
      'answered with 500', () async {
    final replacement = String.fromCharCode(0xFFFD);

    final form = [...'name=a'.codeUnits, 0xFF, ...'b'.codeUnits];
    final formReply = await raw([
      ...latin1.encode(
        'POST /form HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: application/x-www-form-urlencoded\r\n'
        'Content-Length: ${form.length}\r\nConnection: close\r\n\r\n',
      ),
      ...form,
    ]);
    expect(formReply, startsWith('HTTP/1.1 200'));
    expect(formReply, endsWith('{"name":"a${replacement}b"}'));

    const text = [0x61, 0xC3, 0x28];
    final textReply = await raw([
      ...latin1.encode(
        'POST /text HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: text/plain\r\n'
        'Content-Length: ${text.length}\r\nConnection: close\r\n\r\n',
      ),
      ...text,
    ]);
    expect(textReply, startsWith('HTTP/1.1 200'));
    expect(textReply, endsWith('{"body":"a$replacement("}'));

    expect(reported, isEmpty);
    expect(
      log.records.where((record) => record.level == LogLevel.error),
      isEmpty,
    );
  });

  test('a form value sent without percent-encoding is kept', () async {
    // What `curl -d` sends for a value that is not ASCII: its UTF-8 bytes.
    final form = utf8.encode('name=café&city=K%C3%B6ln+1');
    final reply = await raw([
      ...latin1.encode(
        'POST /form HTTP/1.1\r\nHost: localhost\r\n'
        'Content-Type: application/x-www-form-urlencoded\r\n'
        'Content-Length: ${form.length}\r\nConnection: close\r\n\r\n',
      ),
      ...form,
    ]);
    expect(reply, startsWith('HTTP/1.1 200'));
    expect(reply, endsWith('{"name":"café"}'));
  });
}
