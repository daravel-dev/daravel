import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import '../../support/temp_directory.dart';

/// At the start of every chunk the bodies of this application are made of:
/// a log record must never hold it.
const String bodyMarker = 'BODY-MARKER-7f3a91';

/// Counts `terminate()` per path.
final class _CountTerminate implements TerminableMiddleware {
  const _CountTerminate(this.terminated);

  final Map<String, int> terminated;

  @override
  Future<Response> handle(Request request, Next next) => next(request);

  @override
  void terminate(Request request, Response response) =>
      terminated.update(request.path, (n) => n + 1, ifAbsent: () => 1);
}

/// Sets the request's method to `x-test-method`, as an application's own
/// middleware may with [Request.overrideMethod].
final class _SetMethod implements Middleware {
  const _SetMethod();

  @override
  Future<Response> handle(Request request, Next next) {
    if (request.header('x-test-throw') != null) {
      throw StateError('thrown by a middleware');
    }
    final method = request.header('x-test-method');
    if (method != null) {
      request.overrideMethod(method);
    }
    return next(request);
  }
}

/// A log handler that fails on the line of the server's zone: it throws
/// (`throws`), leaves a future that fails behind (`later`), or does
/// neither (`off`).
final class _FailingLog implements LogHandler {
  const _FailingLog();

  static String how = 'off';

  @override
  void handle(LogRecord record) {
    if (!record.message.startsWith('Uncaught error in')) {
      return;
    }
    if (how == 'throws') {
      throw StateError('a log handler that throws');
    }
    if (how == 'later') {
      unawaited(
        Future<void>.delayed(
          Duration.zero,
          () => throw StateError('a log handler that fails later'),
        ),
      );
    }
  }

  @override
  Future<void> close() async {}
}

/// A stream that cannot be listened to.
final class _ThrowsOnListen extends Stream<List<int>> {
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => throw StateError('thrown when listened to');
}

/// An application on a real socket that answers with every kind of
/// response body, whole ones and ones that cannot be written whole (a
/// stream shorter or longer than its declared length, a source that
/// fails, a length declared for no content), and tells what the server did
/// with each at `GET /__stats`.
///
/// It serves in whatever zone [start] is called in: a test's, or the one of
/// a process of its own (write_outcome_server.dart).
final class WriteOutcomeApp {
  WriteOutcomeApp._(
    this.app,
    this.engine,
    this.logs,
    this._upstream,
    this._temp,
  );

  /// The size of `/big`: far more than the kernel holds for a client that
  /// stopped reading (under 3 MiB with the small receive buffer `exchange`
  /// asks for; Linux grows the buffer of a client that asks for none to
  /// more than 8 MiB).
  static const int large = 64 << 20;

  /// The body of `/big`, made once per isolate.
  static final Uint8List big = marked(large);

  /// The application.
  final Application app;

  /// Its server, on a port of the system's choosing.
  final ServerEngine engine;

  /// What the server and the application logged.
  final MemoryHandler logs;

  final ServerSocket _upstream;
  final Directory _temp;

  /// Connections the upstream accepted, in this isolate.
  static int _upstreamConnections = 0;
  static int _files = 0;
  static final List<Socket> _upstreamSockets = <Socket>[];

  /// The server's port.
  late final int port = engine.port!;

  /// [size] bytes that start with [bodyMarker].
  static Uint8List marked(int size) {
    final bytes = Uint8List(size)..fillRange(0, size, 0x78);
    bytes.setRange(0, bodyMarker.length, ascii.encode(bodyMarker));
    return bytes;
  }

  /// The sources of [source] whose `finally` ran.
  static final Set<String> _sourcesEnded = <String>{};

