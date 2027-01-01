import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/swap_report.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/side_by_side.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// `ProcessSupervisor.swap()` (#447): a new generation of the children on
/// the other bank of ports, from the executable at the launcher's path; it
/// takes over once every new child answers its readiness path with 200,
/// and is killed, the old one serving on, when it does not. The children
/// are fakes; the test answers their readiness itself, on their ports.
/// What a stop sends a child: Windows has no SIGTERM to send, so the
/// supervisor kills it there.
final ProcessSignal _stopSignal = Platform.isWindows
    ? ProcessSignal.sigkill
    : ProcessSignal.sigterm;

void main() => sideBySide('a swap of the processes', atOnce: 8, swaps);

void swaps(Cases cases) {
  // Alone are those whose ready timeout is less than a second.
  final Cases(:test, :alone, :group, :setUp, :tearDown) = cases;
  late int port;
  late List<_FakeChild> children;
  late List<HttpServer> servers;

  /// What the child on a port answers on `/up/ready` (200 when unset; -1
  /// never answers).
  final ready = <int, int>{};

  /// The readiness requests each port got.
  final hits = <int, int>{};

  /// Ports whose children answer their readiness and never end the body.
  final endless = <int>{};

  /// Ports whose children refuse their readiness before its route answers, as
  /// a middleware for all requests does: with 403 and without their token.
  final guarded = <int>{};

  /// Ports whose children do not listen.
  final silent = <int>{};

  /// Ports that another program has: a child there exits when it comes to
  /// listen, after its boot.
  final doomed = <int>{};

  /// Ports whose children answer their readiness with a redirect to a page
  /// that is there.
  final redirected = <int>{};

  /// Ports whose children cannot be written to.
  final deaf = <int>{};

  /// Ports whose children cannot be told that they take over, though they could
  /// be written to before.
  final deafened = <int>{};

  /// Ports of new children that take the word once this is completed.
  final slowToHear = <int, Completer<void>>{};

  /// Ports whose children no signal ends.
  final unkillable = <int>{};

  /// Ports for which `Process.start` waits for [holdStart].
  final heldStarts = <int>{};
  Completer<void> holdStart = Completer<void>();

  /// While set, a start of the first generation waits for it.
  Completer<void>? holdFirstGeneration;

  /// Starts of the first generation waiting on [holdFirstGeneration].
  var held = 0;

  /// Whether the children ignore `SIGTERM`.
  var stubborn = false;

  setUp(() async {
    port = await freePort(4);
    children = [];
    servers = [];
    ready.clear();
    hits.clear();
    silent.clear();
    doomed.clear();
    endless.clear();
    guarded.clear();
    redirected.clear();
    deaf.clear();
    deafened.clear();
    slowToHear.clear();
    unkillable.clear();
    heldStarts.clear();
    holdStart = Completer<void>();
    holdFirstGeneration = null;
    held = 0;
    stubborn = false;
  });

  tearDown(() async {
    for (final server in servers) {
      await server.close(force: true);
    }
  });

  /// A server on [at] answering 200 to anything, as another application
  /// would: not a child of the supervisor.
  Future<HttpServer> foreign(int at) async {
    final server = await HttpServer.bind('127.0.0.1', at, shared: true);
    servers.add(server);
    server.listen((request) {
      request.response.statusCode = 200;
      unawaited(request.response.close());
    });
    return server;
  }

  /// The child's server on its port: `/up/ready` answers [ready], with the
  /// token of the child's environment when the request carries it.
  Future<void> serve(_FakeChild child) async {
    final at = int.parse(child.environment['APP_PORT']!);
    if (silent.contains(at)) {
      return;
    }
    if (doomed.contains(at)) {
      Timer(const Duration(milliseconds: 300), () => child.exit(255));
      return;
    }
    final server = await HttpServer.bind('127.0.0.1', at, shared: true);
    servers.add(server);
    // Nobody listens any more on the port of a process that has exited.
    child.exitCode = child.exitCode.then((code) async {
      await server.close(force: true);
      await untilNobodyListens(at);
      return code;
    });
    server.listen((request) {
      if (request.uri.path != '/up/ready') {
        // A middleware for all requests echoes the token here too.
        final asked = request.headers.value('x-daravel-process-token');
        if (asked != null) {
          request.response.headers.set('x-daravel-process-token', asked);
        }
        request.response.statusCode = 200;
        unawaited(request.response.close());
        return;
      }
      hits[at] = (hits[at] ?? 0) + 1;
      if (guarded.contains(at)) {
        request.response.statusCode = 403;
        unawaited(request.response.close());
        return;
      }
      if (redirected.contains(at)) {
        unawaited(
          request.response.redirect(Uri(path: '/welcome')).then((_) {}),
        );
        return;
      }
      final status = ready[at] ?? 200;
      if (status < 0) {
        return;
      }
      final token = child.environment['DARAVEL_PROCESS_TOKEN'];
      final asked = request.headers.value('x-daravel-process-token');
      if (token != null && asked == token) {
        request.response.headers.set('x-daravel-process-token', token);
      }
      request.response.statusCode = status;
      if (endless.contains(at)) {
        request.response
          ..bufferOutput = false
          ..write('ok');
        return;
      }
      unawaited(request.response.close());
    });
  }

  ProcessSupervisor supervisor({
    Duration readyTimeout = const Duration(seconds: 3),
    String Function()? nextExecutable,
    int maxCrashesPerMinute = 5,
    String executable = 'release-1/server',
    Logger? logger,
    void Function(SwapOutcome outcome)? onSwap,
    Stream<ProcessSignal> Function(ProcessSignal signal)? watchSignal,
    bool terminal = false,
    bool Function()? hasTerminal,
    Duration Function()? elapsed,
    bool reportForcedStop = false,
  }) => ProcessSupervisor(
    executable: executable,
    arguments: const ['serve'],
    options: ServeOptions(
      host: '127.0.0.1',
      port: port,
      readyTimeout: readyTimeout,
      shutdownTimeout: const Duration(seconds: 2),
      reportForcedStop: reportForcedStop,
    ),
    processes: 2,
    maxCrashesPerMinute: maxCrashesPerMinute,
    logger: logger ?? Logger(minimumLevel: .critical),
    handleSignals: watchSignal != null,
    watchSignal: watchSignal,
    hasTerminal: hasTerminal ?? () => terminal,
    elapsed: elapsed,
    onSwap: onSwap,
    readinessPath: '/up/ready',
    nextExecutable: nextExecutable,
    startProcess:
        (executable, arguments, {workingDirectory, environment}) async {
          if (environment!['DARAVEL_PROCESS_GENERATION'] == '0' &&
              holdFirstGeneration != null) {
            held++;
            await holdFirstGeneration?.future;
          }
          final at = int.parse(environment['APP_PORT']!);
          if (heldStarts.contains(at)) {
            await holdStart.future;
          }
          final child = _FakeChild(
            1000 + children.length,
            executable: executable,
            directory: workingDirectory,
            environment: environment,
            stubborn: stubborn,
            unkillable: unkillable.contains(at),
            deaf: deaf.contains(at),
            deafened: deafened.contains(at),
            hears: slowToHear[at]?.future,
          );
          children.add(child);
          await serve(child);
          return child;
        },
  );

  Future<ProcessSupervisor> started({
    Duration readyTimeout = const Duration(seconds: 3),
    String Function()? nextExecutable,
    int maxCrashesPerMinute = 5,
    String executable = 'release-1/server',
    Logger? logger,
    void Function(SwapOutcome outcome)? onSwap,
    Stream<ProcessSignal> Function(ProcessSignal signal)? watchSignal,
    bool terminal = false,
    bool Function()? hasTerminal,
    Duration Function()? elapsed,
    bool reportForcedStop = false,
  }) async {
    final manager = supervisor(
      readyTimeout: readyTimeout,
      nextExecutable: nextExecutable,
      maxCrashesPerMinute: maxCrashesPerMinute,
      executable: executable,
      logger: logger,
      onSwap: onSwap,
      watchSignal: watchSignal,
      terminal: terminal,
      hasTerminal: hasTerminal,
      elapsed: elapsed,
      reportForcedStop: reportForcedStop,
    );
    addTearDown(manager.stop);
    await manager.start();
    return manager;
  }

  test('the upstream lists both banks; the first generation is on the '
      'first', () async {
    final manager = await started();
    expect(manager.generation, 0);
    expect(manager.ports, [port, port + 1]);
    final block = manager.upstreamBlock();
    for (var i = 0; i < 4; i++) {
      // A refused connect to the idle bank must not mark it down.
      expect(block, contains('server 127.0.0.1:${port + i} max_fails=0;'));
    }
    expect(children.map((c) => c.environment['APP_PORT']), [
      '$port',
      '${port + 1}',
    ]);
    expect(children.map((c) => c.environment['DARAVEL_PROCESS_GENERATION']), [
      '0',
      '0',
    ]);
  });

  test(
    'a child whose connection is reset as it is made is asked again',
    () async {
      var asked = 0;
      final manager = await IOOverrides.runZoned(
        started,
        socketConnect: (host, port, {sourceAddress, sourcePort = 0, timeout}) {
          if (asked++ < 2) {
            // As `dart:io` tells it: no SocketException.
            throw const OSError('Connection reset by peer', 104);
          }
          return Zone.root.run(
            () => Socket.connect(host, port, timeout: timeout),
          );
        },
      );
      expect(asked, 4);
      expect(manager.generation, 0);
    },
  );

  test('a swap starts the executable at the launcher path on the other '
      'bank, waits for its readiness, then stops the old generation', () async {
    final manager = await started(nextExecutable: () => 'release-2/server');
    ready[port + 2] = 503;
    final outcome = manager.swap();
    await pumpUntil(() => children.length == 4);
    final fresh = children.sublist(2);
    expect(fresh.map((c) => c.executable), everyElement('release-2/server'));
    expect(fresh.map((c) => c.environment['APP_PORT']), [
      '${port + 2}',
      '${port + 3}',
    ]);
    expect(
      fresh.map((c) => c.environment['DARAVEL_PROCESS_GENERATION']),
      everyElement('1'),
    );
    // Not ready yet: the old generation serves on, untouched.
    await pumpUntil(() => (hits[port + 2] ?? 0) >= 2);
    expect(children[0].signals, isEmpty);
    ready[port + 2] = 200;
    final result = await outcome;
    expect(result, isA<Swapped>());
    expect((result as Swapped).generation, 1);
    expect(children[0].signals, [_stopSignal]);
    expect(children[1].signals, [_stopSignal]);
    expect(fresh.map((c) => c.signals), everyElement(isEmpty));
    expect(manager.generation, 1);
    expect(manager.ports, [port + 2, port + 3]);
  });

  test('a swap asked for while the server starts is refused, and the server '
      'starts', () async {
    holdFirstGeneration = Completer<void>();
    final manager = supervisor();
    addTearDown(manager.stop);
    final starting = manager.start();
    await pumpUntil(() => held == 1);
    final early = manager.swap();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    holdFirstGeneration!.complete();
    expect(
      await early,
      isA<SwapRolledBack>().having(
        (outcome) => outcome.reason,
        'reason',
        'the server is still starting',
      ),
    );
    await starting;
    expect(manager.generation, 0);
    expect(children.map((child) => child.signals), everyElement(isEmpty));
    expect(await manager.swap(), isA<Swapped>());
  });

  test('a new child whose readiness leads elsewhere is not ready', () async {
    final manager = await started(readyTimeout: const Duration(seconds: 1));
    redirected.addAll([port + 2, port + 3]);
    expect(
      await manager.swap(),
      isA<SwapRolledBack>().having(
        (outcome) => outcome.reason,
        'reason',
        contains('answered 302'),
      ),
    );
    expect(manager.generation, 0);
    expect(children.take(2).map((c) => c.signals), everyElement(isEmpty));
  });

  test('a new child that cannot be told that it takes over does not: its '
      'workers would wait for ever', () async {
    final manager = await started();
    deaf.add(port + 3);
    expect(
      await manager.swap(),
      isA<SwapRolledBack>().having(
        (outcome) => outcome.reason,
        'reason',
        contains('process 1 of generation 1 could not be told'),
      ),
    );
    expect(manager.generation, 0);
    expect(children.take(2).map((c) => c.signals), everyElement(isEmpty));
    expect(children.skip(2).map((c) => c.exited), everyElement(isTrue));
    // The one that could be told has not begun either.
    expect(
      children.skip(2).map((c) => c.told.toString()),
      everyElement(isNot(contains('taken over'))),
    );
    deaf.clear();
    expect(await manager.swap(), isA<Swapped>());
  });

  test('a new child that is deaf only once the others have been told is '
      'replaced: they have begun', () async {
    final manager = await started();
    deafened.add(port + 3);
    expect(await manager.swap(), isA<Swapped>());
    expect(children[2].told.toString(), contains('taken over'));
    expect(children[2].signals, isEmpty);
    expect(children[3].signals, [_stopSignal]);
    await pumpUntil(() => children.length == 5);
    expect(children[4].environment['APP_PORT'], '${port + 3}');
    expect(
      children[4].environment.keys,
      isNot(contains('DARAVEL_PROCESS_TAKES_OVER')),
    );
  });

  test('a stop while the new children are told that they take over asks the '
      'old ones too, at once', () async {
    final manager = await started();
    final heard = slowToHear[port + 3] = Completer<void>();
    final swap = manager.swap();
    await pumpUntil(() => manager.generation == 1);
    expect(children.take(2).map((c) => c.signals), everyElement(isEmpty));
    final stopping = manager.stop();
    expect(children.map((c) => c.signals), everyElement([_stopSignal]));
    heard.complete();
    await swap;
    await stopping;
    expect(children.map((c) => c.signals), everyElement([_stopSignal]));
  });

  /// Waits until child [index] has been started and has ended, and the
  /// supervisor is done with it: only then is its port free for a swap.
  /// [_FakeChild.exited] is true before that, from the signal on.
  Future<void> ended(int index) async {
    await pumpUntil(() => children.length > index && children[index].exited);
    await children[index].exitCode;
    await pumpEventQueue();
  }

  Matcher failure(List<String> parts) => throwsA(
    isA<StateError>().having(
      (error) => error.message,
      'message',
      allOf([for (final part in parts) contains(part)]),
    ),
  );

  group('another program on a port of the first start', () {
    test('is not taken for the child: the start fails and says so', () async {
      await foreign(port + 1);
      final manager = supervisor(readyTimeout: const Duration(seconds: 1));
      addTearDown(manager.stop);
      await expectLater(
        manager.start(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('another program listens on port ${port + 1}'),
          ),
        ),
      );
      expect(children, isEmpty);
    });

    test('that lets go of it in time is waited for', () async {
      final other = await foreign(port + 1);
      final manager = supervisor(readyTimeout: const Duration(seconds: 10));
      addTearDown(manager.stop);
      final starting = manager.start();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(children, isEmpty);
      await other.close(force: true);
      await starting;
      expect(children, hasLength(2));
    });

    RunningServer other({int pid = 4242}) => (
      appPort: port + 1,
      pid: pid,
      stops: false,
      ports: [port + 1, port + 2],
    );

    test('that is a server of this application with another APP_PORT is waited '
        'for, for its swap may end', () async {
      final server = await foreign(port + 1);
      final manager = supervisor(readyTimeout: const Duration(seconds: 10))
        ..servers = () async => [other()];
      addTearDown(manager.stop);
      final starting = manager.start();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(children, isEmpty);
      await server.close(force: true);
      await starting;
      expect(children, hasLength(2));
    });

    test('that is a server of this application with another APP_PORT is named '
        'in the end', () async {
      await foreign(port + 1);
      final manager = supervisor(readyTimeout: const Duration(seconds: 1))
        ..servers = () async => [other()];
      addTearDown(manager.stop);
      await expectLater(
        manager.start(),
        failure([
          'pid 4242 ',
          'APP_PORT=${port + 1} ',
          'listens on port ${port + 1}.',
        ]),
      );
      expect(children, isEmpty);
    });

    test('is named when it is a server of this application, also behind one '
        'that is none', () async {
      await foreign(port);
      await foreign(port + 1);
      final manager = supervisor(readyTimeout: const Duration(seconds: 1))
        ..servers = () async => [other()];
      addTearDown(manager.stop);
      await expectLater(
        manager.start(),
        failure(['pid 4242 ', 'listens on port ${port + 1}.']),
      );
    });

    test('is not taken for a server in another container', () async {
      await foreign(port + 1);
      final manager = supervisor(readyTimeout: const Duration(seconds: 1))
        ..servers = () async => [other(pid: pid)];
      addTearDown(manager.stop);
      await expectLater(
        manager.start(),
        failure(['another program listens on port ${port + 1}.']),
      );
    });

    test('is not looked for in the reports of servers with other '
        'ports', () async {
      final other = (
        appPort: port + 1000,
        pid: 4242,
        stops: false,
        ports: [port + 1000],
      );
      final manager = supervisor()..servers = () async => [other];
      addTearDown(manager.stop);
      await manager.start();
      expect(children, hasLength(2));
    });
  });

  group('beside the server that has the report', () {
    var looks = 0;
    var takes = 0;

    setUp(() => looks = takes = 0);

    /// A supervisor that finds [holder] at every look, and gets no report. The
    /// reports of others are not needed for that.
    ProcessSupervisor second(
      RunningServer? Function() holder, {
      Duration readyTimeout = const Duration(seconds: 5),
    }) {
      final manager = supervisor(readyTimeout: readyTimeout)
        ..holder = () async {
          looks++;
          return holder();
        }
        ..takeReport = () async {
          if (takes++ == 0) {
            expect(children, isEmpty);
          }
          return null;
        };
      addTearDown(manager.stop);
      return manager;
    }

    RunningServer first({bool stops = false, List<int>? ports, int pid = 42}) =>
        (
          appPort: port,
          pid: pid,
          stops: stops,
          ports: ports ?? [for (var i = 4; i < 8; i++) port + i],
        );

    test('it does not start, though nobody listens on a port of its '
        'own', () async {
      // It ran four processes and has swapped, or one is started again.
      await expectLater(
        second(first).start(),
        failure(['pid 42 ', 'ports ${port + 4}-${port + 7}.', 'serve:swap']),
      );
      expect(looks, 1);
      expect(children, isEmpty);
    });

    test('it does not start while that one starts either', () async {
      await expectLater(
        second(() => first(ports: [])).start(),
        failure(['pid 42 is starting']),
      );
      expect(children, isEmpty);
    });

    test('it waits for that one to stop, on whatever port', () async {
      final other = await foreign(port + 3);
      final starting = second(() => first(stops: true, ports: [port + 3]))
          .start();
      await pumpUntil(() => looks > 2);
      expect(children, isEmpty);
      expect(takes, 0);
      await other.close(force: true);
      await starting;
      expect(takes, isPositive);
      expect(children, hasLength(2));
    });

    test('it fails when that one does not stop in time', () async {
      await foreign(port + 3);
      await expectLater(
        second(
          () => first(stops: true, ports: [port + 3]),
          readyTimeout: const Duration(seconds: 1),
        ).start(),
        failure(['listens on port ${port + 3}.']),
      );
      expect(children, isEmpty);
    });

    test('it does not start where another took the place of the one that '
        'stopped', () async {
      await expectLater(
        second(
          () => takes == 0 ? first(stops: true) : first(ports: [], pid: 43),
        ).start(),
        failure(['pid 43 is starting']),
      );
      expect(children, isEmpty);
    });

    test('it starts where that one is in another container', () async {
      await second(() => first(pid: pid)).start();
      expect(children, hasLength(2));
    });

    group('it has the report', () {
      late Directory base;
      late SwapReport before;
      late ProcessSupervisor manager;
      final log = <String>[];

      Future<SwapReport?> open() => SwapReport.open(
        base.path,
        port: port,
        limit: Duration.zero,
        logger: Logger(minimumLevel: .critical),
        wait: const Duration(milliseconds: 50),
      );

      Future<List<Object>> told() async => [
        for (final one in await runningServers(base.path)) ...[
          one.stops,
          ...one.ports,
        ],
      ];

      setUp(() async {
        base = await Directory.systemTemp.createTemp('daravel_swap_');
        addTearDown(() => deleteTempDirectory(base));
        Directory(p.join(base.path, 'storage')).createSync();
        before = (await open())!..stopping();
        addTearDown(before.close);
        log.clear();
        manager =
            supervisor(
                logger: Logger(
                  minimumLevel: .warning,
                  handlers: [_Warnings(log)],
                ),
              )
              // Not by the pid: both are of this process here.
              ..holder = (() async =>
                  switch (await runningServer(base.path, port)) {
                    final one? => first(stops: one.stops, ports: []),
                    _ => null,
                  })
              ..takeReport = open;
        addTearDown(() => manager.report?.close());
        addTearDown(manager.stop);
      });

      test('before its first process starts', () async {
        manager.takeReport = () async {
          await before.close();
          expect(children, isEmpty);
          return open();
        };
        await manager.start();
        expect(await told(), [false, port, port + 1]);
      });

      test('as soon as the one that is at its last requests has '
          'ended', () async {
        await manager.start();
        expect(manager.report, isNull);
        await before.close();
        await pumpUntil(() => manager.report != null);
        expect(await told(), [false, port, port + 1]);
        expect(log, isEmpty);
      });

      test('though another start comes first, and has it until that one '
          'fails', () async {
        final isThird = Completer<void>();
        var takes = 0;
        manager.takeReport = () async {
          if (takes++ > 0) await isThird.future;
          return open();
        };
        await manager.start();
        await before.close();
        final third = (await open())!;
        isThird.complete();
        addTearDown(third.close);
        // Asked again while that one has it, which does not stop.
        final tells = manager.holder!;
        var looks = 0;
        manager.holder = () {
          looks++;
          return tells();
        };
        await pumpUntil(() => looks > 1);
        await third.close();
        await pumpUntil(() => manager.report != null);
        expect(await told(), [false, port, port + 1]);
        expect(log, isEmpty);
      });

      test('though nobody had it at a look, and another start before the '
          'next one', () async {
        await before.close();
        var looks = 0;
        var takes = 0;
        manager
          ..holder = (() async => switch (++looks) {
            1 || 2 => first(stops: true, ports: []),
            3 => null,
            _ => first(ports: [], pid: 43),
          })
          ..takeReport = () async => ++takes < 4 ? null : await open();
        await manager.start();
        await pumpUntil(() => log.isNotEmpty || manager.report != null);
        expect(log, isEmpty);
        expect(takes, 4);
        expect(await told(), [false, port, port + 1]);
      });

      for (final error in [
        StateError('no lock'),
        const FileSystemException('no lock'),
      ]) {
        test('not, with a warning, when that fails in a way nobody '
            'expects (${error.runtimeType})', () async {
          var asked = 0;
          manager
            ..holder = (() async => first(stops: true, ports: []))
            ..takeReport = () async => asked++ == 0 ? null : throw error;
          await manager.start();
          await pumpUntil(() => log.isNotEmpty);
          expect(log, [allOf(contains('serve:swap'), contains('no lock'))]);
          expect(children.map((child) => child.exited), [false, false]);
        });
      }

      for (final (what, error) in [
        ('cannot be read', const FileSystemException('not now')),
        ('is held by one that tells nothing of itself', null),
      ]) {
        test('as soon as it can, when it $what for a while, with one '
            'warning', () async {
          var isAway = true;
          var takes = 0;
          final waits = <Duration>[];
          manager
            ..holder = (() async => null)
            ..takeReport = () async {
              takes++;
              if (!isAway) return open();
              return error == null ? null : throw error;
            };
          await before.close();
          await runZoned(
            manager.start,
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, run) {
                if (duration < const Duration(seconds: 30)) {
                  return parent.createTimer(zone, duration, run);
                }
                waits.add(duration);
                return parent.createTimer(
                  zone,
                  const Duration(milliseconds: 10),
                  run,
                );
              },
            ),
          );
          await pumpUntil(() => takes > 6);
          expect(log, [contains('serve:swap')]);
          expect(waits.toSet(), {const Duration(minutes: 1)});

          isAway = false;
          await pumpUntil(() => manager.report != null);
          expect(await told(), [false, port, port + 1]);
          expect(log, hasLength(1));
        });
      }

      test('also when that one told nothing of itself at the first '
          'look', () async {
        final tells = manager.holder!;
        var looks = 0;
        manager.holder = () async => looks++ == 0 ? null : tells();
        await manager.start();
        expect(manager.report, isNull);
        await before.close();
        await pumpUntil(() => manager.report != null);
        expect(await told(), [false, port, port + 1]);
      });

      test('no more when it is stopped, which leaves no timer', () async {
        final timers = <Timer>[];
        await runZoned(
          manager.start,
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, run) {
              final timer = parent.createTimer(zone, duration, run);
              timers.add(timer);
              return timer;
            },
          ),
        );
        expect(timers.where((timer) => timer.isActive), isNotEmpty);
        await manager.stop();
        expect(timers.where((timer) => timer.isActive), isEmpty);
        expect(manager.report, isNull);
      });

      test('nor when it is stopped while it takes it at its start', () async {
        final taking = Completer<void>();
        final isStopped = Completer<void>();
        manager.takeReport = () async {
          await before.close();
          final taken = await open();
          taking.complete();
          await isStopped.future;
          return taken;
        };
        final started = manager.start();
        await taking.future;
        final stopped = manager.stop();
        isStopped.complete();
        await expectLater(started, throwsStateError);
        await stopped;
        expect(manager.report, isNull);
        final next = await SwapReport.open(
          base.path,
          port: port,
          limit: Duration.zero,
          logger: Logger(minimumLevel: .critical),
          wait: const Duration(seconds: 5),
        );
        addTearDown(() => next?.close());
        expect(next, isNotNull);
      });

      test('no more when it is stopped while it takes it: the next server has '
          'it', () async {
        final taking = Completer<void>();
        final isStopped = Completer<void>();
        var takes = 0;
        manager.takeReport = () async {
          if (takes++ == 0) {
            return null;
          }
          final taken = await open();
          taking.complete();
          await isStopped.future;
          return taken;
        };
        await manager.start();
        await before.close();
        await taking.future;
        await manager.stop();
        isStopped.complete();
        final next = await SwapReport.open(
          base.path,
          port: port,
          limit: Duration.zero,
          logger: Logger(minimumLevel: .critical),
          wait: const Duration(seconds: 5),
        );
        addTearDown(() => next?.close());
        expect(next, isNotNull);
        expect(manager.report, isNull);
      });

      test('not, with a warning, when one that does not tell of itself has '
          'it', () async {
        await manager.start();
        manager.holder = () async => null;
        await pumpUntil(() => log.isNotEmpty);
        expect(log, [contains('serve:swap')]);
        expect(manager.report, isNull);
      });
    });
  });

  group('a new child whose start hangs', () {
    test('rolls the swap back once its time is up, and is stopped when it '
        'starts after all', () async {
      final manager = await started(readyTimeout: const Duration(seconds: 1));
      heldStarts.add(port + 3);
      expect(
        await manager.swap().timeout(const Duration(seconds: 8)),
        isA<SwapRolledBack>().having(
          (outcome) => outcome.reason,
          'reason',
          contains('process 1 could not be started within 1s'),
        ),
      );
      expect(manager.generation, 0);
      expect(children, hasLength(3));
      holdStart.complete();
      await ended(3);
      expect(children.take(2).map((c) => c.signals), everyElement(isEmpty));
      heldStarts.clear();
      expect(await manager.swap(), isA<Swapped>());
    });

    test('keeps the next swap from its port until it has started and '
        'ended', () async {
      final manager = await started(readyTimeout: const Duration(seconds: 1));
      heldStarts.add(port + 3);
      expect(await manager.swap(), isA<SwapRolledBack>());
      heldStarts.clear();
      expect(
        await manager.swap(),
        isA<SwapRolledBack>().having(
          (outcome) => outcome.reason,
          'reason',
          contains('a start on port ${port + 3} of bank 1 is still pending'),
        ),
      );
      expect(children, hasLength(3));
      holdStart.complete();
      await ended(3);
      expect(await manager.swap(), isA<Swapped>());
    });

    test('keeps it away also when the generation before had asked for '
        'it', () async {
      final manager = await started();
      final hold = holdFirstGeneration = Completer<void>();
      children[0].exit(1);
      await pumpUntil(() => held == 1);
      expect(await manager.swap(), isA<Swapped>());
      expect(
        await manager.swap(),
        isA<SwapRolledBack>().having(
          (outcome) => outcome.reason,
          'reason',
          contains('a start on port $port of bank 0 is still pending'),
        ),
      );
      hold.complete();
      await ended(4);
      expect(await manager.swap(), isA<Swapped>());
    });

    test('does not hold back the end of a swap whose other child '
        'exits', () async {
      final manager = await started(readyTimeout: const Duration(seconds: 30));
      heldStarts.add(port + 3);
      silent.add(port + 2);
      final swapping = manager.swap();
      await pumpUntil(() => children.length == 3);
      children[2].exit(1);
      expect(
        await swapping.timeout(const Duration(seconds: 8)),
        isA<SwapRolledBack>().having(
          (outcome) => outcome.reason,
          'reason',
          contains('process 0 of generation 1 exited (1)'),
        ),
      );
      holdStart.complete();
      await pumpUntil(() => children.length == 4 && children[3].exited);
    });
  });

  group('serve:swap learns', () {
    late Directory base;
    late ProcessSupervisor manager;

    setUp(() async {
      base = await Directory.systemTemp.createTemp('daravel_swap_');
      addTearDown(() => deleteTempDirectory(base));
      Directory(p.join(base.path, 'storage')).createSync();
      final report = await SwapReport.open(
        base.path,
        port: port,
        limit: const Duration(seconds: 20),
        logger: Logger(minimumLevel: .critical),
      );
      addTearDown(report!.close);
      manager = supervisor(readyTimeout: const Duration(seconds: 1))
        ..report = report;
      addTearDown(manager.stop);
      addTearDown(() {
        for (final child in children) {
          child.exit(-9);
        }
      });
    });

    Future<SwapAnswer> ask() => requestSwap(
      [base.path],
      signal: (_) {
        manager.swap().ignore();
        return null;
      },
    );

    test('that a process of the release before does not end, whatever it is '
        'sent, also once the next swap is rolled back', () async {
      unkillable.add(port);
      await manager.start();
      final answer = await ask();
      expect(children.first.signals.last, ProcessSignal.sigkill);
      expect(manager.generation, 1);
      expect(answer.code, 2);
      expect(answer.message, contains('But pid 1000 still runs'));
      // It has its port still.
      final next = await ask();
      expect(manager.generation, 1);
      expect(next.message, contains('Swap rolled back: port $port'));
      expect(next.message, contains('But pid 1000 still runs'));
      expect(next.code, 2);
    });

    test('that a process of a release that was rolled back does not '
        'end', () async {
      await manager.start();
      unkillable.add(port + 2);
      ready[port + 3] = 503;
      final answer = await ask();
      expect(manager.generation, 0);
      expect(answer.message, contains('Swap rolled back: process 1'));
      expect(answer.message, contains('But pid 1002 still runs'));
      expect(answer.code, 2);
    });

    test('after a rollback too which process does not listen', () async {
      await manager.start();
      ready[port + 2] = 503;
      silent.add(port); // The one that is started again in its place.
      children[0].exit(1);
      expect((await ask()).code, 1);
      final file = File(
        p.join(base.path, 'storage', 'framework', 'server-$port.json'),
      );
      expect(jsonDecode(file.readAsStringSync()), containsPair('down', [0]));
    });
  });

  test('a swap is over once the processes it had to kill have ended', () async {
    unkillable.add(port);
    final manager = await started();
    children.first.onKill = () {
      if (children.first.signals.length > (Platform.isWindows ? 0 : 1)) {
        Timer(
          Duration(milliseconds: Platform.isWindows ? 4700 : 700),
          () => children.first.exit(-9),
        );
      }
    };
    expect(await manager.swap(), isA<Swapped>());
    expect(children.first.exited, isTrue);
  });

  test(
    'a child that a swap starts hears that it has taken over, before the '
    'one before is asked to stop; one that is rolled back never does',
    () async {
      final manager = await started(nextExecutable: () => 'release-2/server');
      final first = children.sublist(0, 2);
      ready[port + 2] = 503;
      final outcome = manager.swap();
      await pumpUntil(() => children.length == 4);
      final fresh = children.sublist(2);
      // It is told how it will hear; the ones that serve already wait for
      // nothing.
      for (final child in children) {
        expect(
          child.environment['DARAVEL_PROCESS_TAKES_OVER'],
          fresh.contains(child) ? 'stdin' : isNull,
        );
      }
      await pumpUntil(() => (hits[port + 2] ?? 0) >= 2);
      expect(children.map((child) => child.told), everyElement(isEmpty));
      for (final child in first) {
        child.onKill = () => expect(
          fresh.map((child) => '${child.told}'),
          everyElement(endsWith('\ntaken over\n')),
        );
      }
      ready[port + 2] = 200;
      expect(await outcome, isA<Swapped>());
      expect(first.map((child) => child.signals), everyElement(isNotEmpty));
      expect(first.map((child) => child.told), everyElement(isEmpty));

      ready[port] = 503;
      final back = manager.swap();
      await pumpUntil(() => children.length == 6);
      children.last.exit(1);
      expect(await back, isA<SwapRolledBack>());
      expect(
        children.sublist(4).map((child) => child.told),
        everyElement(isEmpty),
      );
    },
  );

  test('serve:swap gets 2 when a new process could not be told that it has '
      'taken over, and drains still', () async {
    final base = await Directory.systemTemp.createTemp('daravel_swap_');
    addTearDown(() => deleteTempDirectory(base));
    Directory(p.join(base.path, 'storage')).createSync();
    final report = await SwapReport.open(
      base.path,
      port: port,
      limit: const Duration(seconds: 20),
      logger: Logger(minimumLevel: .critical),
    );
    addTearDown(report!.close);
    final manager = supervisor()..report = report;
    addTearDown(manager.stop);
    await manager.start();
    deafened.add(port + 3);
    unkillable.add(port + 3);
    final asked = requestSwap(
      [base.path],
      signal: (_) {
        manager.swap().ignore();
        return null;
      },
    );
    final answer = await asked;
    expect(children[3].exited, isFalse);
    expect(answer.code, 2);
    expect(answer.message, contains('process 1'));

    // It is replaced once it has exited, and that one is not down.
    unkillable.clear();
    children[3].exit();
    await pumpUntil(() => children.length == 5);
  });

  test('serve:swap learns that a swap took over, that one was rolled back, '
      'and that a second one is refused', () async {
    final base = await Directory.systemTemp.createTemp('daravel_swap_');
    addTearDown(() => deleteTempDirectory(base));
    Directory(p.join(base.path, 'storage')).createSync();
    final report = await SwapReport.open(
      base.path,
      port: port,
      limit: const Duration(seconds: 20),
      logger: Logger(minimumLevel: .critical),
    );
    addTearDown(report!.close);
    final manager = supervisor(
      nextExecutable: () => 'release-2/server',
      readyTimeout: const Duration(seconds: 1),
    )..report = report;
    addTearDown(manager.stop);
    Future<SwapAnswer> ask() => requestSwap(
      [base.path],
      signal: (_) {
        manager.swap().ignore();
        return null;
      },
    );

    expect((await ask()).message, contains('still starting'));
    await manager.start();

    ready[port + 2] = 503;
    final first = ask();
    await pumpUntil(() => (hits[port + 2] ?? 0) >= 1);
    expect((await ask()).message, contains('a swap is already running'));
    ready[port + 2] = 200;
    final swapped = await first;
    expect(swapped.code, 0);
    expect(
      swapped.message,
      allOf(contains('to generation 1'), contains('release-2/server')),
    );

    ready[port] = 503;
    final rolledBack = await ask();
    expect(rolledBack.code, 1);
    expect(rolledBack.message, contains('answered 503'));
    expect(manager.generation, 1);

    // Told before a child is asked to stop, while all of them still run.
    final serving = children.where((child) => !child.exited).toList();
    expect(serving, hasLength(2));
    serving.first.onKill = () => expect(
      File(p.join(base.path, 'storage', 'framework', 'server-$port.json'))
          .readAsStringSync(),
      contains('"stopping"'),
    );
    final stopping = manager.stop();
    final late = await ask();
    expect(late.code, 2);
    expect(late.message, contains('is stopping'));
    await stopping;
    expect(serving.first.signals, isNotEmpty);
  });

  test('what a swap started is told, and the path that led there when it is '
      'the program from before', () async {
    final log = MemoryHandler();
    var next = 'current/server';
    final manager = await started(
      nextExecutable: () => next,
      logger: Logger(handlers: [log]),
    );
    await manager.swap();
    expect(log.hasLogged(.info, 'It runs current/server.'), isTrue);
    await manager.swap();
    expect(
      log.hasLogged(
        .info,
        'It runs current/server again: current/server leads there.',
      ),
      isTrue,
    );
    next = 'release-3/server';
    await manager.swap();
    expect(log.hasLogged(.info, 'It runs release-3/server.'), isTrue);
  });

  test('serve:swap ends with 2 when the new release has died while the one '
      'before drained, and does not listen again', () async {
    final base = await Directory.systemTemp.createTemp('daravel_swap_');
    addTearDown(() => deleteTempDirectory(base));
    Directory(p.join(base.path, 'storage')).createSync();
    final report = await SwapReport.open(
      base.path,
      port: port,
      limit: const Duration(seconds: 20),
      logger: Logger(minimumLevel: .critical),
    );
    addTearDown(report!.close);
    final manager = supervisor(nextExecutable: () => 'release-2/server')
      ..report = report;
    addTearDown(manager.stop);
    await manager.start();
    children[0].stubborn = children[1].stubborn = true;
    final asked = requestSwap(
      [base.path],
      signal: (_) {
        manager.swap().ignore();
        return null;
      },
    );
    await pumpUntil(() => children[0].signals.isNotEmpty);
    children[2].exit(1);
    await pumpUntil(() => manager.generation == 1);
    children[0].exit();
    children[1].exit();
    final answer = await asked;
    expect(answer.code, 2);
    expect(
      answer.message,
      allOf(contains('to generation 1'), contains('process 0 has exited')),
    );
  }, skip: Platform.isWindows ? 'the old ones are killed at once' : false);

  alone('a child whose readiness answer never ends is not ready, within the '
      'ready timeout', () async {
    final manager = await started(
      readyTimeout: const Duration(milliseconds: 800),
    );
    endless.add(port + 2);
    final watch = Stopwatch()..start();
    final result = await manager.swap().timeout(const Duration(seconds: 20));
    expect(result, isA<SwapRolledBack>());
    expect((result as SwapRolledBack).reason, contains('${port + 2}'));
    // Not the five seconds one answer may take. Windows takes two before.
    expect(
      watch.elapsed,
      lessThan(Duration(seconds: Platform.isWindows ? 6 : 4)),
    );
    expect(manager.generation, 0);
  });

  alone('a generation that is not ready in time is stopped and the old one '
      'serves on', () async {
    final manager = await started(
      readyTimeout: const Duration(milliseconds: 800),
    );
    ready[port + 2] = 401;
    final result = await manager.swap();
    expect(result, isA<SwapRolledBack>());
    expect((result as SwapRolledBack).reason, contains('${port + 2}'));
    // What it last answered: a readiness path behind authentication, say.
    expect(result.reason, contains('401'));
    expect(
      result.reason,
      contains('(/up/ready) within 0.8s (SERVER_READY_TIMEOUT)'),
    );
    expect(children[2].signals, [_stopSignal]);
    expect(children[3].signals, [_stopSignal]);
    expect(children[0].signals, isEmpty);
    expect(manager.generation, 0);
    expect(manager.ports, [port, port + 1]);
    // And a later swap may succeed.
    ready[port + 2] = 200;
    expect(await manager.swap(), isA<Swapped>());
    expect(manager.generation, 1);
  });

  alone('a rollback tells what the readiness answered, not that the last try '
      'was cut short', () async {
    // Fewer rounds on Windows, each with more time (see [pumpUntil]).
    final manager = await started(
      readyTimeout: Duration(milliseconds: Platform.isWindows ? 3000 : 300),
    );
    // Each round: refused at first, then an answer that the end of the time
    // cuts off.
    for (var round = 0; round < (Platform.isWindows ? 3 : 8); round++) {
      ready[port + 2] = 401;
      hits.clear();
      final outcome = manager.swap();
      SwapOutcome? early;
      unawaited(outcome.then((outcome) => early = outcome));
      await pumpUntil(() => (hits[port + 2] ?? 0) >= 1 || early != null);
      if (early case SwapRolledBack(:final reason)
          when (hits[port + 2] ?? 0) == 0) {
        fail('Round $round was over before the readiness was asked: $reason');
      }
      ready[port + 2] = -1;
      final reason = (await outcome as SwapRolledBack).reason;
      expect(reason, contains('last: answered 401'));
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  alone('a rollback lets a new process that listens finish its requests, '
      'and ends once it has', () async {
    final manager = await started(
      readyTimeout: const Duration(milliseconds: 800),
    );
    // The proxy sends requests to a process that answers its readiness,
    // while another one of the generation is not ready.
    ready[port + 3] = 503;
    stubborn = true;
    var over = false;
    final outcome = manager.swap().whenComplete(() => over = true);
    await pumpUntil(
      () => children.length == 4 && children[2].signals.isNotEmpty,
    );
    expect(children[2].signals, [_stopSignal]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(over, isFalse, reason: 'its port is not free yet');
    expect(
      (await manager.swap() as SwapRolledBack).reason,
      contains('already'),
    );
    children[2].exit();
    // The other one ignores the signal: killed after the shutdown timeout.
    expect(await outcome, isA<SwapRolledBack>());
    expect(children[2].signals, [_stopSignal]);
    expect(children[3].signals, [_stopSignal, ProcessSignal.sigkill]);
    expect(children[0].signals, isEmpty);
    expect(manager.generation, 0);
  }, testOn: '!windows');

  test(
    'a new child that exits before it is ready rolls back at once',
    () async {
      final manager = await started(readyTimeout: const Duration(seconds: 30));
      ready[port + 2] = 503;
      ready[port + 3] = 503;
      final watch = Stopwatch()..start();
      final outcome = manager.swap();
      await pumpUntil(() => children.length == 4);
      children[3].exit(3);
      final result = await outcome;
      expect(result, isA<SwapRolledBack>());
      expect((result as SwapRolledBack).reason, contains('exited (3)'));
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      expect(children[0].signals, isEmpty);
      expect(manager.generation, 0);
    },
  );

  test('a swap asked for during a swap is refused, not queued: a warning, '
      'not an outcome', () async {
    final log = MemoryHandler();
    final outcomes = <SwapOutcome>[];
    final manager = await started(
      logger: Logger(handlers: [log]),
      onSwap: outcomes.add,
    );
    ready[port + 2] = 503;
    final first = manager.swap();
    await pumpUntil(() => children.length == 4);
    final second = await manager.swap();
    expect(second, isA<SwapRolledBack>());
    expect((second as SwapRolledBack).reason, contains('already'));
    expect(children, hasLength(4), reason: 'nothing more started');
    expect(log.hasLogged(LogLevel.warning, 'already'), isTrue);
    expect(log.hasLogged(LogLevel.error, 'rolled back'), isFalse);
    expect(outcomes, isEmpty);
    ready[port + 2] = 200;
    expect(await first, isA<Swapped>());
    expect(outcomes, [isA<Swapped>()]);
  });

  test('after a swap an old child that exits is not restarted, and a new '
      'child that crashes is restarted from the new executable on its '
      'bank; the crashes count from the swap', () async {
    final manager = await started(
      nextExecutable: () => 'release-2/server',
      maxCrashesPerMinute: 2,
    );
    // One crash of the old generation: restarted, one below the limit.
    children[1].exit(1);
    await pumpUntil(() => children.length == 3);
    expect(await manager.swap(), isA<Swapped>());
    expect(children, hasLength(5), reason: 'the old ones exited on SIGTERM');
    children[4].exit(1);
    await pumpUntil(() => children.length == 6);
    expect(children[5].executable, 'release-2/server');
    expect(children[5].environment['APP_PORT'], '${port + 3}');
    expect(children[5].environment['DARAVEL_PROCESS_GENERATION'], '1');
    expect(
      children[5].environment['DARAVEL_PROCESS_TOKEN'],
      allOf(
        children[3].environment['DARAVEL_PROCESS_TOKEN'],
        isNot(children[0].environment['DARAVEL_PROCESS_TOKEN']),
      ),
    );
    expect(manager.exitCode, 0);
    // The old generation is gone: a stop waits for nothing of it.
    final watch = Stopwatch()..start();
    await manager.stop();
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 1500)));
  });

  test('a crash loop of one child leaves the other one serving; that of the '
      'last one stops with exit code 1', () async {
    final log = MemoryHandler();
    final manager = await started(
      maxCrashesPerMinute: 1,
      logger: Logger(handlers: [log]),
    );
    children[1].exit(255);
    await pumpUntil(() => log.hasLogged(LogLevel.error, 'Crash loop'));
    expect(
      log.hasLogged(LogLevel.error, 'process 0 serves on, trying again in 32s'),
      isTrue,
    );
    expect(children[0].signals, isEmpty);
    expect(manager.exitCode, 0);
    children[0].exit(255);
    await manager.done.timeout(const Duration(seconds: 10));
    expect(manager.exitCode, 1);
  });

  test('a child in a crash loop comes back when it can start again', () async {
    await runZoned(
      () async {
        await started(maxCrashesPerMinute: 1);
        children[1].exit(255);
        await pumpUntil(() => children.length == 3);
        expect(children[2].environment['APP_PORT'], '${port + 1}');
        expect(children[0].signals, isEmpty);
      },
      zoneSpecification: ZoneSpecification(
        // The half minute until the next try, in no time.
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
              zone,
              duration == const Duration(seconds: 32)
                  ? Duration.zero
                  : duration,
              callback,
            ),
      ),
    );
  });

  test('a child that accepts connections and answers nothing does not hold '
      'the server up in a crash loop', () async {
    final manager = await started(maxCrashesPerMinute: 1);
    ready[port] = -1;
    children[1].exit(255);
    await manager.done.timeout(const Duration(seconds: 20));
    expect(manager.exitCode, 1);
  });

  test('another server on the port of a child that crashed does not hold the '
      'server up in a crash loop', () async {
    final log = MemoryHandler();
    final manager = await started(
      maxCrashesPerMinute: 2,
      logger: Logger(handlers: [log]),
    );
    // Its replacement is still booting when the other child crashes.
    silent.add(port);
    children[0].exit(255);
    await pumpUntil(() => children.length == 3);
    await foreign(port);
    children[1].exit(255);
    await pumpUntil(() => log.hasLogged(LogLevel.error, 'Crash loop'));
    expect(log.hasLogged(LogLevel.error, 'serves on'), isFalse);
    await manager.done.timeout(const Duration(seconds: 20));
    expect(manager.exitCode, 1);
  });

  test(
    'other programs on the ports of the children that exited stop the '
    'server, however slow the boots are: none is taken for a child',
    () async {
      final log = MemoryHandler();
      var minutes = 0;
      final manager = await started(
        maxCrashesPerMinute: 3,
        logger: Logger(handlers: [log]),
        // No two exits within a minute.
        elapsed: () => Duration(minutes: minutes += 2),
      );
      for (final child in children.toList()) {
        final at = int.parse(child.environment['APP_PORT']!);
        doomed.add(at);
        child.exit(255);
        await child.exitCode;
        await foreign(at);
      }
      await manager.done.timeout(const Duration(seconds: 15));
      expect(manager.exitCode, 1);
      expect(children, hasLength(2), reason: 'no port to start one on');
      expect(
        log.hasLogged(
          LogLevel.error,
          'could not be started: another program listens on port $port',
        ),
        isTrue,
      );
    },
  );

  test('a child is started again once another program has left its '
      'port', () async {
    final manager = await started();
    children[0].exit(255);
    await children[0].exitCode;
    final other = await foreign(port);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(children, hasLength(2));
    await other.close(force: true);
    await pumpUntil(() => children.length == 3);
    expect(children[2].environment['APP_PORT'], '$port');
    expect(manager.exitCode, 0);
  });

  test('a child that is not ready, its store down, holds the server up in a '
      'crash loop', () async {
    final log = MemoryHandler();
    final manager = await started(
      maxCrashesPerMinute: 1,
      logger: Logger(handlers: [log]),
    );
    ready[port] = 503;
    children[1].exit(255);
    await pumpUntil(() => log.hasLogged(LogLevel.error, 'process 0 serves on'));
    expect(children[0].signals, isEmpty);
    expect(manager.exitCode, 0);
  });

  test('a child whose readiness answers without its token holds the server up '
      'in a crash loop of the other one', () async {
    final log = MemoryHandler();
    final manager = await started(
      maxCrashesPerMinute: 2,
      logger: Logger(handlers: [log]),
    );
    guarded.addAll([port, port + 1]);
    children[1].exit(255);
    await pumpUntil(() => children.length == 3);
    children[2].exit(255);
    await pumpUntil(() => log.hasLogged(LogLevel.error, 'Crash loop'));
    expect(
      log.hasLogged(LogLevel.error, 'process 0 serves on'),
      isTrue,
      reason: 'exit code ${manager.exitCode}',
    );
    expect(children[0].signals, isEmpty);
    expect(manager.exitCode, 0);
  });

  test(
    'a crash loop asks the child that serves itself, not HTTP_PROXY',
    () async {
      // A proxy where nothing listens.
      final closed = await freePort(4);
      await HttpOverrides.runWithHttpOverrides(() async {
        final log = MemoryHandler();
        final manager = await started(
          maxCrashesPerMinute: 1,
          logger: Logger(handlers: [log]),
        );
        children[1].exit(255);
        await pumpUntil(() => log.hasLogged(LogLevel.error, 'Crash loop'));
        expect(
          log.hasLogged(LogLevel.error, 'process 0 serves on'),
          isTrue,
          reason: 'exit code ${manager.exitCode}',
        );
      }, _Proxied('PROXY 127.0.0.1:$closed'));
    },
  );

  group('the directory of a child', () {
    late Directory root;

    /// The path of the program of release [name], which exists.
    String release(String name) => (File(
      p.join(root.path, name, 'bin', 'server'),
    )..createSync(recursive: true)).path;

    setUp(() {
      final temporary = Directory.systemTemp.createTempSync('daravel_child');
      addTearDown(() => deleteTempDirectory(temporary));
      root = Directory(temporary.resolveSymbolicLinksSync());
    });

    Future<ProcessSupervisor> startedIn(
      String directory, {
      required String executable,
      required String Function() nextExecutable,
      Logger? logger,
    }) => IOOverrides.runZoned(
      () => started(
        executable: executable,
        nextExecutable: nextExecutable,
        logger: logger,
      ),
      getCurrentDirectory: () => Directory(directory),
    );

    test('is the one of its release, from the start on', () async {
      final one = release('one');
      final two = release('two');
      final manager = await startedIn(
        p.join(root.path, 'one'),
        executable: one,
        nextExecutable: () => two,
      );
      expect(await manager.swap(), isA<Swapped>());
      expect(children.map((child) => child.directory), [
        p.join(root.path, 'one'),
        p.join(root.path, 'one'),
        p.join(root.path, 'two'),
        p.join(root.path, 'two'),
      ]);
    });

    test('is the one the server was started in when that holds no release, '
        'and the bundle, with an error logged, once it is gone', () async {
      final data = Directory(p.join(root.path, 'data'))..createSync();
      final two = release('two');
      final log = MemoryHandler();
      final manager = await startedIn(
        data.path,
        executable: release('one'),
        nextExecutable: () => two,
        logger: Logger(handlers: [log]),
      );
      expect(children[0].directory, data.path);
      expect(log.hasLogged(LogLevel.error, 'is gone'), isFalse);
      data.deleteSync();
      expect(await manager.swap(), isA<Swapped>());
      expect(children[2].directory, p.join(root.path, 'two'));
      expect(
        log.hasLogged(LogLevel.error, 'working directory ${data.path} is gone'),
        isTrue,
      );
    });

    /// The lines in the log files of [directory].
    String logged(String directory) => [
      if (Directory(directory).existsSync())
        for (final file in Directory(directory).listSync().whereType<File>())
          file.readAsStringSync(),
    ].join();

    test('takes the log files of the server along', () async {
      final one = release('one');
      final two = release('two');
      String logs(String name) => p.join(root.path, name, 'storage', 'logs');
      final daily = DailyFileHandler(logs('one'));
      final manager = await startedIn(
        p.join(root.path, 'one'),
        executable: one,
        nextExecutable: () => two,
        logger: Logger(handlers: [daily]),
      );
      addTearDown(daily.close);
      manager.logger.info('before');
      await daily.flush();
      expect(logged(logs('one')), contains('before'));
      expect(await manager.swap(), isA<Swapped>());
      // Its line closes the file in `one`, which Windows would not delete.
      await daily.flush();
      Directory(p.join(root.path, 'one')).deleteSync(recursive: true);
      manager.logger.info('after');
      await daily.flush();
      expect(logged(logs('two')), contains('after'));
      expect(Directory(p.join(root.path, 'one')).existsSync(), isFalse);
    });

    test('takes the log files of the application along, also right after a '
        'line', () async {
      final one = release('one');
      final two = release('two');
      String logs(String name) => p.join(root.path, name, 'storage', 'logs');
      final logger = Logger.fromConfig(
        const LoggingConfig(channel: 'daily', path: 'storage/logs'),
        basePath: p.join(root.path, 'one'),
      );
      final daily = logger.handlers.whereType<DailyFileHandler>().single;
      final manager = await startedIn(
        p.join(root.path, 'one'),
        executable: one,
        nextExecutable: () => two,
        logger: logger,
      );
      addTearDown(daily.close);
      manager.logger.info('before');
      await daily.flush();
      expect(logged(logs('one')), contains('before'));
      expect(await manager.swap(), isA<Swapped>());
      // Its line closes the file in `one`, which Windows would not delete.
      await daily.flush();
      Directory(p.join(root.path, 'one')).deleteSync(recursive: true);
      manager.logger.info('after');
      await daily.flush();
      expect(logged(logs('two')), contains('after'));
      expect(Directory(p.join(root.path, 'one')).existsSync(), isFalse);
    });

    test('and makes their directory in a release that has none yet, once the '
        'one before is gone', () async {
      final one = release('one');
      final two = release('two');
      final logs = p.join(root.path, 'two', 'storage', 'logs');
      final logger = Logger.fromConfig(
        const LoggingConfig(channel: 'daily', path: 'storage/logs'),
        basePath: p.join(root.path, 'one'),
        // LOG_LEVEL=error: no line of the swap makes the directory before.
        minimumLevel: LogLevel.error,
      );
      final daily = logger.handlers.whereType<DailyFileHandler>().single;
      final manager = await startedIn(
        p.join(root.path, 'one'),
        executable: one,
        nextExecutable: () => two,
        logger: logger,
      );
      addTearDown(daily.close);
      expect(await manager.swap(), isA<Swapped>());
      await daily.flush();
      expect(Directory(logs).existsSync(), isFalse);
      Directory(p.join(root.path, 'one')).deleteSync(recursive: true);
      manager.logger.error('after');
      await daily.flush();
      expect(logged(logs), contains('after'));
      expect(Directory(p.join(root.path, 'one')).existsSync(), isFalse);
    });

    test('leaves log files outside the release where they are', () async {
      final one = release('one');
      final two = release('two');
      final logs = p.join(root.path, 'logs');
      final daily = DailyFileHandler(logs);
      final manager = await startedIn(
        p.join(root.path, 'one'),
        executable: one,
        nextExecutable: () => two,
        logger: Logger(handlers: [daily]),
      );
      addTearDown(daily.close);
      expect(await manager.swap(), isA<Swapped>());
      expect(daily.directory, logs);
    });
  });

  alone('the processes a swap replaces are not crashes', () async {
    final manager = await started(maxCrashesPerMinute: 1);
    // Each ends two processes, where one crash would stop the server.
    expect(await manager.swap(), isA<Swapped>());
    expect(await manager.swap(), isA<Swapped>());
    expect(manager.exitCode, 0);
    expect(children, hasLength(6), reason: 'no exit was restarted');
    expect(children.sublist(4).map((c) => c.signals), everyElement(isEmpty));
  });

  /// What a process that does not end on its own got: the stop signal, then
  /// the kill.
  final stoppedThenKilled = [
    if (!Platform.isWindows) ProcessSignal.sigterm,
    ProcessSignal.sigkill,
  ];

  /// Child 1 started again as `children[2]`, which hangs in its boot without
  /// exiting, until it was told to stop.
  Future<ProcessSupervisor> hanging({
    required bool stubbornly,
    Logger? logger,
  }) async {
    final manager = await started(
      readyTimeout: const Duration(milliseconds: 600),
      logger: logger,
    );
    silent.add(port + 1);
    stubborn = stubbornly;
    children[1].exit(1);
    await pumpUntil(
      () => children.length == 3 && children[2].signals.isNotEmpty,
    );
    return manager;
  }

  test('a process started again that does not listen in time is told to stop, '
      'which is one more crash; one that does is left alone', () async {
    final log = MemoryHandler();
    final manager = await hanging(
      stubbornly: false,
      logger: Logger(handlers: [log]),
    );
    expect(children[2].signals, [_stopSignal]);
    expect(
      log.hasLogged(
        LogLevel.error,
        'did not listen on port ${port + 1} within 0.6s '
        '(SERVER_READY_TIMEOUT)',
      ),
      isTrue,
    );
    silent.clear();
    await pumpUntil(() => children.length == 4);
    expect(log.hasLogged(LogLevel.error, 'restarting in 2s'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    expect(children[3].signals, isEmpty);
    expect(children[0].signals, isEmpty);
    expect(manager.exitCode, 0);
  });

  test(
    'one that does not stop either is killed after the shutdown timeout, and '
    'started again',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      await hanging(stubbornly: true);
      expect(children[2].exited, Platform.isWindows);
      await pumpUntil(() => children[2].exited);
      expect(children[2].signals, stoppedThenKilled);
      silent.clear();
      await pumpUntil(() => children.length == 4);
      expect(children[0].signals, isEmpty);
    },
  );

  test(
    'a swap takes over from one that was told to stop: it is not told twice, '
    'and nothing of its generation starts again',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final manager = await hanging(stubbornly: true);
      stubborn = false;
      expect(await manager.swap(), isA<Swapped>());
      expect(children[2].exited, isTrue);
      expect(children[2].signals, stoppedThenKilled);
      expect(children[0].signals, [_stopSignal]);
      // Longer than the pause before a restart.
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(children, hasLength(5));
      expect(children.sublist(3).map((c) => c.signals), everyElement(isEmpty));
    },
    skip: Platform.isWindows ? 'it is killed at once there' : false,
  );

  test(
    'a stop does not tell it twice either, and kills it with the rest',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final manager = await hanging(stubbornly: true);
      await manager.stop();
      expect(children[2].signals, stoppedThenKilled);
      expect(children[0].signals, [_stopSignal]);
      expect(children, hasLength(3));
      expect(manager.exitCode, 0);
    },
    skip: Platform.isWindows ? 'it is killed at once there' : false,
  );

  test(
    'an old child restarting while the swap takes over, whose boot hangs, is '
    'killed after the shutdown timeout',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final manager = await started();
      final hold = holdFirstGeneration = Completer<void>();
      children[0].exit(1);
      await pumpUntil(() => held == 1);
      expect(await manager.swap(), isA<Swapped>());
      silent.add(port);
      stubborn = true;
      hold.complete();
      await pumpUntil(() => children.length == 5);
      await pumpUntil(() => children[4].exited);
      expect(children[4].signals, stoppedThenKilled);
    },
  );

  test('an old child that crashed during a swap is not restarted once the '
      'new generation took over', () async {
    final manager = await started();
    ready[port + 2] = 503;
    final outcome = manager.swap();
    await pumpUntil(() => children.length == 4);
    // Restarted after a second, unless the swap is over by then.
    children[0].exit(1);
    ready[port + 2] = 200;
    expect(await outcome, isA<Swapped>());
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(children, hasLength(4));
    expect(children.sublist(2).map((c) => c.signals), everyElement(isEmpty));
  });

  test('an old child restarting while the swap takes over is stopped with '
      'its generation, not put over the new one', () async {
    final manager = await started();
    final hold = holdFirstGeneration = Completer<void>();
    children[0].exit(1);
    // The restart, a second on, waits in its start.
    await pumpUntil(() => held == 1);
    expect(await manager.swap(), isA<Swapped>());
    hold.complete();
    // It is started, and told to stop only then.
    await ended(4);
    expect(children[4].environment['DARAVEL_PROCESS_GENERATION'], '0');
    expect(children[4].signals, [_stopSignal]);
    expect(children.sublist(2, 4).map((c) => c.signals), everyElement(isEmpty));
    // The new child at that index is still the one restarted on a crash.
    children[2].exit(1);
    await pumpUntil(() => children.length == 6);
    expect(children[5].environment['APP_PORT'], '${port + 2}');
  });

  test('stop() during a swap stops both generations at once', () async {
    final manager = await started(readyTimeout: const Duration(seconds: 30));
    ready[port + 2] = 503;
    final outcome = manager.swap();
    await pumpUntil(() => children.length == 4);
    final watch = Stopwatch()..start();
    await manager.stop();
    expect(children.every((c) => c.exited), isTrue);
    final result = await outcome;
    expect(result, isA<SwapRolledBack>());
    expect((result as SwapRolledBack).reason, contains('stopping'));
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('stop() during a swap does not wait for a new process that does not '
      'answer its readiness: the ready one drains', () async {
    final manager = await started(readyTimeout: const Duration(seconds: 30));
    ready[port + 3] = -1;
    final outcome = manager.swap();
    await pumpUntil(
      () => hits.containsKey(port + 2) && hits.containsKey(port + 3),
    );
    final watch = Stopwatch()..start();
    await manager.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    expect([
      for (final child in children) child.signals,
    ], everyElement([_stopSignal]));
    expect(await outcome, isA<SwapRolledBack>());
  });
  test('a port of the other bank already in use refuses the swap before '
      'anything starts', () async {
    final manager = await started();
    await foreign(port + 3);
    final result = await manager.swap();
    expect(result, isA<SwapRolledBack>());
    expect(
      (result as SwapRolledBack).reason,
      'port ${port + 3} of bank 1 is in use',
    );
    expect(children, hasLength(2), reason: 'nothing started');
    expect(manager.generation, 0);
  });

  test('another server answering 200 on the port of a new child that did '
      'not bind it does not make it ready', () async {
    final manager = await started(
      // Past the first probe, which can take its whole second where a refused
      // connection is tried again (Windows).
      readyTimeout: const Duration(seconds: 3),
    );
    // The new child of index 1 fails to bind: something else took the port
    // after the check.
    silent.add(port + 3);
    final outcome = manager.swap();
    await pumpUntil(() => children.length == 4);
    await foreign(port + 3);
    final result = await outcome;
    expect(result, isA<SwapRolledBack>());
    expect((result as SwapRolledBack).reason, contains('${port + 3}'));
    expect(result.reason, contains('token'));
    // The likely causes, besides another server on the port.
    expect(
      result.reason,
      contains(
        'a custom /up/ready route that does not echo '
        'x-daravel-process-token',
      ),
    );
    expect(result.reason, contains('older daravel'));
    expect(children[0].signals, isEmpty);
    expect(manager.generation, 0);
  });

  test(
    'SIGHUP swaps when stdin is not a terminal, and a SIGHUP during the '
    'swap is a warning; from a terminal it stops',
    () async {
      final hangup = StreamController<ProcessSignal>.broadcast();
      final log = MemoryHandler();
      final outcomes = <SwapOutcome>[];
      Stream<ProcessSignal> watch(ProcessSignal signal) =>
          signal == ProcessSignal.sighup
          ? hangup.stream
          : const Stream<ProcessSignal>.empty();
      final manager = await started(
        watchSignal: watch,
        logger: Logger(handlers: [log]),
        onSwap: outcomes.add,
      );
      ready[port + 2] = 503;
      hangup.add(ProcessSignal.sighup);
      await pumpUntil(
        () => children.length == 4 || outcomes.isNotEmpty,
        zzGoOn: true,
      );
      if (outcomes.isNotEmpty || children.length != 4) {
        final sockets = await Process.run('ss', ['-tuanp']);
        final mine = '${sockets.stdout}'
            .split('\n')
            .where(
              (line) =>
                  [for (var i = 0; i < 4; i++) ':${port + i} ']
                      .any(line.contains),
            )
            .join('\n');
        fail(
          'ZZ port $port children ${children.length} outcomes $outcomes\n'
          '${log.records.map((record) => '${record.time} ${record.message}').join('\n')}\n$mine',
        );
      }
      hangup.add(ProcessSignal.sighup);
      await pumpUntil(() => log.hasLogged(LogLevel.warning, 'already'));
      ready[port + 2] = 200;
      await pumpUntil(() => outcomes.isNotEmpty);
      expect(outcomes, [isA<Swapped>()]);
      await manager.stop();

      final tty = await started(watchSignal: watch, terminal: true);
      hangup.add(ProcessSignal.sighup);
      await tty.done.timeout(const Duration(seconds: 5));
      expect(children.sublist(4).map((c) => c.signals), [
        [ProcessSignal.sigterm],
        [ProcessSignal.sigterm],
      ]);

      // stdin that cannot say whether it is a terminal: none, a swap.
      final unknown = await started(
        watchSignal: watch,
        hasTerminal: () => throw const StdinException('no stdin'),
        onSwap: outcomes.add,
      );
      hangup.add(ProcessSignal.sighup);
      await pumpUntil(() => outcomes.length == 2);
      expect(outcomes.last, isA<Swapped>());
      expect(unknown.generation, 1);
      await hangup.close();
    },
    skip: Platform.isWindows
        ? 'the supervisor watches no SIGHUP on Windows'
        : false,
  );

  test(
    'a stop that times out kills the generation a swap is starting',
    () async {
      final manager = await started(readyTimeout: const Duration(seconds: 30));
      // Its readiness never answers, and it ignores the signal.
      ready[port + 2] = -1;
      stubborn = true;
      final outcome = manager.swap();
      await pumpUntil(() => (hits[port + 2] ?? 0) >= 1);
      await manager.stop();
      // On Windows the first signal is the one nobody can ignore.
      expect(children[2].signals, [
        if (!Platform.isWindows) ProcessSignal.sigterm,
        ProcessSignal.sigkill,
      ]);
      expect(await outcome, isA<SwapRolledBack>());
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('a stop does not signal again the old generation that is already '
      'draining', () async {
    final manager = await started();
    stubborn = true;
    for (final child in children) {
      child.stubborn = true;
    }
    final outcome = manager.swap();
    await pumpUntil(() => children[0].signals.isNotEmpty);
    await manager.stop();
    for (final child in children.take(2)) {
      // Asked once. Killed in the end: by the swap, and by the stop too when
      // its time is over before the exit of the child is told, which does no
      // harm.
      expect(
        child.signals.takeWhile((signal) => signal == _stopSignal),
        hasLength(1),
      );
      expect(child.signals.skip(1), everyElement(ProcessSignal.sigkill));
      expect(child.signals.last, ProcessSignal.sigkill);
    }
    await outcome;
  }, timeout: const Timeout(Duration(seconds: 30)));

  // The steps Retire and Cut of test_models/supervisor.
  for (final (code, report, expected, what) in [
    (255, true, 13, 'crashes'),
    (255, false, 0, 'crashes, which nobody asked to be told,'),
    (-9, true, 13, 'is killed'),
    (13, false, 13, 'cuts requests off, and was asked to tell,'),
    (0, true, 0, 'has drained'),
    (MemoryThresholds.exitCode, true, 0, 'ends for its memory'),
    (-15, true, 0, 'did not hear signals yet, so served nothing,'),
  ]) {
    test('a process of the release before that $what while the server stops: '
        'exit code $expected', () async {
      final manager = await started(reportForcedStop: report);
      children[0].stubborn = children[1].stubborn = true;
      final outcome = manager.swap();
      await pumpUntil(() => children[1].signals.isNotEmpty);
      final stopping = manager.stop();
      children[0].exit(code);
      children[1].exit(0);
      await stopping;
      await outcome;
      expect(manager.exitCode, expected);
    }, skip: Platform.isWindows ? 'it is killed at once there' : false);
  }

  test('a process of the next release that has to be killed counts too, since '
      'the proxy may have sent it requests: exit code 13', () async {
    for (final (report, expected) in [(true, 13), (false, 0)]) {
      final manager = await started(
        readyTimeout: const Duration(seconds: 30),
        reportForcedStop: report,
      );
      final before = children.length;
      ready[port + 2] = -1;
      stubborn = true;
      final outcome = manager.swap();
      await pumpUntil(() => children.length > before && hits[port + 2] != null);
      await manager.stop();
      expect(children[before].signals.last, ProcessSignal.sigkill);
      expect(await outcome, isA<SwapRolledBack>());
      expect(manager.exitCode, expected);
      stubborn = false;
      ready.clear();
      hits.clear();
    }
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a swap starts the release a symlink points to then, and restarts '
      'of that generation stay on it when the symlink moves', () async {
    final dir = await Directory.systemTemp.createTemp('swap_symlink_');
    addTearDown(() => deleteTempDirectory(dir));
    for (final release in ['release-1', 'release-2']) {
      final file = File('${dir.path}/$release/server');
      await file.create(recursive: true);
    }
    final current = Link('${dir.path}/current');
    await current.create('${dir.path}/release-1');
    final manager = await started(
      executable: '${dir.path}/release-1/server',
      nextExecutable: () => '${dir.path}/current/server',
    );
    expect(await manager.swap(), isA<Swapped>());
    final resolved1 = File('${dir.path}/release-1/server')
        .resolveSymbolicLinksSync();
    expect(children[2].executable, resolved1);
    await current.update('${dir.path}/release-2');
    children[3].exit(1);
    await pumpUntil(() => children.length == 5);
    expect(children[4].executable, resolved1, reason: 'pinned to its release');
    expect(await manager.swap(), isA<Swapped>());
    expect(
      children[5].executable,
      File('${dir.path}/release-2/server').resolveSymbolicLinksSync(),
    );
  });

  test('the next executable is the launcher path, through its symlinks; '
      'found on the PATH, the same executable again, with a warning', () {
    final log = MemoryHandler();
    final logger = Logger(handlers: [log]);
    final sep = Platform.pathSeparator;
    expect(
      ProcessSupervisor.launcherPath(
        launchedAs: 'current${sep}bin${sep}server',
        resolved: '${sep}srv${sep}release-1${sep}bin${sep}server',
        logger: logger,
      ),
      File('current${sep}bin${sep}server').absolute.path,
    );
    expect(log.records, isEmpty);
    expect(
      ProcessSupervisor.launcherPath(
        launchedAs: 'server',
        resolved: '${sep}srv${sep}release-1${sep}bin${sep}server',
        logger: logger,
      ),
      '${sep}srv${sep}release-1${sep}bin${sep}server',
    );
    expect(log.hasLogged(LogLevel.warning, 'PATH'), isTrue);
  });
}

/// Waits until [done]. Long enough for Windows, which does not refuse a
/// connection to a port that nobody listens on but tries for 2 s: a swap
/// looks at each of its two ports for a second before it starts anything.
Future<void> pumpUntil(bool Function() done, {bool zzGoOn = false}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      if (zzGoOn) {
        return;
      }
      fail('timed out waiting');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

final class _FakeChild implements Process {
  _FakeChild(
    this.pid, {
    required this.executable,
    required this.directory,
    required this.environment,
    this.stubborn = false,
    this.unkillable = false,
    this.deaf = false,
    this.deafened = false,
    this.hears,
  });

  /// Whether no signal ends it.
  final bool unkillable;

  /// Whether what is written to it fails.
  final bool deaf;

  /// Whether that begins when it is told that it takes over.
  final bool deafened;

  /// When it has heard that it takes over; at once without one.
  final Future<void>? hears;

  /// Whether it ignores `SIGTERM`.
  bool stubborn;

  /// Called when it gets a signal.
  void Function()? onKill;

  @override
  final int pid;

  final String executable;

  final String? directory;

  final Map<String, String> environment;

  final List<ProcessSignal> signals = <ProcessSignal>[];

  final Completer<int> _exit = Completer<int>();

  bool get exited => _exit.isCompleted;

  void exit([int code = 0]) {
    if (!_exit.isCompleted) {
      _exit.complete(code);
    }
  }

  @override
  late Future<int> exitCode = _exit.future;

  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  /// What the launcher wrote to it.
  final StringBuffer told = StringBuffer();

  @override
  // ignore: close_sinks
  late final IOSink stdin = _Told(
    told,
    isBroken: () => deaf || deafened && told.toString().contains('taken over'),
    hears: () async =>
        told.toString().contains('taken over') ? await hears : null,
  );

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    onKill?.call();
    if (unkillable || stubborn && signal != ProcessSignal.sigkill) {
      return true;
    }
    exit(signal == ProcessSignal.sigkill ? -9 : 0);
    return true;
  }
}

/// The stdin of a [_FakeChild].
final class _Told implements IOSink {
  _Told(this._told, {required this.isBroken, required this.hears});

  final StringBuffer _told;
  final bool Function() isBroken;
  final Future<void> Function() hears;

  @override
  Future<void> flush() async {
    if (isBroken()) {
      throw const SocketException('Write failed (OS Error: Broken pipe)');
    }
    await hears();
  }

  @override
  Future<void> get done => Future.value();

  @override
  void writeln([Object? object = '']) => _told.writeln(object);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `HTTP_PROXY` in the environment, for the clients of a zone.
final class _Proxied extends HttpOverrides {
  _Proxied(this.proxy);

  final String proxy;

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      proxy;
}

final class _Warnings implements LogHandler {
  _Warnings(this.lines);

  final List<String> lines;

  @override
  void handle(LogRecord record) => lines.add(record.message);

  @override
  Future<void> close() async {}
}
