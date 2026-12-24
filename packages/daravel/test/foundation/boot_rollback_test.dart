// What a boot started is released when a later step of it fails, in the
// reverse order, and a shutdown goes on past what fails in it (#995).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// What happened, in order.
final List<String> trace = [];

/// Any provider: what it does is given.
final class _Provider extends ServiceProvider {
  _Provider(this.name, {this.onRegister, this.onBoot, this.onShutdown});

  final String name;
  final FutureOr<void> Function(Container c)? onRegister;
  final FutureOr<void> Function(Container c)? onBoot;
  final FutureOr<void> Function(Container c)? onShutdown;

  @override
  FutureOr<void> register(Container container) => onRegister?.call(container);

  @override
  FutureOr<void> boot(Container container) => onBoot?.call(container);

  @override
  FutureOr<void> shutdown(Container container) {
    trace.add('$name shut down');
    return onShutdown?.call(container);
  }
}

/// A connection that says when it opens and closes.
final class _Driver implements DatabaseDriver {
  bool _open = false;

  @override
  String get name => 'fake';

  @override
  bool get isConnected => _open;

  /// While set, a connection waits for it to open.
  static Completer<void>? gate;

  /// While set, a connection waits for it to close.
  static Completer<void>? closing;

  @override
  Future<void> connect() async {
    await gate?.future;
    _open = true;
  }

