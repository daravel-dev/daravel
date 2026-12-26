// ignore_for_file: experimental_member_use
// How a client resets is a number of the system's.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' hide HttpException;
import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/native_transport.dart';
import 'package:daravel_native/src/preflight.dart';
import 'package:test/test.dart';

import 'support/backend.dart';

/// Whatever becomes of the write of an answer whose source goes on, its request
/// ends: the scope is disposed of and the server counts it no more. The future of a write lives
/// in a zone; one of another error zone than the request's would never tell
/// it of a failure.
void main() {
  final transports = <String, (ServerTransport Function(Env)?, String?)>{
    'dart:io': (null, null),
    'relic': (NativeTransport.fromEnv, nativeUnavailableReason()),
    'core': (
      CoreTransport.fromEnv,
      testCore() == null ? 'no library of the core' : null,
    ),
  };

  for (final MapEntry(key: name, value: (transport, skip))
      in transports.entries) {
    test(
      'every scope ends with its answer, however that ends: $name',
      () async {
        final opened = <String, int>{};
        final ended = <String, int>{};
        const paths = [
          '/bytes',
          '/endless',
          '/slow',
          '/short',
          '/long',
          '/fails',
          '/fails-first',
          '/listened',
          '/small',
        ];
        // The four of `/bytes` keep the event loop for a second on a machine
        // under load: no client gives up before each path was asked for.
        final everyPath = Completer<void>();
        Stream<List<int>> chunks(int count, {bool fails = false}) async* {
          for (var i = 0; i < count; i++) {
            yield List.filled(32 << 10, 120);
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          if (fails) {
            throw StateError('the source failed');
          }
        }

        Response stream(Stream<List<int>> body, [int? length]) =>
            Response.stream(body, contentType: 'x/y', contentLength: length);

        final temp = Directory.systemTemp.createTempSync('scope_end');
        addTearDown(() => temp.deleteSync(recursive: true));
        final builder = Application.configure(basePath: temp.path)
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withMiddleware(
              (m) => m.use([
                FunctionalMiddleware((request, next) {
                  final path = request.path;
                  opened.update(path, (n) => n + 1, ifAbsent: () => 1);
                  if (!everyPath.isCompleted &&
                      paths.every(opened.containsKey)) {
                    everyPath.complete();
                  }
                  Container.current.currentScope!.onDispose(
                    () => ended.update(path, (n) => n + 1, ifAbsent: () => 1),
                  );
                  return next(request);
                }),
              ]),
            )
            .withRouting(
              apiPrefix: '',
              api: (router) => router
                ..get(
                  '/bytes',
                  (_) => Response.bytes(
                    List.filled(9 << 20, 1),
                    contentType: 'x/y',
                  ),
                )
                ..get('/endless', (_) => stream(chunks(1 << 30)))
                ..get('/slow', (_) async {
                  await Future<void>.delayed(const Duration(milliseconds: 60));
                  return stream(chunks(3));
                })
                ..get('/short', (_) => stream(chunks(1), 99 << 10))
                ..get('/long', (_) => stream(chunks(4), 33 << 10))
                ..get('/fails', (_) => stream(chunks(2, fails: true)))
                ..get('/fails-first', (_) => stream(chunks(0, fails: true)))
                ..get('/listened', (_) {
                  final body = chunks(1);
                  body.listen(null);
                  return stream(body);
                })
                ..get('/small', (_) => 'ok')
                ..post('/upload', (request) async {
                  await request.bytes();
                  return 'ok';
                })
                ..post('/unread', (_) => stream(chunks(4))),
            );
        if (transport != null) {
          builder.withHttpEngine(name, transport);
        }
        final app = builder.create();
        await app.boot();
        final engine = ServerEngine(
          app,
          ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: transport == null ? ServeOptions.ioEngine : name,
          ),
          kernel: app.kernel,
          logger: Logger(handlers: const []),
        );
        await engine.start();
        expect(engine.engineName, transport == null ? 'io' : name);

        // What a client sends, and when it is gone: after so many bytes, or
        // (null) once the server has closed or had its time.
        Future<void> client(String head, int? resetAfter) async {
          final socket = await Socket.connect('127.0.0.1', engine.port!);
          final over = Completer<void>();
          void end() => over.isCompleted ? null : over.complete();
          var read = 0;
          socket.done.ignore();
          socket.listen(
            (data) {
              read += data.length;
              if (resetAfter != null && read >= resetAfter) {
                end();
              }
            },
            onError: (Object _) => end(),
            onDone: end,
          );
          socket.add(latin1.encode(head));
          if (resetAfter == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            end();
          }
          await Future.any([
            over.future,
            everyPath.future
                .timeout(const Duration(seconds: 20), onTimeout: () {})
                .then(
                  (_) =>
                      Future<void>.delayed(const Duration(milliseconds: 700)),
                ),
          ]);
          // A reset, not a close.
          socket
            ..setRawOption(
              RawSocketOption(
                1,
                13,
                Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
              ),
            )
            ..destroy();
        }

        String get(String path) => 'GET $path HTTP/1.1\r\nHost: x\r\n\r\n';
        await Future.wait([
          for (final path in paths)
            for (final reset in [null, 0, 1, 40000]) client(get(path), reset),
          // One behind the other on one connection.
          for (final path in paths)
            for (final reset in [null, 0, 1])
              client(get('/small') + get(path) + get('/slow'), reset),
          for (final path in ['/upload', '/unread'])
            for (final reset in [null, 0, 1]) ...[
              client(
                'POST $path HTTP/1.1\r\nHost: x\r\n'
                'Content-Length: 5000000\r\n\r\nabc',
                reset,
              ),
              client(
                'POST $path HTTP/1.1\r\nHost: x\r\n'
                'Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n',
                reset,
              ),
            ],
        ]);
        int sum(Map<String, int> of) => of.values.fold(0, (a, b) => a + b);
        final waited = Stopwatch()..start();
        while (waited.elapsed < const Duration(seconds: 10) &&
            (engine.inFlight > 0 || sum(opened) != sum(ended))) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        printOnFailure('$opened, ${engine.writeFailures} failed writes');
        expect(opened.keys, containsAll(paths));
        expect({
          for (final MapEntry(:key, :value) in opened.entries)
            if (ended[key] != value) key: '$value, ended ${ended[key]}',
        }, isEmpty);
        expect(engine.inFlight, 0);
        // One for each source that gives no whole answer (short, long, fails,
        // fails-first, listened), to the client that waits for its end. How
        // many more there are is the system's: how soon it tells of a reset.
        expect(engine.writeFailures, greaterThanOrEqualTo(5));
        await engine.stop();
        await app.shutdown();
      },
      skip: skip,
      timeout: const Timeout(Duration(minutes: 1)),
    );
  }

  for (final MapEntry(key: name, value: (transport, skip))
      in transports.entries) {
    // The source is cancelled as it waits, and fails only then: whose error it
    // is was once the root zone's, which ended the isolate.
    test(
      'a source that fails after its client has gone is an error of its '
      'request: $name',
      () async {
        final temp = Directory.systemTemp.createTempSync('scope_end');
        addTearDown(() => temp.deleteSync(recursive: true));
        final failed = Completer<void>();
        final isGone = Completer<void>();
        Stream<List<int>> body() async* {
          yield [65];
          await isGone.future;
          failed.complete();
          throw StateError('the query failed');
        }

        final builder = Application.configure(basePath: temp.path)
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withRouting(
              apiPrefix: '',
              api: (router) => router
                ..get(
                  '/late',
                  (_) => Response.stream(body(), contentType: 'x/y'),
                )
                ..get('/small', (_) => 'ok'),
            );
        if (transport != null) {
          builder.withHttpEngine(name, transport);
        }
        final app = builder.create();
        await app.boot();
        final engine = ServerEngine(
          app,
          ServeOptions(
            host: '127.0.0.1',
            port: 0,
            handleSignals: false,
            engine: transport == null ? ServeOptions.ioEngine : name,
          ),
          kernel: app.kernel,
          logger: Logger(handlers: const []),
        );
        await engine.start();
        final socket = await Socket.connect('127.0.0.1', engine.port!);
        socket.done.ignore();
        final begun = Completer<void>();
        socket
          ..listen(
            (_) => begun.isCompleted ? null : begun.complete(),
            onError: (Object _) {},
          )
          ..write('GET /late HTTP/1.1\r\nHost: x\r\n\r\n');
        await begun.future.timeout(const Duration(seconds: 5));
        socket
          ..setRawOption(
            RawSocketOption(
              1,
              13,
              Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
            ),
          )
          ..destroy();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        isGone.complete();
        await failed.future;
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final client = HttpClient();
        final answer = await (await client.get(
          '127.0.0.1',
          engine.port!,
          '/small',
        )).close();
        expect(await utf8.decodeStream(answer), 'ok');
        client.close(force: true);
        await engine.stop();
        await app.shutdown();
      },
      skip: skip,
      timeout: const Timeout(Duration(seconds: 30)),
    );
  }
}
