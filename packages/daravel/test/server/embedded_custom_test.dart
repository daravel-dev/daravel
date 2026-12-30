// H2 (Blueprint #134): custom embedded workers and coordinator services.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/application.dart' show EmbeddedInbox;
import 'package:test/test.dart';

import 'support/free_port.dart';

/// Counts calls and remembers the workers that exited.
final class TallyService implements CoordinatorService, WorkerAwareService {
  final Map<String, int> counts = {};
  final List<String> forgotten = [];

  @override
  String get name => 'tally';

  @override
  Object? handle(String op, Map<String, Object?> args) {
    switch (op) {
      case 'hit':
        final key = args['key']! as String;
        return counts[key] = (counts[key] ?? 0) + 1;
      case 'get':
        return counts[args['key']! as String] ?? 0;
    }
    throw CoordinatorException('Unknown tally operation [$op].');
  }

  @override
  void forgetWorker(String worker) => forgotten.add(worker);

  @override
  Map<String, Object?> stats() => {'keys': counts.length};
}

Future<int> _hit(Application app, String key) async =>
    (await app.container.make<CoordinatorChannel>().call('tally', 'hit', {
          'key': key,
        }))!
        as int;

/// The custom worker: counts its start, crashes on its first start, then
/// counts every message and returns on `stop`.
Future<int> _ticker(Application app, EmbeddedControl control) async {
  if (await _hit(app, 'started') == 1) {
    throw StateError('first start crashes on purpose');
  }
  await for (final message in control.messages) {
    if (message == 'stop') {
      break;
    }
    await _hit(app, 'message:$message');
  }
  await control.stopping;
  return 0;
}

/// Counts its start and its end.
Future<int> _counter(Application app, EmbeddedControl control) async {
  await _hit(app, 'entered');
  await control.stopping;
  await _hit(app, 'left');
  return 0;
}

ApplicationBuilder _base() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withEmbeddedWorker('ticker', _ticker)
        .withCoordinatorService(TallyService.new)
        .withRouting(
          api: (r) => r.get('/hit', (request) async {
            final channel = App.make<CoordinatorChannel>();
            final count = await channel.call('tally', 'hit', {'key': 'http'});
            return Response.json({'count': count});
          }),
        );

/// Top-level, so it can be sent to isolates.
Application tickerApp() => _base().create();

/// With the `counter` worker too.
Application counterApp() =>
    _base().withEmbeddedWorker('counter', _counter).create();

/// Counts the stop requests it is sent.
Future<int> _stopCounter(Application app, EmbeddedControl control) async {
  final counted = <Future<int>>[];
  final listening = control.messages.listen((message) {
    if (message == 'stop') {
      counted.add(_hit(app, 'stops'));
    }
  });
  await control.stopping;
  // Time for a second request to arrive.
  await Future<void>.delayed(const Duration(milliseconds: 500));
  await listening.cancel();
  await Future.wait(counted);
  return 0;
}

Future<int> _get(Application app, String key) async =>
    (await app.container.make<CoordinatorChannel>().call('tally', 'get', {
          'key': key,
        }))!
        as int;