  @override
  Future<void> close() async {
    await closing?.future;
    _open = false;
    trace.add('driver closed');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Says when it closes, and fails to send afterwards.
final class _Transport implements MailTransport {
  bool _closed = false;

  @override
  Future<void> send(MailMessage message, String mime) async {
    if (_closed) {
      throw StateError('the transport is closed');
    }
    trace.add('mail sent');
  }

  @override
  Future<void> close() async {
    _closed = true;
    trace.add('transport closed');
  }
}

/// An error that cannot say what it is.
final class _Mute implements Exception {
  @override
  String toString() => throw StateError('mute');
}

/// Takes the log, and says when it closes.
final class _Log implements LogHandler {
  final MemoryHandler memory = MemoryHandler();

  /// The errors logged.
  List<String> get errors => [
    for (final record in memory.matching(LogLevel.error))
      '${record.message}: ${record.error}',
  ];

  @override
  void handle(LogRecord record) => memory.handle(record);

  @override
  Future<void> close() async => trace.add('log closed');
}

/// A stderr that writes to a file.
final class _Stderr implements Stdout {
  _Stderr(this._sink);

  final IOSink _sink;

  @override
  void writeln([Object? object = '']) => _sink.writeln(object);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Does something when the log closes.
final class _OnClose implements LogHandler {
  _OnClose(this.then);

  final FutureOr<void> Function() then;

  @override
  void handle(LogRecord record) {}

  @override
  Future<void> close() async => then();
}

typedef Hook = Future<void> Function(Container c);

void main() {
  late _Log log;
  setUp(() {
    trace.clear();
    log = _Log();
  });

  ApplicationBuilder build(
    List<ServiceProvider> providers, {
    Map<String, String> env = const {},
  }) => Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({
        'APP_ENV': 'testing',
        'DB_CONNECTION': 'fake',
        'DB_DATABASE': 'x',
        'LOG_CHANNEL': 'null',
        'MAIL_MAILER': 'test',
        ...env,
      })
      .withDatabaseConnection(
        'fake',
        (_) => const ConnectionConfig(driver: 'fake', database: 'x'),
      )
      .withDatabaseDriver('fake', (_, _) => _Driver())
      .withMailTransport('test', (_) => _Transport())
      .withProviders([
        _Provider('log', onRegister: (c) => c.make<Logger>().addHandler(log)),
        ...providers,
      ]);

  /// Opens the driver, as a provider that reads the database at boot.
  _Provider database() => _Provider(
    'A',
    onBoot: (c) => c.make<DatabaseManager>().connection('fake'),
  );

  _Provider fails([String name = 'C']) =>
      _Provider(name, onBoot: (_) => throw StateError('$name does not boot'));

  Matcher failsAs(String message) =>
      throwsA(isA<StateError>().having((e) => e.message, 'message', message));

  group('a provider that fails to boot', () {
    test('the ones before it are released, the last first, and its error is '
        'the one the caller sees', () async {
      Timer? timer;
      final app = build([
        database(),
        _Provider(
          'B',
          onBoot: (_) =>
              timer = Timer.periodic(const Duration(seconds: 1), (_) {}),
          onShutdown: (_) {
            timer?.cancel();
            // What B used is still open.
            expect(trace, isNot(contains('driver closed')));
          },
        ),
        fails(),
        _Provider('D'),
      ]).create();

      await expectLater(app.boot(), failsAs('C does not boot'));

      // Neither C, which did not finish its boot, nor D, which never
      // started it.
      expect(trace, [
        'B shut down',
        'A shut down',
        'log shut down',
        'driver closed',
        'log closed',
      ]);
      expect(timer!.isActive, isFalse);
      expect(app.booted, isFalse);
      expect(Container.rootOrNull, isNot(same(app.container)));
    });

    test('a shutdown afterwards does nothing again, nor does a second '
        'boot', () async {
      var hooks = 0;
      final app = build([database(), fails()])
          .withShutdown((_) async => hooks++)
          .create();
      await expectLater(app.boot(), failsAs('C does not boot'));
      final after = [...trace];
      await expectLater(app.boot(), failsAs('C does not boot'));
      await app.shutdown();
      expect(hooks, 1);
      // But for the log, written out once more: the caller logs why the
      // application did not boot.
      expect(trace, [...after, 'log closed']);
    });

    test('a shutdown that comes during the release waits for it', () async {
      final release = Completer<void>();
      final releasing = Completer<void>();
      final app = build([
        _Provider(
          'A',
          onShutdown: (_) {
            releasing.complete();
            return release.future;
          },
        ),
        fails(),
      ]).create();
      final boot = expectLater(app.boot(), failsAs('C does not boot'));
      await releasing.future;
      var down = false;
      final shutdown = app.shutdown().then((_) => down = true);
      await pumpEventQueue();
      expect(down, isFalse);
      release.complete();
      await shutdown;
      await boot;
      expect(trace.where((entry) => entry == 'A shut down'), hasLength(1));
    });

    test('a failure of the release is logged, hides nothing and stops '
        'nothing', () async {
      final app = build([
        database(),
        _Provider('B', onShutdown: (_) => throw StateError('B holds on')),
        fails(),
      ]).withShutdown((_) => throw StateError('so does the hook')).create();
      await expectLater(app.boot(), failsAs('C does not boot'));
      expect(trace, containsAllInOrder(['A shut down', 'driver closed']));
      expect(log.errors, [
        contains('B holds on'),
        contains('so does the hook'),
      ]);
    });

    test('a release that hangs is left behind, and the rest is '
        'released', () async {
      final app = build([
        database(),
        _Provider('B', onShutdown: (_) => Completer<void>().future),
        fails(),
      ]).create()..failedStartTimeout = const Duration(milliseconds: 600);
      await expectLater(
        app.boot().timeout(const Duration(seconds: 20)),
        failsAs('C does not boot'),
      );
      expect(trace, containsAllInOrder(['A shut down', 'driver closed']));
      expect(log.errors.single, contains('releasing _Provider failed'));
    });
  });

  test('a step of the boot after the providers fails: all are '
      'released', () async {
    final app = build([database(), _Provider('B')])
        .withRouting(api: (_) => throw StateError('the routes do not register'))
        .create();
    await expectLater(app.boot(), failsAs('the routes do not register'));
    expect(trace.take(2), ['B shut down', 'A shut down']);
    expect(trace, contains('driver closed'));
  });

  test('a provider that fails to register: none booted, none is shut down, '
      'and the hooks run', () async {
    final app = build([
      _Provider('A'),
      _Provider('B', onRegister: (_) => throw StateError('no binding')),
    ]).withShutdown((_) async => trace.add('hook')).create();
    await expectLater(app.boot(), failsAs('no binding'));
    expect(trace, ['hook', 'log closed']);
  });

  test('a boot that fails before it can log', () async {
    final app = build(
      const [],
      env: {'APP_ISOLATES': 'auto:0'},
    ).withShutdown((_) async => trace.add('hook')).create();
    await expectLater(app.boot(), throwsA(isA<EnvException>()));
    expect(trace, ['hook']);
    await app.shutdown();
    expect(trace, ['hook']);
  });

  test('the facades of a release resolve the application that failed, not '
      'another one', () async {
    final other = build(const [], env: {'APP_NAME': 'other'}).create();
    await other.boot();
    addTearDown(other.shutdown);
    trace.clear();
    void name(Object? _) => trace.add(Config.section<AppConfig>().name);
    final app = build(
      [_Provider('A', onShutdown: name), fails()],
      env: {'APP_NAME': 'failed'},
    ).withShutdown((c) async => name(c)).create();
    await expectLater(app.boot(), failsAs('C does not boot'));
    expect(trace, containsAllInOrder(['A shut down', 'failed', 'failed']));
    expect(trace, isNot(contains('other')));
    expect(Container.rootOrNull, same(other.container));
  });

  group('shutdown', () {
    test('goes back from the last start to the first', () async {
      final app = build([database(), _Provider('B')])
          .withShutdown((_) async => trace.add('first hook'))
          .withShutdown((_) async => trace.add('second hook'))
          .create();
      await app.boot();
      expect(trace, isEmpty);
      await app.shutdown();
      expect(trace, [
        'B shut down',
        'A shut down',
        'log shut down',
        'second hook',
        'first hook',
        'driver closed',
        'log closed',
      ]);
    });

    test('goes on past what fails, throws the first failure and logs the '
        'others', () async {
      final app =
          build([
                database(),
                _Provider(
                  'B',
                  onShutdown: (_) => throw StateError('B holds on'),
                ),
              ])
              .withShutdown((_) async => trace.add('first hook'))
              .withShutdown((_) => throw StateError('so does the hook'))
              .create();
      await app.boot();
      await expectLater(app.shutdown(), failsAs('B holds on'));
      expect(trace, [
        'B shut down',
        'A shut down',
        'log shut down',
        'first hook',
        'driver closed',
        'log closed',
      ]);
      expect(log.errors, [contains('so does the hook')]);
      expect(Container.rootOrNull, isNot(same(app.container)));
    });

    for (final (label, wire) in [
      (
        'the hook that writes first',
        (ApplicationBuilder b, Hook writes, Hook closes) => b
            .withShutdown(writes)
            .withShutdown(closes, phase: ShutdownPhase.close),
      ),
      (
        'the client first',
        (ApplicationBuilder b, Hook writes, Hook closes) => b
            .withShutdown(closes, phase: ShutdownPhase.close)
            .withShutdown(writes),
      ),
    ]) {
      test(
        'a hook that still writes finds every client open: $label',
        () async {
          final app = wire(build([database()]), (c) async {
            await c.make<Mailer>().transport.send(
              MailMessage(
                from: MailAddress('shop@example.com'),
                to: [MailAddress('a@example.com')],
                subject: 'Bye',
                text: 'Bye',
              ),
              '',
            );
            trace.add('written');
          }, (_) async => trace.add('client closed')).create();
          await app.boot();
          await app.shutdown();
          expect(trace, [
            'A shut down',
            'log shut down',
            'mail sent',
            'written',
            'transport closed',
            'client closed',
            'driver closed',
            'log closed',
          ]);
        },
      );
    }

    test('a hook that adds a hook disturbs nothing', () async {
      final builder = build([database()]);
      final app = builder
          .withShutdown((_) async => trace.add('hook'))
          .withShutdown((_) async => builder.withShutdown((_) async {}))
          .create();
      await app.boot();
      await app.shutdown();
      expect(trace, containsAllInOrder(['hook', 'driver closed']));
    });

    const once = [
      'A shut down',
      'log shut down',
      'hook',
      'driver closed',
      'log closed',
    ];

    test('happens once: a later call gets the same result', () async {
      final app = build([database()]).withShutdown((_) async {
        trace.add('hook');
        throw StateError('no');
      }).create();
      await app.boot();
      await expectLater(app.shutdown(), failsAs('no'));
      await expectLater(app.shutdown(), failsAs('no'));
      expect(trace, once);
    });

    test('happens once: a call meanwhile waits for it', () async {
      final gate = Completer<void>();
      final app = build([_Provider('A', onShutdown: (_) => gate.future)])
          .withShutdown((_) async => trace.add('hook'))
          .create();
      await app.boot();
      final first = app.shutdown();
      await pumpEventQueue();
      var done = false;
      final second = app.shutdown().then((_) => done = true);
      await pumpEventQueue();
      expect(done, isFalse);
      expect(trace, ['A shut down']);
      gate.complete();
      await Future.wait([first, second]);
      expect(trace, [
        for (final step in once)
          if (step != 'driver closed') step,
      ]);
    });

    for (final fails in [false, true]) {
      test('a call from a provider or a hook does not wait for itself'
          '${fails ? ', after a boot that failed' : ''}', () async {
        final app =
            build([
              database(),
              _Provider(
                'B',
                onShutdown: (c) => c.make<Application>().shutdown(),
              ),
              if (fails)
                _Provider('C', onBoot: (_) => throw StateError('no boot')),
            ]).withShutdown((c) async {
              await c.make<Application>().shutdown();
              trace.add('hook');
            }).create();
        if (fails) {
          await expectLater(
            app.boot().timeout(const Duration(seconds: 5)),
            failsAs('no boot'),
          );
        } else {
          await app.boot();
          await app.shutdown().timeout(const Duration(seconds: 5));
        }
        expect(log.errors, isEmpty);
        expect(trace, ['B shut down', ...once]);
      });
    }

    test('during the boot ends it after the step that runs, and releases '
        'what booted', () async {
      final booting = Completer<void>();
      final gate = Completer<void>();
      final app = build([
        database(),
        _Provider(
          'B',
          onBoot: (_) {
            booting.complete();
            return gate.future;
          },
        ),
        _Provider('C', onBoot: (_) => trace.add('C booted')),
      ]).create();
      final boot = expectLater(
        app.boot(),
        failsAs('The application was shut down before it had booted.'),
      );
      await booting.future;
      var down = false;
      final shutdown = app.shutdown().then((_) => down = true);
      await pumpEventQueue();
      expect(down, isFalse);
      expect(trace, isEmpty);
      gate.complete();
      await Future.wait([boot, shutdown]);
      expect(trace.take(3), ['B shut down', 'A shut down', 'log shut down']);
      expect(trace, contains('driver closed'));
      expect(app.booted, isFalse);
      expect(Container.rootOrNull, isNot(same(app.container)));
    });

    test('during the boot is no failed start: it waits for a slow hook, and '
        'throws what the release could not do', () async {
      final booting = Completer<void>();
      final gate = Completer<void>();
      final app =
          build([
              _Provider(
                'A',
                onBoot: (_) {
                  booting.complete();
                  return gate.future;
                },
              ),
            ]).withShutdown((_) async {
              // Longer than a failed start waits for one step.
              await Future<void>.delayed(const Duration(milliseconds: 900));
              trace.add('hook');
              throw StateError('the hook fails');
            }).create()
            ..failedStartTimeout = const Duration(milliseconds: 50);
      final boot = expectLater(
        app.boot(),
        failsAs('The application was shut down before it had booted.'),
      );
      await booting.future;
      final shutdown = expectLater(app.shutdown(), failsAs('the hook fails'));
      gate.complete();
      await Future.wait([boot, shutdown]);
      expect(trace, containsAllInOrder(['A shut down', 'hook', 'log closed']));
    });

    test('from a callback that a provider registered in its boot waits, while '
        'a later one boots', () async {
      final signals = StreamController<void>();
      final booting = Completer<void>();
      final gate = Completer<void>();
      final stopped = Completer<void>();
      final app = build([
        _Provider(
          'A',
          onBoot: (c) {
            // As a listener of ProcessSignal.sigterm, which then calls exit.
            signals.stream.listen((_) async {
              await c.make<Application>().shutdown();
              trace.add('exit');
              stopped.complete();
            });
          },
        ),
        _Provider(
          'B',
          onBoot: (_) {
            booting.complete();
            return gate.future;
          },
        ),
      ]).create();
      final boot = expectLater(
        app.boot(),
        failsAs('The application was shut down before it had booted.'),
      );
      await booting.future;
      signals.add(null);
      await pumpEventQueue();
      expect(trace, isEmpty);
      gate.complete();
      await Future.wait([boot, stopped.future]);
      expect(trace.last, 'exit');
      expect(trace, containsAllInOrder(['B shut down', 'A shut down', 'exit']));
      await signals.close();
    });

    test('from a boot step ends the boot after it', () async {
      final app = build([
        _Provider('A', onBoot: (c) => c.make<Application>().shutdown()),
        _Provider('B', onBoot: (_) => trace.add('B booted')),
      ]).create();
      await expectLater(
        app.boot().timeout(const Duration(seconds: 5)),
        failsAs('The application was shut down before it had booted.'),
      );
      expect(trace.first, 'A shut down');
      expect(trace, isNot(contains('B booted')));
    });

    test('before the boot: there is none', () async {
      final app = build([database()]).create();
      await app.shutdown();
      await expectLater(
        app.boot(),
        failsAs('The application was shut down before it had booted.'),
      );
      expect(trace, isEmpty);
    });
  });

  group('shutdown() while the application serves', () {
    late Application app;
    late Future<void> serving;
    late int port;

    Future<void> serve({bool fails = false}) async {
      app = build([_Provider('A')])
          .withShutdown((_) async {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            trace.add('hook');
            if (fails) {
              throw StateError('the hook fails');
            }
          })
          .withRouting(
            apiPrefix: '',
            api: (router) => router.get('/stop', (_) async {
              await App.make<Application>().shutdown();
              trace.add('request goes on');
              return 'ok';
            }),
          )
          .create();
      final listening = Completer<int>();
      serving = app.serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          drainGrace: Duration.zero,
        ),
        onStarted: (engine) => listening.complete(engine.port),
      );
      port = await listening.future;
    }

    test('waits for the release, so that an exit after it loses '
        'nothing', () async {
      await serve();
      await app.shutdown();
      expect(trace, ['A shut down', 'log shut down', 'hook', 'log closed']);
      await serving;
    });

    test('throws what the release could not do, as serve() does', () async {
      await serve(fails: true);
      final served = expectLater(serving, failsAs('the hook fails'));
      await expectLater(app.shutdown(), failsAs('the hook fails'));
      await served;
    });

    test('from a request returns before it, since the release waits for the '
        'request', () async {
      await serve();
      final client = HttpClient();
      final request = await client.get('127.0.0.1', port, '/stop');
      final response = await request.close();
      expect(await response.transform(utf8.decoder).join(), 'ok');
      client.close();
      await serving;
      expect(trace.first, 'request goes on');
      expect(trace, contains('hook'));
    });
  });

  test('a connection that opens after a boot has failed is closed', () async {
    final gate = _Driver.gate = Completer<void>();
    addTearDown(() => _Driver.gate = null);
    Future<Object?>? opening;
    final app = build([
      _Provider(
        'A',
        onBoot: (c) {
          opening = c
              .make<DatabaseManager>()
              .connection('fake')
              .then<Object?>((driver) => driver, onError: (Object e) => e);
        },
      ),
      fails(),
    ]).create();
    await expectLater(app.boot(), failsAs('C does not boot'));
    expect(trace, isNot(contains('driver closed')));
    gate.complete();
    expect('${await opening}', contains('closed while it was opening'));
    expect(trace, contains('driver closed'));
    expect(app.container.make<DatabaseManager>().hasOpenConnections, isFalse);
  });

  test('a connection asked for right before closeAll is closed too', () async {
    final app = build(const []).create();
    await app.boot();
    final manager = app.container.make<DatabaseManager>();
    // In one turn: the connection has not begun to open.
    final opening = manager
        .connection('fake')
        .then<Object?>((driver) => driver, onError: (Object e) => e);
    await manager.closeAll();
    expect('${await opening}', contains('closed while it was opening'));
    expect(manager.hasOpenConnections, isFalse);
    // One asked for afterwards opens as usual.
    await manager.connection('fake');
    expect(manager.hasOpenConnections, isTrue);
    await app.shutdown();
  });

  group('once the log has closed', () {
    /// Runs [body], and gives what it wrote to stderr.
    Future<String> onStderr(Future<void> Function() body) async {
      final dir = Directory.systemTemp.createTempSync('daravel_stderr');
      addTearDown(() => deleteTempDirectory(dir));
      final file = File('${dir.path}/err');
      final sink = file.openWrite();
      await IOOverrides.runZoned(body, stderr: () => _Stderr(sink));
      await sink.close();
      return file.readAsStringSync();
    }

    /// An application whose log opens a connection when it closes.
    Application opensOne(List<ServiceProvider> providers) {
      final app = build([
        ...providers,
        _Provider(
          'handler',
          onBoot: (c) => c.make<Logger>().addHandler(
            _OnClose(() => c.make<DatabaseManager>().connection('fake')),
          ),
        ),
      ]).create();
      addTearDown(() => _Driver.closing = null);
      return app;
    }

    test('a connection that does not close has the shutdown timeout the '
        'server was given, and is no failure', () async {
      _Driver.closing = Completer<void>();
      final app = opensOne(const []);
      final err = await onStderr(() async {
        final started = Completer<void>();
        final served = app.serve(
          options: const ServeOptions(
            port: 0,
            shutdownTimeout: Duration(milliseconds: 600),
            handleSignals: false,
          ),
          onStarted: (_) => started.complete(),
        );
        await started.future;
        await app.shutdown().timeout(const Duration(seconds: 5));
        await served;
      });
      expect(err, contains('still in use after 0.6s; leaving it behind'));
    });

    test('one that fails to close is on stderr, after another '
        'failure', () async {
      _Driver.closing = Completer<void>()
        ..future.ignore()
        ..completeError(StateError('the socket is gone'));
      final app = opensOne([
        _Provider('A', onShutdown: (_) => throw StateError('A holds on')),
      ]);
      await app.boot();
      final err = await onStderr(
        () => expectLater(
          app.shutdown(),
          throwsA(isA<StateError>().having((e) => e.message, '', 'A holds on')),
        ),
      );
      expect(err, contains('[fake] failed to close'));
      expect(err, contains('releasing the database connections opened since'));
      expect(err, contains('the socket is gone'));
    });

    test('so is what the log itself could not do', () async {
      final app = build([
        _Provider('A', onShutdown: (_) => throw StateError('A holds on')),
      ]).create();
      await app.boot();
      app.logger.addHandler(_OnClose(() => throw StateError('no more disk')));
      final err = await onStderr(
        () => expectLater(app.shutdown(), throwsStateError),
      );
      expect(err, contains('releasing the logger failed'));
      expect(err, contains('no more disk'));
    });
  });

  group('after the shutdown a connection is refused, since nothing would '
      'close it any more', () {
    final refused = throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        contains('the application has shut down'),
      ),
    );

    test('for work that outlives the application', () async {
      final app = build([database()]).create();
      await app.boot();
      final manager = app.container.make<DatabaseManager>();
      final shutDown = Completer<void>();
      final work = app.run(() async {
        await shutDown.future;
        return DB.table('orders').get();
      });
      final outcome = expectLater(work, refused);
      await app.shutdown();
      shutDown.complete();
      await outcome;
      expect(manager.hasOpenConnections, isFalse);
    });

    test('also when the database was not used before', () async {
      final app = build(const []).create();
      await app.boot();
      expect(app.container.resolved<DatabaseManager>(), isNull);
      await app.shutdown();
      final manager = app.container.make<DatabaseManager>();
      await expectLater(manager.connection('fake'), refused);
      expect(manager.hasOpenConnections, isFalse);
    });

    test('and one opened while the others still close is closed too', () async {
      _Driver.closing = Completer<void>();
      addTearDown(() => _Driver.closing = null);
      final app = build([database()]).create();
      await app.boot();
      final manager = app.container.make<DatabaseManager>();
      final down = app.shutdown();
      while (manager.hasOpenConnections) {
        await Future<void>.delayed(Duration.zero);
      }
      await manager.connection('fake');
      _Driver.closing!.complete();
      await down;
      expect(manager.hasOpenConnections, isFalse);
      expect(trace.where((entry) => entry == 'driver closed'), hasLength(2));
      await expectLater(manager.connection('fake'), refused);
    });

    test('and one still opening when the log has closed', () async {
      _Driver.gate = Completer<void>();
      addTearDown(() => _Driver.gate = null);
      final app = build(const []).create();
      await app.boot();
      late final Future<void> asked;
      app.logger.addHandler(
        _OnClose(() {
          final opening = app.container.make<DatabaseManager>().connection(
            'fake',
          );
          asked = expectLater(opening, throwsStateError);
        }),
      );
      await app.shutdown();
      _Driver.gate!.complete();
      await asked;
      expect(trace.last, 'driver closed');
    });

    test('but not in the providers and hooks that end with it', () async {
      final opened = <String>[];
      Future<void> open(String where, Container c) async {
        await c.make<DatabaseManager>().connection('fake');
        opened.add(where);
      }

      final app =
          build([_Provider('A', onShutdown: (c) => open('provider', c))])
              .withShutdown((c) => open('flush', c))
              .withShutdown((c) => open('close', c), phase: ShutdownPhase.close)
              .create();
      await app.boot();
      await app.shutdown();
      expect(opened, ['provider', 'flush', 'close']);
      expect(trace, contains('driver closed'));
    });
  });

  test('a release that fails with an error that cannot say what it is, '
      'before the application can log', () async {
    final app = build(const [], env: {'APP_ISOLATES': 'auto:0'})
        .withShutdown((_) async => trace.add('hook'))
        .withShutdown((_) => throw _Mute())
        .create();
    await expectLater(app.boot(), throwsA(isA<EnvException>()));
    expect(trace, ['hook']);
  });

  group('a server that is refused once booted closes what the boot '
      'opened', () {
    // Production without an APP_KEY serves nothing.
    ApplicationBuilder keyless() =>
        build([database()], env: {'APP_ENV': 'production', 'APP_KEY': ''});

    test('serve()', () async {
      final app = keyless().create();
      await expectLater(app.serve(), throwsA(isA<ConfigException>()));
      expect(trace, [
        'A shut down',
        'log shut down',
        'driver closed',
        'log closed',
      ]);
    });

    test('serve() of it once more says so, and does not end as if it had '
        'served', () async {
      final app = keyless().create();
      await expectLater(app.serve(), throwsA(isA<ConfigException>()));
      await expectLater(
        app.serve(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('build another'), contains('APP_KEY')),
          ),
        ),
      );
    });

    test('serveWith()', () async {
      await expectLater(
        Application.serveWith(() => keyless().create()),
        throwsA(isA<ConfigException>()),
      );
      expect(trace, [
        'A shut down',
        'log shut down',
        'driver closed',
        'log closed',
      ]);
    });

    test('serveWith(), a setting of the server that cannot be read', () async {
      await expectLater(
        Application.serveWith(
          () =>
              build([database()], env: {'SERVER_READY_TIMEOUT': '0'}).create(),
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(trace, contains('driver closed'));
    });

    test('serveWith(), when the application of the main isolate does not '
        'boot', () async {
      await expectLater(
        Application.serveWith(() => build([database(), fails()]).create()),
        failsAs('C does not boot'),
      );
      expect(trace.where((entry) => entry == 'driver closed'), hasLength(1));
    });

    for (final (name, start) in [
      ('serve()', (Application Function() make) => make().serve()),
      ('serveWith()', Application.serveWith),
    ]) {
      test('$name gives its refusal although a release hangs', () async {
        Application make() => build(
          [
            database(),
            _Provider('B', onShutdown: (_) => Completer<void>().future),
          ],
          env: {'APP_ENV': 'production', 'APP_KEY': ''},
        ).create()..failedStartTimeout = const Duration(milliseconds: 600);
        await expectLater(
          start(make).timeout(const Duration(seconds: 20)),
          throwsA(isA<ConfigException>()),
        );
        expect(trace, containsAllInOrder(['A shut down', 'driver closed']));
        expect(log.errors.single, contains('releasing _Provider failed'));
      });
    }
  });
}
