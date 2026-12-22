// What a boot started is released when a later step of it fails, in the
// reverse order, and a shutdown goes on past what fails in it (#995).
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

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

  @override
  Future<void> connect() async => _open = true;

  @override
  Future<void> close() async {
    _open = false;
    trace.add('driver closed');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
        ...env,
      })
      .withDatabaseConnection(
        'fake',
        (_) => const ConnectionConfig(driver: 'fake', database: 'x'),
      )
      .withDatabaseDriver('fake', (_, _) => _Driver())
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
      ]).create()..bootReleaseTimeout = const Duration(milliseconds: 600);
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

    test('shuts each provider down once', () async {
      final app = build([_Provider('A')]).create();
      await app.boot();
      await app.shutdown();
      await app.shutdown();
      expect(trace.where((entry) => entry == 'A shut down'), hasLength(1));
    });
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
  });
}