  /// A stream that is not sent, of each [kind] a response may hold: one
  /// that throws when listened to (`throws-on-listen`) or when cancelled
  /// (`throws-on-cancel`), whose cancelling fails (`fails-on-cancel`) or
  /// never completes (`cancel-never`), one read already (`listened`), a
  /// generator without end (`endless`, or any other name) and one of two
  /// chunks (`finally`); a generator's `finally` puts its name in
  /// [_sourcesEnded].
  static Stream<List<int>> source(String kind) {
    switch (kind) {
      case 'throws-on-listen':
        return _ThrowsOnListen();
      case 'throws-on-cancel':
        return StreamController<List<int>>(
          onCancel: () => throw StateError('thrown while cancelled'),
        ).stream;
      case 'fails-on-cancel':
        return StreamController<List<int>>(
          onCancel: () => Future<void>.error(StateError('cancelling failed')),
        ).stream;
      case 'cancel-never':
        return StreamController<List<int>>(
          onCancel: () => Completer<void>().future,
        ).stream;
      case 'listened':
        final stream = StreamController<List<int>>().stream;
        // Never cancelled: it is the reader the response does not get to be.
        // ignore: cancel_subscriptions
        stream.listen(null);
        return stream;
      default:
        return _generated(kind);
    }
  }

  static Stream<List<int>> _generated(String kind) async* {
    final chunk = marked(1024);
    try {
      if (kind == 'finally') {
        yield chunk;
        yield chunk;
      } else {
        while (true) {
          yield chunk;
          // A turn of the event loop between two chunks: a reader that
          // never stops still lets timers run.
          await Future<void>.delayed(Duration.zero);
        }
      }
    } finally {
      _sourcesEnded.add(kind);
    }
  }

  /// [count] chunks of [size] bytes; with [failWith] the stream then
  /// fails.
  static Stream<List<int>> chunks(
    int count,
    int size, {
    Object? failWith,
  }) async* {
    final chunk = marked(size);
    for (var i = 0; i < count; i++) {
      yield chunk;
    }
    if (failWith != null) {
      throw failWith;
    }
  }

  /// Chunks of [size] bytes without end, a turn of the event loop between
  /// two: a response that streams it is still being written when its client
  /// goes, whatever the kernel holds; only cancelling ends it.
  static Stream<List<int>> unending(int size) async* {
    final chunk = marked(size);
    while (true) {
      yield chunk;
      await Future<void>.delayed(Duration.zero);
    }
  }

  static Response _stream(
    Stream<List<int>> stream, {
    int? length,
    int status = 200,
  }) => Response.stream(
    stream,
    contentType: 'application/octet-stream',
    contentLength: length,
    status: status,
  );