/// Waits until the test hit [key] (tallied once it sent what it wanted to
/// come first: its messages are in this isolate's inbox before the answer
/// that shows the key).
Future<void> _untilHit(Application app, String key) async {
  while (await _get(app, key) == 0) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// Listens to [control]'s messages, tallying each under [prefix] with its
/// place among those [got] holds.
StreamSubscription<Object?> _counting(
  Application app,
  EmbeddedControl control,
  String prefix,
  List<Future<int>> got,
) => control.messages.listen((message) {
  if (message != 'stop') {
    got.add(_hit(app, '$prefix:$message:${got.length}'));
  }
});

/// Listens to its messages only once the test sent some (as a worker that
/// starts something of its own first, such as Horizon's master); stops
/// listening, then listens again, when the test says so.
Future<int> _lateListener(Application app, EmbeddedControl control) async {
  await _hit(app, 'late:entered');
  await _untilHit(app, 'late:sent');
  final got = <Future<int>>[];
  var listening = _counting(app, control, 'late', got);
  await _untilHit(app, 'late:cancel');
  await listening.cancel();
  await _hit(app, 'late:cancelled');
  await _untilHit(app, 'late:relisten');
  listening = _counting(app, control, 'again', got);
  await _hit(app, 'late:listening');
  await control.stopping;
  await listening.cancel();
  await Future.wait(got);
  return 0;
}

/// Listens only once the test sent more than it keeps, then counts.
Future<int> _floodedListener(Application app, EmbeddedControl control) async {
  await _hit(app, 'flood:entered');
  await _untilHit(app, 'flood:sent');
  final got = <Future<int>>[];
  final listening = _counting(app, control, 'flood', got);
  await control.stopping;
  await listening.cancel();
  await Future.wait(got);
  return 0;
}

/// With the `late` and `flood` workers too.
Application lateApp() => _base()
    .withEmbeddedWorker('late', _lateListener)
    .withEmbeddedWorker('flood', _floodedListener)
    .create();

/// Returns at once: a restart the worker asks for.
Future<int> _quitter(Application app, EmbeddedControl control) async => 0;

/// With the `quitter` worker too.
Application quitterApp() =>
    _base().withEmbeddedWorker('quitter', _quitter).create();

/// With the `stops` worker too.
Application stopCounterApp() =>
    _base().withEmbeddedWorker('stops', _stopCounter).create();

/// A log sink that calls [onLine] when a line holding [text] is written.
final class _OnLine implements StringSink {
  _OnLine(this.text, this.onLine);

  final String text;
  final void Function() onLine;
  final StringBuffer _buffer = StringBuffer();

  @override
  void write(Object? object) {
    final written = '$object';
    _buffer.write(written);
    if (written.contains(text)) {
      onLine();
    }
  }

  @override
  void writeln([Object? object = '']) {
    write(object);
    _buffer.writeln();
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => _buffer.writeCharCode(charCode);
}

Future<void> until(Future<bool> Function() done, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 60));
  while (!await done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test('withCoordinatorService registers on the application\'s own '
      'coordinator (one isolate)', () async {
    final app = tickerApp();
    await app.boot();
    addTearDown(app.shutdown);
    final channel = app.container.make<CoordinatorChannel>();
    expect(channel, isA<LocalCoordinatorChannel>());
    expect(await channel.call('tally', 'hit', {'key': 'a'}), 1);
    expect(await channel.call('tally', 'hit', {'key': 'a'}), 2);
    final coordinator = (channel as LocalCoordinatorChannel).coordinator;
    expect((coordinator.stats()['services'] as Map)['tally'], {'keys': 1});
    expect(app.embeddedWorkerNames, ['ticker']);
  });

  test('withEmbeddedWorker refuses the built-in names and odd ones', () {
    Future<int> entry(Application app, EmbeddedControl control) async => 0;
    for (final name in ['queue', 'scheduler', 'Horizon', '', 'a b']) {
      expect(
        () =>
            Application.configure(basePath: '.')
                .withEmbeddedWorker(name, entry),
        throwsArgumentError,
        reason: name,
      );
    }
  });

  test('serve refuses an embedded worker nothing registered', () async {
    await expectLater(
      Application.serveWith(
        tickerApp,
        port: await freePort(),
        embedWorkers: ['horizon'],
      ),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          allOf(contains('[horizon]'), contains('registered: ticker')),
        ),
      ),
    );
  });

  test('ServeOptions reads SERVER_EMBED_WORKERS', () {
    final options = ServeOptions.fromEnv(
      Env.fromMap({'SERVER_EMBED_WORKERS': 'horizon, ticker,'}),
    );
    expect(options.embedWorkers, ['horizon', 'ticker']);
    expect(ServeOptions.fromEnv(Env.fromMap({})).embedWorkers, isEmpty);
    expect(
      ServeOptions.fromEnv(Env.fromMap({}), embedWorkers: ['x']).embedWorkers,
      ['x'],
    );
  });

  test(
    'a custom embedded worker gets the coordinator and messages, is started '
    'again after a crash, and stops when asked',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final embedded = EmbeddedWorkers(
        tickerApp,
        roles: const [],
        custom: const ['ticker'],
        logger: Logger(minimumLevel: LogLevel.critical),
        coordinator: coordinator.listen(),
        crashDelay: (_) => const Duration(milliseconds: 50),
      );
      await embedded.start();
      // The first start crashed; the second one runs.
      await until(
        () async => (tally.counts['started'] ?? 0) >= 2,
        'the respawn after the crash',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await embedded.send('ticker', 'ping');
      await embedded.send('queue', 'ignored: not a custom worker');
      await until(() async => tally.counts['message:ping'] == 1, 'the message');
      await embedded.stop(timeout: const Duration(seconds: 10));
      expect(tally.counts['started'], 2, reason: 'no respawn after stop');
    },
  );

  /// A supervisor running the [name] worker of [lateApp], tallying into
  /// what it returns.
  Future<(TallyService, EmbeddedWorkers)> startLate(String name) async {
    final tally = TallyService();
    final coordinator = createStandardCoordinator()..register(tally);
    addTearDown(coordinator.close);
    final embedded = EmbeddedWorkers(
      lateApp,
      roles: const [],
      custom: [name],
      logger: Logger(minimumLevel: LogLevel.critical),
      coordinator: coordinator.listen(),
    );
    await embedded.start();
    addTearDown(() => embedded.stop(timeout: const Duration(seconds: 10)));
    await until(
      () async => tally.counts['$name:entered'] == 1,
      'the worker to start',
    );
    return (tally, embedded);
  }

  /// What [tally] counted under [prefixes].
  Map<String, int> counted(TallyService tally, List<String> prefixes) => {
    for (final MapEntry(:key, :value) in tally.counts.entries)
      if (prefixes.any((prefix) => key.startsWith('$prefix:'))) key: value,
  };

  test(
    'a message sent before a custom embedded worker listens reaches its '
    'first listener once, in order; a later listener gets none of them, '
    'nor what came while nothing listened',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final (tally, embedded) = await startLate('late');
      void hit(String key) => tally.handle('hit', {'key': key});
      await embedded.send('late', 'first');
      await embedded.send('late', 'second');
      hit('late:sent');
      await until(
        () async => tally.counts['late:second:1'] == 1,
        'the early messages',
      );
      hit('late:cancel');
      await until(
        () async => tally.counts['late:cancelled'] == 1,
        'the first listener to cancel',
      );
      await embedded.send('late', 'unheard');
      hit('late:relisten');
      await until(
        () async => tally.counts['late:listening'] == 1,
        'the second listener',
      );
      await embedded.send('late', 'after');
      await until(
        () async => tally.counts['again:after:2'] == 1,
        'a message to the second listener',
      );
      await embedded.stop(timeout: const Duration(seconds: 10));
      expect(counted(tally, ['late', 'again']), {
        'late:entered': 1,
        'late:sent': 1,
        'late:first:0': 1,
        'late:second:1': 1,
        'late:cancel': 1,
        'late:cancelled': 1,
        'late:relisten': 1,
        'late:listening': 1,
        'again:after:2': 1,
      });
    },
  );

  test(
    'of the messages sent before a custom embedded worker listens, the '
    'last 256 are kept',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final (tally, embedded) = await startLate('flood');
      for (var i = 0; i <= 256; i++) {
        await embedded.send('flood', 'm$i');
      }
      tally.handle('hit', {'key': 'flood:sent'});
      await until(
        () async => tally.counts['flood:m256:255'] == 1,
        'the kept messages',
      );
      await embedded.stop(timeout: const Duration(seconds: 10));
      expect(counted(tally, ['flood']), {
        'flood:entered': 1,
        'flood:sent': 1,
        for (var i = 1; i <= 256; i++) 'flood:m$i:${i - 1}': 1,
      });
    },
  );

  test(
    'a worker that is held back gets what it was sent once it is released',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final embedded = EmbeddedWorkers(
        lateApp,
        roles: const [],
        custom: const ['late'],
        logger: Logger(minimumLevel: LogLevel.critical),
        coordinator: coordinator.listen(),
      );
      await embedded.startHeld(within: const Duration(seconds: 60));
      addTearDown(() => embedded.stop(timeout: const Duration(seconds: 10)));
      await embedded.send('late', 'early');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(tally.counts, isEmpty);
      embedded.release();
      await until(
        () async => tally.counts['late:entered'] == 1,
        'the worker to start',
      );
      tally.handle('hit', {'key': 'late:sent'});
      await until(
        () async => tally.counts['late:early:0'] == 1,
        'the message sent before',
      );
    },
  );

  test(
    'a coordinator service answers worker isolates through the supervisor, '
    'and hears when they exit',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      final port = await freePort();
      final supervisor = Supervisor(
        tickerApp,
        ServeOptions(
          host: '127.0.0.1',
          port: port,
          isolates: 2,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 10),
          readyTimeout: const Duration(seconds: 60),
        ),
        logger: Logger(minimumLevel: LogLevel.critical),
        coordinator: coordinator,
      );
      await supervisor.start();
      final client = HttpClient();
      try {
        for (var i = 1; i <= 4; i++) {
          final request = await client.getUrl(
            Uri.parse('http://127.0.0.1:$port/api/hit'),
          );
          final response = await request.close();
          final body = jsonDecode(
            await response.transform(utf8.decoder).join(),
          ) as Map<String, Object?>;
          expect(body['count'], i);
        }
      } finally {
        client.close();
        await supervisor.stop();
      }
      expect(tally.counts['http'], 4);
      expect(tally.forgotten.toSet(), {'daravel-worker-0', 'daravel-worker-1'});
    },
  );

  test(
    'stop cancels a respawn waiting for its delay, which would keep the '
    'process alive',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      const delay = Duration(minutes: 5);
      final respawns = <Timer>[];
      final coordinator = createStandardCoordinator()..register(TallyService());
      addTearDown(coordinator.close);
      await runZoned(
        () async {
          final embedded = EmbeddedWorkers(
            tickerApp,
            roles: const [],
            custom: const ['ticker'],
            logger: Logger(minimumLevel: LogLevel.critical),
            coordinator: coordinator.listen(),
            crashDelay: (_) => delay,
          );
          await embedded.start();
          // Its first start crashes: a respawn waits five minutes.
          await until(() async => respawns.isNotEmpty, 'the respawn timer');
          await embedded.stop(timeout: const Duration(seconds: 10));
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == delay) {
              respawns.add(timer);
            }
            return timer;
          },
        ),
      );
      expect(respawns.single.isActive, isFalse);
    },
  );

  test(
    'a supervisor calls onStopping once, and leaves open a coordinator it '
    'does not own',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final coordinator = createStandardCoordinator()..register(TallyService());
      addTearDown(coordinator.close);
      final outside = RemoteCoordinatorChannel(
        coordinator.listen(),
        worker: 'outside',
      );
      addTearDown(outside.close);
      var stopping = 0;
      final supervisor = Supervisor(
        tickerApp,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          isolates: 2,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 10),
          readyTimeout: const Duration(seconds: 60),
        ),
        logger: Logger(minimumLevel: LogLevel.critical),
        coordinator: coordinator,
        ownsCoordinator: false,
        onStopping: () => stopping++,
      );
      await supervisor.start();
      await Future.wait([supervisor.stop(), supervisor.stop()]);
      expect(stopping, 1);
      expect(
        await outside
            .call('tally', 'hit', {'key': 'after'})
            .timeout(const Duration(seconds: 10)),
        1,
      );
    },
  );

  test(
    'an embedded worker asked to start once stopped is not started',
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final embedded = EmbeddedWorkers(
        tickerApp,
        roles: const [],
        custom: const ['ticker'],
        logger: Logger(minimumLevel: LogLevel.critical),
        coordinator: coordinator.listen(),
      );
      await embedded.stop(timeout: const Duration(seconds: 10));
      await embedded.start();
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(tally.counts['started'], isNull);
    },
  );

  test('a message to an isolate that ends before it can take one is no wait '
      'without end', () async {
    final done = Completer<void>();
    final inbox = EmbeddedInbox(Completer<SendPort>().future, done.future);
    final sent = inbox.orEnd;
    done.complete();
    expect(await sent.timeout(const Duration(seconds: 10)), isNull);
  });

  test('a message leaves nothing that waits for the end of the isolate', () {
    final inbox = EmbeddedInbox(
      Completer<SendPort>().future,
      Completer<void>().future,
    );
    // One race for all of them: each would wait at `done` until the end.
    expect(inbox.orEnd, same(inbox.orEnd));
  });

  test('a role or custom worker listed twice is refused', () {
    for (final (roles, custom) in <(List<EmbeddedRole>, List<String>)>[
      (const [], const ['ticker', 'ticker']),
      (const [EmbeddedRole.queue, EmbeddedRole.queue], const []),
      (const [EmbeddedRole.queue], const ['queue']),
    ]) {
      expect(
        () => EmbeddedWorkers(
          tickerApp,
          roles: roles,
          custom: custom,
          logger: Logger(minimumLevel: LogLevel.critical),
        ),
        throwsArgumentError,
        reason: '$roles $custom',
      );
    }
  });

  test(
    'an isolate whose spawn ends after stop() gave up never runs',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final log = StringBuffer();
      final spawned = Completer<void>();
      final embedded = EmbeddedWorkers(
        counterApp,
        roles: const [],
        custom: const ['counter'],
        logger: Logger(out: log, err: log),
        coordinator: coordinator.listen(),
      )..spawned = (_) => spawned.future;
      // The spawn ends only after stop() gave up waiting for it.
      final starting = embedded.start();
      await embedded.stop(timeout: const Duration(milliseconds: 200));
      spawned.complete();
      await starting;
      expect(log.toString(), contains('spawned after the stop; killed'));
      // Had it run, the worker would have counted its start.
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(tally.counts['entered'], isNull);
    },
  );

  test(
    'an isolate whose spawn ends past a zero timeout, before the timer, '
    'never runs',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final log = StringBuffer();
      final spawned = Completer<void>();
      final reached = Completer<void>();
      final embedded =
          EmbeddedWorkers(
              counterApp,
              roles: const [],
              custom: const ['counter'],
              logger: Logger(out: log, err: log),
              coordinator: coordinator.listen(),
            )
            ..spawned = (_) {
              reached.complete();
              return spawned.future;
            };
      final starting = embedded.start();
      // Isolate.spawn has returned: the spawn ends in a microtask, before
      // the timeout's timer runs.
      await reached.future;
      final stopping = embedded.stop(timeout: Duration.zero);
      spawned.complete();
      await stopping;
      await starting;
      expect(log.toString(), contains('spawned after the stop; killed'));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(tally.counts['entered'], isNull);
    },
  );

  test(
    'a stop as an isolate starts asks it to stop once',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      late EmbeddedWorkers embedded;
      Future<void>? stopping;
      // Called as the start is logged: the isolate runs, and its spawn has
      // not ended yet.
      final sink = _OnLine(
        'isolate started',
        () => stopping ??= embedded.stop(timeout: const Duration(seconds: 10)),
      );
      embedded = EmbeddedWorkers(
        stopCounterApp,
        roles: const [],
        custom: const ['stops'],
        logger: Logger(out: sink, err: sink),
        coordinator: coordinator.listen(),
      );
      await embedded.start();
      expect(stopping, isNotNull);
      await stopping;
      expect(tally.counts['stops'], 1);
    },
  );

  test(
    'a restart whose spawn fails is logged and tried again',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final log = StringBuffer();
      var spawns = 0;
      final third = Completer<void>();
      final embedded =
          EmbeddedWorkers(
              quitterApp,
              roles: const [],
              custom: const ['quitter'],
              logger: Logger(out: log, err: log),
              coordinator: coordinator.listen(),
              crashDelay: (_) => const Duration(milliseconds: 100),
            )
            ..spawned = (_) async {
              spawns++;
              if (spawns == 2) {
                throw StateError('no isolate this time');
              }
              if (spawns == 3 && !third.isCompleted) {
                third.complete();
              }
            };
      await embedded.start();
      await third.future.timeout(const Duration(seconds: 30));
      await embedded.stop(timeout: const Duration(seconds: 10));
      expect(log.toString(), contains('could not be started again'));
    },
  );

  test(
    'a second stop() keeps the first one\'s deadline',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final log = StringBuffer();
      final spawned = Completer<void>();
      final reached = Completer<void>();
      final embedded =
          EmbeddedWorkers(
              counterApp,
              roles: const [],
              custom: const ['counter'],
              logger: Logger(out: log, err: log),
              coordinator: coordinator.listen(),
            )
            ..spawned = (_) {
              reached.complete();
              return spawned.future;
            };
      final starting = embedded.start();
      await reached.future;
      final first = embedded.stop(timeout: Duration.zero);
      final second = embedded.stop(timeout: const Duration(seconds: 10));
      spawned.complete();
      await Future.wait([first, second]);
      await starting;
      expect(log.toString(), contains('spawned after the stop; killed'));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(tally.counts['entered'], isNull);
    },
  );

  test(
    'a stop while the port is being bound leaves nothing listening',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final port = await freePort();
      final app = tickerApp();
      await app.boot();
      addTearDown(app.shutdown);
      final engine = ServerEngine(
        app,
        ServeOptions(host: '127.0.0.1', port: port, handleSignals: false),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      final started = engine.start();
      await engine.stop();
      await started;
      expect(engine.port, isNull);
      final again = await ServerSocket.bind('127.0.0.1', port);
      await again.close();
    },
  );

  test(
    'a stop while the workers are being spawned leaves none serving',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final port = await freePort();
      final log = StringBuffer();
      final supervisor = Supervisor(
        tickerApp,
        ServeOptions(
          host: '127.0.0.1',
          port: port,
          isolates: 2,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 10),
          readyTimeout: const Duration(seconds: 30),
        ),
        logger: Logger(out: log, err: log),
        coordinator: createStandardCoordinator(),
      );
      final starting = supervisor.start();
      await supervisor.stop();
      // stop() is done once no worker is left or still being spawned, and
      // those spawned after it were killed before they ran.
      expect(
        'killed before it ran'.allMatches(log.toString()),
        hasLength(2),
        reason: '$log',
      );
      // A worker spawned after the stop would boot and listen within these
      // seconds, and serve until its ready timeout.
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final socket = await Socket.connect(
          '127.0.0.1',
          port,
        ).then<Socket?>((socket) => socket, onError: (Object _) => null);
        if (socket != null) {
          socket.destroy();
          fail('a worker listens on $port after stop()');
        }
      }
      await starting.timeout(const Duration(seconds: 5));
    },
  );

  test(
    'an isolate still being spawned takes no time from a running one',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final tally = TallyService();
      final coordinator = createStandardCoordinator()..register(tally);
      addTearDown(coordinator.close);
      final ticker = Completer<void>();
      addTearDown(() {
        if (!ticker.isCompleted) {
          ticker.complete();
        }
      });
      final embedded = EmbeddedWorkers(
        counterApp,
        roles: const [],
        custom: const ['counter', 'ticker'],
        logger: Logger(minimumLevel: LogLevel.critical),
        coordinator: coordinator.listen(),
      )..spawned = (name) => name == 'ticker' ? ticker.future : Future.value();
      final starting = embedded.start();
      await until(
        () async => tally.counts['entered'] == 1,
        'the counter to start',
      );
      // The ticker's spawn outlasts the stop; the counter is asked at once
      // and ends on its own.
      await embedded.stop(timeout: const Duration(seconds: 3));
      expect(tally.counts['left'], 1);
      ticker.complete();
      await starting;
    },
  );

  test(
    'a spawn that fails holds up no stop, also from another zone',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final port = ReceivePort();
      addTearDown(port.close);
      // A port cannot be sent to an isolate: the spawn fails.
      final embedded = EmbeddedWorkers(
        () {
          port.sendPort;
          return tickerApp();
        },
        roles: const [],
        custom: const ['ticker'],
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      final errors = <Object>[];
      final stopped = Completer<Duration>();
      unawaited(
        runZonedGuarded(
          () => embedded.start(),
          (error, _) => errors.add(error),
        ),
      );
      // ignore: unawaited_futures, the zone's future is read through stopped.
      runZonedGuarded(() async {
        final clock = Stopwatch()..start();
        await embedded.stop(timeout: const Duration(seconds: 20));
        stopped.complete(clock.elapsed);
      }, (error, _) => errors.add(error));
      expect(await stopped.future, lessThan(const Duration(seconds: 5)));
      expect(errors, [isA<ArgumentError>()]);
    },
  );
}
