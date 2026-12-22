import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Adds [handler] to the application's logger once it is booted.
final class _SpyProvider extends ServiceProvider {
  const _SpyProvider(this.handler);

  final MemoryHandler handler;

  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// A job that waits for [_hold] and then writes a row.
final class _Slow extends Job {
  const _Slow();

  @override
  String get jobName => 'slow';

  @override
  String get displayName => 'SlowJob';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext ctx) async {
    await _hold.future;
    await DB.table('notes').insert({'body': 'job'});
  }
}

/// What the slow part of every route waits for.
late Completer<void> _hold;

/// A request past its timeout, with `HTTP_CANCEL_ON_TIMEOUT=observe` (the
/// default): the client gets its 503, the work runs on as it always did,
/// and the log and the metrics say what it was waiting on (#845).
void main() {
  late Application app;
  late MemoryHandler log;
  late HttpServer upstream;
  late List<String> ended;

  setUp(() async {
    _hold = Completer<void>();
    ended = [];
    log = MemoryHandler();
    upstream = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      await _hold.future;
      request.response.write('late');
      await request.response.close();
    });
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_timeout_')
                  .path,
            )
            .withEnv(const {
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'QUEUE_CONNECTION': 'sync',
              'LOG_CHANNEL': 'null',
            })
            .withProviders([_SpyProvider(log)])
            .withJobs([JobDefinition('slow', (_) => const _Slow())])
            .withRouting(
              apiPrefix: '',
              api: (router) {
                void slow(String path, Future<void> Function() work) => router
                    .get(path, (_) async {
                      await work();
                      ended.add(path);
                      return 'done';
                    })
                    .timeout(const Duration(milliseconds: 100));

                Future<void> insert(String body) =>
                    DB.table('notes').insert({'body': body});

                // SQLite runs one statement at a time: one from outside a
                // transaction waits for it to end.
                slow('/query', () => DB.table('notes').count());
                slow(
                  '/transaction',
                  () => DB.transaction(() async {
                    await insert('first');
                    await _hold.future;
                    await insert('second');
                  }),
                );
                router
                    .get('/long-transaction', (_) async {
                      Context.add('tenant', 'acme');
                      await DB.transaction(() => _hold.future);
                      return 'done';
                    })
                    .timeout(const Duration(seconds: 2));
                slow('/after-commit', () async {
                  await DB.transaction(() async {
                    await insert('committed');
                    await App.make<DatabaseManager>().afterCommit(() async {
                      await _hold.future;
                      ended.add('callback');
                    });
                  });
                });
                slow(
                  '/http',
                  () async => (await Http.get(
                    'http://127.0.0.1:${upstream.port}/secret?token=abc',
                  )).body,
                );
                slow(
                  '/lock',
                  () => Cache.lock('reports').block(
                    const Duration(seconds: 10),
                    () => 'held',
                    interval: const Duration(milliseconds: 5),
                  ),
                );
                slow('/job', () => Queue.push(const _Slow()));
                slow('/handler', () => _hold.future);
                slow('/fails', () async {
                  await _hold.future;
                  throw StateError('late failure');
                });
                router
                    .get(
                      '/sse',
                      (_) => Response.sse(() async* {
                        await Future<void>.delayed(
                          const Duration(milliseconds: 300),
                        );
                        yield await DB.table('notes').count();
                      }(), heartbeat: null),
                    )
                    .timeout(const Duration(milliseconds: 100));
                router
                    .get('/users/{id}', (_) => _hold.future)
                    .timeout(const Duration(milliseconds: 100));
              },
            )
            .create();
    await app.boot();
    addTearDown(app.shutdown);
    addTearDown(() {
      if (!_hold.isCompleted) {
        _hold.complete();
      }
    });
    await app.run(() async {
      await DB.statement('create table notes (body text)');
    });
  });

  Future<Response> get(String path) =>
      app.handle(Request.fake(path: path, id: 'req-1'));

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('condition not met within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  AppMetrics metrics() => app.container.make<AppMetrics>();

  double timeouts(String waitingOn) =>
      metrics().timeouts.value({'mode': 'observe', 'waiting_on': waitingOn});

  int overruns() => metrics().overrun.count(const {'mode': 'observe'});

  Iterable<LogRecord> warnings(String part) =>
      log.matching(LogLevel.warning, part);

  /// Sends [path] past its timeout and checks the report of it, then lets
  /// the work end and checks that it ran to its end and that this too is
  /// reported.
  Future<LogRecord> expectReported(
    String path,
    String waitingOn, {
    String? name,
  }) async {
    final response = await get(path);
    expect(response.status, 503);
    expect(ended, isNot(contains(path)));
    expect(timeouts(waitingOn), 1);
    expect(overruns(), 0);
    final record = warnings('timed out').single;
    expect(record.message, startsWith('GET $path timed out after 0.1s'));
    expect(record.context['request_id'], 'req-1');
    expect(record.context['waiting_on'], waitingOn);
    expect(record.context['waiting_on_name'], name);
    expect(warnings('after its timeout'), isEmpty);

    _hold.complete();
    await waitFor(() => overruns() == 1);
    expect(ended, contains(path));
    final late = warnings('after its timeout').single;
    expect(late.message, startsWith('The work of GET $path ended'));
    expect(late.context['request_id'], 'req-1');
    expect(late.context['overrun_ms'], isNonNegative);
    expect(warnings('timed out'), hasLength(1));
    return record;
  }

  test('a query', () async {
    final others = app.run(() => DB.transaction(() => _hold.future));
    // The transaction holds the connection before the request asks for it.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final record = await expectReported('/query', 'query', name: 'sqlite');
    expect(record.message, contains('waiting on query [sqlite] for 0.'));
    expect(record.message.toLowerCase(), isNot(contains('select')));
    await others;
  });

  test('a transaction between two queries, which still commits', () async {
    await expectReported('/transaction', 'transaction', name: 'sqlite');
    expect(await app.run(() => DB.table('notes').count()), 2);
  });

  test('an after-commit callback', () async {
    await expectReported('/after-commit', 'after_commit', name: 'sqlite');
    expect(ended, ['callback', '/after-commit']);
    expect(await app.run(() => DB.table('notes').count()), 1);
  });

  test('an outgoing request: its host, not its URL', () async {
    final record = await expectReported('/http', 'http', name: '127.0.0.1');
    expect(record.message, isNot(contains('secret')));
    expect('${record.context}', isNot(contains('token')));
  });

  test('a cache lock, until it has it', () async {
    final held = await app.run(() async {
      final lock = Cache.lock('reports');
      expect(await lock.acquire(), isTrue);
      return lock;
    });
    unawaited(_hold.future.then((_) => held.release()));
    await expectReported('/lock', 'lock', name: 'daravel_cache_reports');
  });

  test('a job of the sync queue, and not the query inside it', () async {
    await expectReported('/job', 'sync_job', name: 'SlowJob');
    expect(await app.run(() => DB.table('notes').count()), 1);
  });

  test('nothing of these: the handler', () async {
    final record = await expectReported('/handler', 'handler');
    expect(record.message, contains('in the handler'));
    expect(record.context, isNot(contains('waiting_on_name')));
  });

  test('late work that fails is reported as ended too', () async {
    expect((await get('/fails')).status, 503);
    _hold.complete();
    await waitFor(() => overruns() == 1);
    expect(warnings('after its timeout'), hasLength(1));
  });

  test("the route's pattern stands for the path", () async {
    expect((await get('/users/4711')).status, 503);
    expect(
      warnings('timed out').single.message,
      allOf(contains('GET /users/{id} '), isNot(contains('4711'))),
    );
  });

  test('a stream that outlives the timeout is not a request that timed '
      'out', () async {
    final response = await get('/sse');
    expect(response.status, 200);
    expect(await response.bodyText(), contains('data: 0'));
    expect(warnings('time'), isEmpty);
    expect(await metrics().render(), isNot(contains('timeouts_total{')));
  });

  test('a timeout of 2 s or more, which the sweep finds, is reported the '
      'same', () async {
    final answers = await Future.wait([
      for (var i = 0; i < 3; i++) get('/long-transaction'),
    ]);
    expect(answers.map((answer) => answer.status), everyElement(503));
    // One transaction runs, two wait for the connection to begin.
    expect(timeouts('transaction'), 3);
    expect(overruns(), 0);
    // Reported in the request's zone, whose log context it has.
    for (final record in warnings('timed out after 2.0s')) {
      expect(record.context['request_id'], 'req-1');
      expect(record.context['tenant'], 'acme');
    }
    expect(warnings('timed out after 2.0s'), hasLength(3));
    _hold.complete();
    await waitFor(() => overruns() == 3);
    expect(warnings('after its timeout'), hasLength(3));
  });

  test('nothing waits for the work: at the 503 its handler turn goes to '
      'the next in line, and its slot is free once it is written', () async {
    final engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log]),
    );
    await engine.start();
    addTearDown(engine.stop);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<int> status(String path) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}$path'),
      );
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    final first = status('/handler');
    await waitFor(() => engine.inFlight == 1);
    final next = status('/sse');
    await waitFor(() => engine.waitingRequests == 1);
    expect(await first, 503);
    expect(await next, 200);
    await waitFor(() => engine.inFlight == 0);
    expect(engine.waitingRequests, 0);
    expect(ended, isEmpty, reason: 'the work of the first still runs');
    expect(overruns(), 0);
  });

  test('a report that throws takes no answer with it', () async {
    final printed = <String>[];
    final kernel = HttpKernel(
      router: app.kernel.router,
      middleware: app.kernel.middleware,
      exceptions: app.kernel.exceptions,
      onTimeout: (_, _) => throw StateError('the metrics are gone'),
      onOverrun: (_, _) => throw StateError('the metrics are gone'),
    );
    await runZoned(
      () async {
        final answers = await Future.wait([
          for (final path in ['/handler', '/users/1', '/long-transaction'])
            app.run(() => kernel.handle(Request.fake(path: path))),
        ]);
        expect(answers.map((answer) => answer.status), everyElement(503));
        _hold.complete();
        await waitFor(() => printed.length == 6);
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    expect(printed, everyElement(contains('the metrics are gone')));
  });

  group('HTTP_CANCEL_ON_TIMEOUT', () {
    Future<void> boot(String value) async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'HTTP_CANCEL_ON_TIMEOUT': value,
          })
          .create();
      try {
        await app.boot();
      } finally {
        await app.shutdown();
      }
    }

    test('takes observe, in any case, and an empty value', () async {
      await boot('observe');
      await boot(' Observe ');
      await boot('');
    });

    test('refuses enforce at boot, as long as it cannot do it', () async {
      await expectLater(
        boot('enforce'),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('HTTP_CANCEL_ON_TIMEOUT=enforce is not available'),
          ),
        ),
      );
    });

    test('refuses a value it does not know at boot', () async {
      for (final value in ['off', 'true', 'enforced']) {
        await expectLater(
          boot(value),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains('HTTP_CANCEL_ON_TIMEOUT "$value"'),
            ),
          ),
        );
      }
    });
  });
}
