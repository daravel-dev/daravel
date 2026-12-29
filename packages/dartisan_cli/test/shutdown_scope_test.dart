import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// A generous bound for what is to happen at once.
const Duration _bound = Duration(seconds: 10);

/// The timers made in the zone of [run], with their durations.
final class _Timers {
  final List<(Duration, Timer)> made = [];

  R run<R>(R Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        made.add((duration, timer));
        return timer;
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = parent.createPeriodicTimer(zone, period, callback);
        made.add((period, timer));
        return timer;
      },
    ),
  );

  /// Every timer still waiting to fire.
  Iterable<Timer> get anyActive => [
    for (final (_, timer) in made)
      if (timer.isActive) timer,
  ];

  Iterable<Timer> active(Duration duration) => [
    for (final (made, timer) in made)
      if (made == duration && timer.isActive) timer,
  ];
}

/// Runs [body] with the application's scope, as a project's command does.
final class _ScopedCommand extends DaravelCommand {
  _ScopedCommand(super.createApp, this.body, {this.trap = false});

  final FutureOr<int> Function(Application app) body;
  final bool trap;

  @override
  String get name => 'scoped';

  @override
  String get description => 'Test.';

  @override
  Future<int> run() => withApp(body, trapStopSignals: trap);
}

void main() {
  group('ShutdownScope', () {
    test('drain() stops the scope and waits for the work tracked, that '
        'tracked meanwhile too', () async {
      final scope = ShutdownScope();
      final first = Completer<void>();
      final second = Completer<void>();
      scope.track(first.future);
      var drained = false;
      final draining = scope
          .drain(timeout: _bound)
          .then((ok) => (drained = true, ok).$2);
      expect(scope.stopping, isTrue);
      await scope.stopped;

      scope.track(second.future);
      first.complete();
      await pumpEventQueue();
      expect(drained, isFalse, reason: 'the work tracked meanwhile runs');
      second.complete();
      expect(await draining.timeout(_bound), isTrue);
      expect(scope.pending, 0);
    });

    test('drain() gives up at its timeout, and leaves no timer when the work '
        'ends first', () async {
      final hung = ShutdownScope()..track(Completer<void>().future);
      final watch = Stopwatch()..start();
      expect(
        await hung.drain(timeout: const Duration(milliseconds: 100)),
        isFalse,
      );
      expect(watch.elapsed, lessThan(_bound));
      expect(hung.pending, 1);

      final timers = _Timers();
      final quick = ShutdownScope()..track(Future<void>.value());
      expect(await timers.run(() => quick.drain(timeout: _bound)), isTrue);
      expect(
        timers.active(_bound),
        isEmpty,
        reason: 'the timeout would keep the process alive',
      );
    });

    test('abandon() ends a drain at once', () async {
      final scope = ShutdownScope()..track(Completer<void>().future);
      final draining = scope.drain(timeout: const Duration(hours: 1));
      scope.abandon();
      expect(await draining.timeout(_bound), isFalse);
    });

    test('cancellation tells the work that it is abandoned: at the timeout of '
        'a drain or by abandon(), not when the scope stops', () async {
      for (final byAbandon in [false, true]) {
        final scope = ShutdownScope();
        final told = scope.cancellation.whenCancelled;
        scope.track(told);
        scope.stop();
        expect(scope.cancellation.isCancelled, isFalse);
        final draining = scope.drain(
          timeout: byAbandon ? _bound : const Duration(milliseconds: 50),
        );
        if (byAbandon) {
          scope.abandon();
        }
        expect(await draining.timeout(_bound), isFalse);
        expect(scope.cancellation.isCancelled, isTrue);
        await told.timeout(_bound);
        await Future<void>.delayed(Duration.zero);
        expect(scope.pending, 0, reason: 'the work has ended by itself');
      }
    });

    test('cancellation is left alone when all of the work ends', () async {
      final scope = ShutdownScope()..track(Future<void>.value());
      expect(await scope.drain(timeout: _bound), isTrue);
      expect(scope.cancellation.isCancelled, isFalse);
    });

    test('the error of tracked work goes to onError, and the drain goes '
        'on', () async {
      final errors = <Object>[];
      final scope = ShutdownScope(onError: (error, _) => errors.add(error));
      scope.track(Future<void>.error(StateError('lost')));
      expect(await scope.drain(timeout: _bound), isTrue);
      expect(errors, [isA<StateError>()]);
    });

    test('periodic() runs one task at a time until the scope stops, and '
        'drain() waits for the one running', () async {
      final scope = ShutdownScope();
      var runs = 0;
      var release = Completer<void>();
      scope.periodic(const Duration(milliseconds: 10), () {
        runs++;
        return release.future;
      });
      // Ticks come while the first run waits: they start none.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(runs, 1);
      release.complete();
      release = Completer<void>();
      while (runs < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      var drained = false;
      final draining = scope
          .drain(timeout: _bound)
          .then((ok) => (drained = true, ok).$2);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(drained, isFalse, reason: 'the second run is still going');
      release.complete();
      expect(await draining.timeout(_bound), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(runs, 2, reason: 'no run starts once the scope stops');
    });

    test('an onError that throws does not hold the drain', () async {
      final scope = ShutdownScope(
        onError: (_, _) => throw StateError('handler broken'),
      );
      scope.track(Future<void>.error(StateError('lost')));
      expect(
        await scope.drain(timeout: const Duration(hours: 1)).timeout(_bound),
        isTrue,
      );
    });

    test('periodic() on a stopped scope runs nothing', () async {
      final scope = ShutdownScope()..stop();
      var runs = 0;
      scope.periodic(const Duration(milliseconds: 10), () => runs++);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(runs, 0);
    });

    test('a periodic task that fails goes to onError and runs '
        'again', () async {
      final errors = <Object>[];
      final scope = ShutdownScope(onError: (error, _) => errors.add(error));
      var runs = 0;
      scope.periodic(const Duration(milliseconds: 10), () {
        runs++;
        throw StateError('tick $runs');
      });
      while (runs < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await scope.drain(timeout: _bound);
      expect(errors, hasLength(greaterThanOrEqualTo(2)));
    });
  });

  group('DaravelCommand.withApp', () {
    late Directory dir;
    late List<String> events;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('shutdown_scope_');
      events = [];
    });
    tearDown(() => deleteTempDirectory(dir));

    Application app({
      String timeout = '10s',
      LogLevel level = LogLevel.critical,
    }) => Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'SHUTDOWN_TIMEOUT': timeout,
        })
        .withLogLevel(level)
        .withShutdown((_) async => events.add('closed'))
        .create();

    Future<int?> run(
      FutureOr<int> Function(Application app) body, {
      String timeout = '10s',
      LogLevel level = LogLevel.critical,
      bool trap = false,
    }) =>
        (CommandRunner<int>('dartisan', 'test')..addCommand(
              _ScopedCommand(
                () => app(timeout: timeout, level: level),
                body,
                trap: trap,
              ),
            ))
            .run(['scoped']);

    test('the work still tracked when the command returns ends before the '
        'application closes its connections', () async {
      final code = await run((app) {
        app.shutdownScope.track(
          Future<void>.delayed(
            const Duration(milliseconds: 100),
            () => events.add('work done'),
          ),
        );
        return 0;
      });
      expect(code, 0);
      expect(events, ['work done', 'closed']);
    });

    test('work that outlasts SHUTDOWN_TIMEOUT is abandoned: the application '
        'closes and the command fails', () async {
      final code = await run((app) {
        app.shutdownScope.track(Completer<void>().future);
        return 0;
      }, timeout: '100ms').timeout(_bound);
      expect(code, 1);
      expect(events, ['closed']);
    });

    test('the error of the command still fails it, after the application '
        'closed', () async {
      await expectLater(
        run((app) => throw StateError('broken')),
        throwsStateError,
      );
      expect(events, ['closed']);
    });

    test('a command that uses the scope leaves no timer once it '
        'returned', () async {
      final timers = _Timers();
      final code = await timers.run(
        () => run((app) {
          app.shutdownScope
            ..periodic(const Duration(milliseconds: 10), () {})
            ..track(Future<void>.delayed(const Duration(milliseconds: 20)));
          return 0;
        }),
      );
      expect(code, 0);
      expect(timers.anyActive, isEmpty);
    });

    test('a command that tracks nothing and traps no signal does not read '
        'SHUTDOWN_TIMEOUT', () async {
      expect(await run((app) => 0, timeout: 'not a duration'), 0);
      expect(events, ['closed']);
    });

    test('periodic tasks stop with the command, with no work left to '
        'drain', () async {
      var ticks = 0;
      final code = await run((app) async {
        app.shutdownScope.periodic(
          const Duration(milliseconds: 10),
          () => ticks++,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return 0;
      });
      expect(code, 0);
      final after = ticks;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(ticks, after, reason: 'a periodic task ran past the command');
    });

    test('a command that tracks work or traps the signals reads '
        'SHUTDOWN_TIMEOUT', () async {
      await expectLater(
        run((app) {
          app.shutdownScope.track(
            Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          return 0;
        }, timeout: 'not a duration'),
        throwsA(isA<EnvException>()),
      );
      var ran = false;
      await expectLater(
        run(
          (app) => (ran = true) ? 0 : 0,
          timeout: 'not a duration',
          trap: true,
        ),
        throwsA(isA<EnvException>()),
      );
      expect(ran, isFalse, reason: 'refused before the command runs');
    });

    test('on a drain cut at SHUTDOWN_TIMEOUT the error of the command is '
        'logged', () async {
      final logged = MemoryHandler();
      final code = await run(
        (app) {
          app.logger.addHandler(logged);
          app.shutdownScope.track(Completer<void>().future);
          throw StateError('broken');
        },
        timeout: '100ms',
        level: LogLevel.debug,
      ).timeout(_bound);
      expect(code, 1);
      expect(
        logged.matching(LogLevel.error).map((record) => record.error),
        contains(isA<StateError>()),
      );
    });

    test('in process under runNamed (the scheduler), a trapping command whose '
        'drain is cut returns 1 instead of ending the process', () async {
      final runner = DartisanRunner(
        () => app(timeout: '100ms'),
        commands: [
          (createApp) => _ScopedCommand(createApp, (app) {
            app.shutdownScope.track(Completer<void>().future);
            return 0;
          }, trap: true),
        ],
      );
      expect(await runner.runNamed('scoped', []).timeout(_bound), 1);
      expect(events, ['closed']);
    });

    test('shutdownScope outside withApp throws', () {
      expect(() => app().shutdownScope, throwsStateError);
    });
  });
}