  /// Boots the application and starts its server in the current zone.
  /// Without [proxied], a request no route matches is answered by the
  /// application itself, not by the upstream.
  static Future<WriteOutcomeApp> start({bool proxied = true}) async {
    final temp = await Directory.systemTemp.createTemp('daravel_write_');
    final file = File('${temp.path}${Platform.pathSeparator}report.bin');
    await file.writeAsBytes(marked(64 << 10), flush: true);
    final shrinking = File('${temp.path}${Platform.pathSeparator}shrinks.bin');
    final terminated = <String, int>{};
    final logs = MemoryHandler();
    final upstream = await _startUpstream();
    late final ServerEngine engine;
    late final Application app;

    final builder = Application.configure(basePath: temp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
        })
        .withMiddleware(
          (m) => m.use(<Middleware>[
            _CountTerminate(terminated),
            const _SetMethod(),
          ]),
        );
    if (proxied) {
      builder.withUpstream(url: 'http://127.0.0.1:${upstream.port}');
    }
    final built = builder
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/ok', (_) => 'ok')
            // Whole responses, one of each kind of body.
            ..get(
              '/bytes',
              (_) => Response.bytes(
                marked(2048),
                contentType: 'application/octet-stream',
              ),
            )
            ..get('/stream', (_) => _stream(chunks(4, 1024), length: 4096))
            ..get('/stream-chunked', (_) => _stream(chunks(4, 1024)))
            ..get('/file', (request) => Response.download(file))
            ..get('/empty', (_) => Response())
            ..get('/no-content', (_) => Response(status: 204))
            ..get('/not-modified', (_) => Response(status: 304))
            ..get('/big', (_) => Response.bytes(big, contentType: 'x/y'))
            ..get('/big-stream', (_) => _stream(unending(64 << 10)))
            ..post('/ignore', (_) => 'ignored')
            ..ws('/ws', (socket, _) => socket.add('hello'))
            // Responses that cannot be written whole.
            ..get('/short', (_) => _stream(chunks(1, 1024), length: 4096))
            ..post('/short', (_) => _stream(chunks(1, 1024), length: 4096))
            ..get('/long', (_) => _stream(chunks(4, 1024), length: 1024))
            ..get('/long-in-one', (_) => _stream(chunks(1, 4096), length: 1024))
            ..get(
              '/source-fails',
              (_) => _stream(
                chunks(
                  1,
                  1024,
                  failWith: StateError('the source failed ${'-' * 400}'),
                ),
                length: 4096,
              ),
            )
            ..get(
              '/source-fails-first',
              (_) => _stream(
                chunks(0, 1024, failWith: const FormatException('no row')),
                length: 4096,
              ),
            )
            ..get(
              '/source-fails-chunked',
              (_) => _stream(chunks(2, 1024, failWith: StateError('half way'))),
            )
            // dart:io takes no control character in a header value.
            ..get(
              '/length-without-content',
              (_) => Response(contentLengthOverride: 5),
            )
            ..get(
              '/no-body-status-with-length',
              (request) => _stream(
                const Stream<List<int>>.empty(),
                length: 5,
                status: int.parse(request.query['status'] ?? '304'),
              ),
            )
            ..get(
              '/negative-length-stream',
              (_) => _stream(chunks(2, 1024), length: -5),
            )
            ..get(
              '/negative-length-empty',
              (_) => Response(contentLengthOverride: -5),
            )
            // A middleware that answers without the body it was given.
            ..get(
              '/stream-emptied',
              (_) => _stream(chunks(2, 1024)).withoutBody(),
            )
            // A file replaced by a smaller one between the moment its
            // length was read and the moment its bytes are.
            // A status without a body that holds a source of each kind.
            ..get(
              '/no-content-source',
              (request) => _stream(
                source(request.query['kind']!),
                length: 4096,
                status: 204,
              ),
            )
            // A stream without end, and a file to delete once sent.
            ..get('/endless', (_) => _stream(source('endless-200')))
            ..get(
              '/negative-length',
              (_) => Response(contentLengthOverride: -1),
            )
            ..get('/file-once', (request) async {
              final once = File(
                '${temp.path}${Platform.pathSeparator}once_${_files++}.bin',
              );
              await once.writeAsBytes(marked(8192), flush: true);
              return Response.download(once, deleteFileAfterSend: true);
            })
            // A 204 that holds a file to delete once it was sent.
            ..get('/no-content-file', (request) async {
              final once = File(
                '${temp.path}${Platform.pathSeparator}once_${_files++}.bin',
              );
              await once.writeAsBytes(marked(8192), flush: true);
              final response = await Response.download(
                once,
                deleteFileAfterSend: true,
              );
              return response.withStatus(204);
            })
            ..get('/file-shrinks', (request) async {
              await shrinking.writeAsBytes(marked(8192), flush: true);
              final response = await Response.download(shrinking);
              await shrinking.writeAsBytes(marked(1024), flush: true);
              return response;
            })
            // What the server did so far (this request not counted).
            ..get(
              '/__stats',
              (_) => <String, Object?>{
                'inFlight': engine.inFlight - 1,
                'writeFailures': engine.writeFailures,
                'uncaughtErrors': engine.uncaughtErrors,
                'terminated': terminated,
                // Files of `/no-content-file` that still exist.
                'pendingFiles': temp
                    .listSync()
                    .where((entry) => entry.path.contains('once_'))
                    .length,
                'upstreamConnections': _upstreamConnections,
                'sourcesEnded': _sourcesEnded.toList(),
                'metric':
                    RegExp(r'http_response_write_failures_total\{[^}]*\} (\d+)')
                        .firstMatch(
                          app.container.make<AppMetrics>().registry.render(),
                        )?[1],
                'logs': [
                  for (final record in logs.records)
                    [record.level.name, record.message],
                ],
              },
            )
            // Hands the server's own zone errors nothing catches: `count`
            // of them, of a `kind`.
            ..get('/__inject', (request) {
              final count = int.parse(request.query['count'] ?? '1');
              final Object error = switch (request.query['kind']) {
                'stack-overflow' => const StackOverflowError(),
                'out-of-memory' => const OutOfMemoryError(),
                _ => StateError(
                  'Content size exceeds what was declared. '
                  '[$bodyMarker], uri = /a?token=1',
                ),
              };
              engine.zone.run(() {
                for (var i = 0; i < count; i++) {
                  Future<void>.error(error);
                }
              });
              return 'handed';
            })
            // How the log of the server's zone fails from now on.
            ..get('/__log', (request) {
              _FailingLog.how = request.query['how']!;
              return 'set';
            })
            ..get('/__stop', (_) {
              Timer(const Duration(milliseconds: 50), engine.stop);
              return 'stopping';
            }),
        )
        .create();
    app = built;
    await app.boot();
    app.logger.addHandler(logs);
    engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        // For the clients that stop reading an answer that did not wait for the
        // body of its request.
        sendTimeout: Duration(seconds: 2),
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [logs, const _FailingLog()]),
      onWriteFailure: app.container.make<AppMetrics>().recordWriteFailure,
      prepare: (request) {
        if (request.header('x-test-prepare') != null) {
          throw StateError('thrown before the kernel');
        }
      },
    );
    // A handshake with `x-test-upgrade` fails in the application's
    // upgrade, after it declared a length for the response.
    ServerEngine.webSocketUpgradeOverride =
        (
          request, {
          compression = CompressionOptions.compressionDefault,
          maxPayloadLength,
        }) {
          if (request.headers.value('x-test-upgrade') == null) {
            return WebSocketTransformer.upgrade(
              request,
              compression: compression,
            );
          }
          request.response.contentLength = 5;
          throw StateError('the upgrade failed');
        };
    await engine.start();
    return WriteOutcomeApp._(app, engine, logs, upstream, temp);
  }

  /// The upstream of the requests no route matches: `/u304` answers `304`
  /// with a `Content-Length`, `/u-closes-early` declares 4096 bytes, sends
  /// 1024 and closes, anything else answers `upstream`.
  static Future<ServerSocket> _startUpstream() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      _upstreamConnections++;
      _upstreamSockets.add(socket);
      final head = <int>[];
      socket.listen(
        (data) {
          head.addAll(data);
          final text = latin1.decode(head);
          if (!text.contains('\r\n\r\n')) {
            return;
          }
          head.clear();
          final line = text.split('\r\n').first;
          if (line.contains('/u304')) {
            socket.write(
              'HTTP/1.1 304 Not Modified\r\nETag: "x"\r\n'
              'Content-Length: 5\r\n\r\n',
            );
          } else if (line.contains('/u-closes-early')) {
            socket
              ..write('HTTP/1.1 200 OK\r\nContent-Length: 4096\r\n\r\n')
              ..add(marked(1024));
            unawaited(
              socket.flush().then((_) => socket.destroy(), onError: (_) {}),
            );
          } else {
            socket.write(
              'HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nupstream',
            );
          }
        },
        onError: (Object _) {},
        cancelOnError: true,
      );
    });
    return server;
  }

  /// Stops the server and the application and removes the temp files.
  Future<void> stop() async {
    await engine.stop();
    ServerEngine.webSocketUpgradeOverride = null;
    await app.shutdown();
    await _upstream.close();
    // The upstream's ends of the connections the proxy kept.
    for (final socket in _upstreamSockets) {
      socket.destroy();
    }
    _upstreamSockets.clear();
    if (_temp.existsSync()) {
      await deleteTempDirectory(_temp);
    }
  }
}
