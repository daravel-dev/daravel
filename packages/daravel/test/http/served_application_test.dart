import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart'
    show HashConfig, planServerSizing, usableMemory, usableProcessors;
import 'package:test/test.dart';

import 'support/raw_exchange.dart';
import 'support/write_outcome_process.dart';

/// An application served the way a project serves it: by
/// `Application.serveWith` from the `main` of a process of its own
/// (support/served_app_server.dart). What its metrics and its log say is
/// read from outside, as an operator reads them.

/// The ceiling of every wait for something that must happen.
const Duration ceiling = Duration(seconds: 20);

const String script = 'test/http/support/served_app_server.dart';

/// The records the server logged (JSON lines on its output).
List<Map<String, Object?>> records(ServerProcess server) => [
  for (final line in linesWritten(
    server.output,
    // The argument is the number of isolates, one without it.
    repeats:
        Platform.isWindows &&
        Platform.version.startsWith('3.14.') &&
        server.arguments.isNotEmpty,
  ))
    if (line.startsWith('{')) jsonDecode(line) as Map<String, Object?>,
];

/// Waits until [server] has logged [count] records that [match].
Future<List<Map<String, Object?>>> logged(
  ServerProcess server,
  bool Function(Map<String, Object?> record) match, {
  int count = 1,
}) async {
  final deadline = DateTime.now().add(ceiling);
  while (true) {
    final found = records(server).where(match).toList();
    if (found.length >= count) {
      return found;
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('the server did not log it; it logged: ${server.output}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<String> metrics(int port) async =>
    utf8.decode((await exchange(port, 'GET /metrics')).body);

/// The workers that answer the next requests of [server], until [count]
/// of them did.
Future<Set<String>> answering(ServerProcess server, [int count = 2]) async {
  final workers = <String>{};
  final deadline = DateTime.now().add(ceiling);
  while (workers.length < count && DateTime.now().isBefore(deadline)) {
    try {
      final answer = await exchange(
        server.port,
        'GET /ok',
        ceiling: const Duration(seconds: 2),
      );
      if (answer.status == 200) {
        workers.add(utf8.decode(answer.body));
      }
    } on Object {
      // A worker that is starting.
    }
  }
  return workers;
}

/// What was logged of the workers of [server], without the port, sorted.
List<String> workerLines(ServerProcess server) => [
  for (final record in records(server))
    if ('${record['message']}'.startsWith('Worker '))
      '${record['message']}'.replaceAll(RegExp(r' on port \d+$'), ''),
]..sort();

/// A port whose next one is free too, below every ephemeral range, for
/// the two processes of APP_PROCESSES.
Future<int> _freePair() async {
  final random = Random();
  while (true) {
    final port = 20000 + random.nextInt(12000);
    ServerSocket? first;
    try {
      first = await ServerSocket.bind('127.0.0.1', port);
      final second = await ServerSocket.bind('127.0.0.1', port + 1);
      await second.close();
      return port;
    } on SocketException {
      // Taken: try another pair.
    } finally {
      await first?.close();
    }
  }
}

void main() {
  test('a log line that arrives twice counts once where a write can repeat, '
      'and twice elsewhere', () {
    const first = '{"time":"2026-12-16T16:11:03.187593Z","message":"a"}';
    const second = '{"time":"2026-12-16T16:11:03.187594Z","message":"a"}';
    const lines = ['text', first, second, first, 'text'];
    expect(linesWritten(lines, repeats: true), ['text', first, second, 'text']);
    expect(linesWritten(lines, repeats: false), lines);
  });

  group('one isolate:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
      );
    });

    tearDownAll(() async => process?.dispose());

    test('a response that cannot be written whole is counted in /metrics '
        'and logged once, and the server answers the next request', () async {
      final answer = await exchange(
        server.port,
        'GET /short',
        untilClosed: true,
      );
      expect(answer.timedOut, isFalse, reason: '$answer');
      expect(answer.closed, isTrue);
      final warnings = await logged(
        server,
        (record) =>
            '${record['message']}'.startsWith('Failed to write response'),
      );
      expect(warnings, hasLength(1));
      expect(warnings.single['level'], 'warning');
      expect(
        await metrics(server.port),
        contains('http_response_write_failures_total{worker="main"} 1'),
      );
      final next = await exchange(server.port, 'GET /ok');
      expect(utf8.decode(next.body), 'ok main');
    });

    test("an error the server's zone is handed is logged once at error "
        'level and counted in /metrics, and the server answers the next '
        'request', () async {
      expect((await exchange(server.port, 'GET /__inject')).status, 200);
      final errors = await logged(
        server,
        (record) => '${record['message']}'.startsWith('Uncaught error in'),
      );
      expect(errors, hasLength(1));
      expect(errors.single['level'], 'error');
      expect(
        errors.single['message'],
        "Uncaught error in the server's zone: StateError: Bad state: "
        'handed to the server',
      );
      expect(errors.single['trace'], isNotNull);
      expect(
        await metrics(server.port),
        contains('http_server_uncaught_errors_total{worker="main"} 1'),
      );
      final next = await exchange(server.port, 'GET /ok');
      expect(utf8.decode(next.body), 'ok main');
    });

    test('an error of a request that nothing awaited is reported by its '
        "request, not by the server's zone", () async {
      expect((await exchange(server.port, 'GET /fails-later')).status, 200);
      final reported = await logged(
        server,
        (record) => '${record['message']}'.startsWith(
          'Uncaught asynchronous error in request ',
        ),
      );
      expect(reported, hasLength(1));
      expect(reported.single['level'], 'error');
      // Still one: the server's zone was not handed this one.
      expect(
        await metrics(server.port),
        contains('http_server_uncaught_errors_total{worker="main"} 1'),
      );
    });

    test('nothing is said about isolates waiting for each other: the '
        'HTTP isolate, its 8 hashing isolates and its Concurrency workers '
        'are within what the VM runs at a time', () {
      expect(
        records(server)
            .where((record) => '${record['message']}'.startsWith('Up to ')),
        isEmpty,
      );
    });

    test('the server stops when told, with code 0 and an empty error '
        'output', () async {
      expect(server.running, isTrue, reason: '${server.errorOutput}');
      expect((await exchange(server.port, 'GET /__stop')).status, 200);
      expect(await server.ended(), 0, reason: '${server.errorOutput}');
      expect('${server.errorOutput}', isEmpty);
    });
  });

  group('two isolates outside production:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['2'],
        environment: {'SERVED_ENV': 'local'},
      );
    });

    tearDownAll(() async => process?.dispose());

    test('nothing is said about isolates waiting for each other', () async {
      expect(await answering(server), hasLength(2));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        records(server)
            .where((record) => '${record['message']}'.startsWith('Up to ')),
        isEmpty,
      );
    });
  });

  group('two isolates, a VM started with --new_gen_semi_max_size and an '
      'embedded scheduler:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['2'],
        vmArguments: ['--new_gen_semi_max_size=16'],
        environment: {'SERVED_EMBED_SCHEDULER': 'true'},
      );
    });

    tearDownAll(() async => process?.dispose());

    test('the warning counts the embedded isolate, and holds the count '
        'against what this VM runs at a time', () async {
      expect(await answering(server), hasLength(2));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final said = [
        for (final record in records(server))
          if ('${record['message']}'.startsWith('Up to ')) record,
      ];
      expect(said, hasLength(1), reason: '$said');
      expect(
        said.single['message'],
        allOf([
          matches(
            RegExp(r'^Up to (22|24|26|28) isolates of one server process '),
          ),
          contains('; the main isolate; 1 embedded isolate)'),
          contains(
            'the Dart VM runs 8 at a time with this --new_gen_semi_max_size',
          ),
        ]),
      );
    });
  });

  group('two isolates given by serveWith, HASH_CONCURRENCY unset:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['2'],
        environment: {'SERVED_HASH_CONCURRENCY': '0'},
      );
    });

    tearDownAll(() async => process?.dispose());

    test('the default counts both HTTP isolates, in each worker and in the '
        'warning, so no warning on any machine', () async {
      expect(await answering(server), hasLength(2));
      // What the default is here: Concurrency.maxWorkers is the smaller of
      // the processors and 4, and the VM runs 16 at a time.
      final processors = usableProcessors;
      final hashing = HashConfig.defaultConcurrency(
        processors: processors,
        budget: 16,
        isolates: 2,
        concurrency: min(processors, 4),
      );
      final said = <String>{};
      final deadline = DateTime.now().add(ceiling);
      while (said.length < 2 && DateTime.now().isBefore(deadline)) {
        final answer = await exchange(server.port, 'GET /hashing');
        expect(answer.status, 200, reason: '$answer');
        said.add(utf8.decode(answer.body));
      }
      expect(said, {
        '$hashing 2 0 daravel-worker-0',
        '$hashing 2 0 daravel-worker-1',
      });
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect([
        for (final record in records(server))
          if ('${record['message']}'.startsWith('Up to ')) record,
      ], isEmpty);
    });
  });

  group('embedWorkers: [] given by serveWith, as reverb:start gives it:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        environment: {
          'SERVED_HASH_CONCURRENCY': '0',
          'SERVED_NO_EMBED_WORKERS': 'true',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test(
      'the workers the environment names are not counted: none runs',
      () async {
        final processors = usableProcessors;
        final hashing = HashConfig.defaultConcurrency(
          processors: processors,
          budget: 16,
          isolates: 1,
          concurrency: min(processors, 4),
        );
        final answer = await exchange(server.port, 'GET /hashing');
        expect(answer.status, 200, reason: '$answer');
        expect(utf8.decode(answer.body), startsWith('$hashing 1 0 '));
      },
    );
  });

  group('two isolates:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['2'],
      );
    });

    tearDownAll(() async => process?.dispose());

    test('a warning at the start, once, says that more isolates can be '
        'busy at once than the VM runs at a time', () async {
      // Both workers serve: whatever the start logs has been written.
      expect(await answering(server), hasLength(2));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final said = [
        for (final record in records(server))
          if ('${record['message']}'.startsWith('Up to ')) record,
      ];
      expect(said, hasLength(1), reason: '$said');
      expect(said.single['level'], 'warning');
      expect(
        said.single['message'],
        allOf([
          matches(
            RegExp(r'^Up to (21|23|25|27) isolates of one server process '),
          ),
          contains('2 HTTP isolates (APP_ISOLATES), each with up to 8 hashing'),
          contains('the Dart VM runs 16 at a time with its default flags'),
        ]),
      );
    });

    test("errors a worker's server zone is handed are counted by that "
        'worker and logged, and both workers answer afterwards', () async {
      const handed = 8;
      for (var i = 0; i < handed; i++) {
        final answer = await exchange(server.port, 'GET /__inject');
        expect(answer.status, 200, reason: '$answer');
      }
      // Each is counted, by the worker it was handed to.
      final counter = RegExp(
        r'http_server_uncaught_errors_total\{[^}]*\} (\d+)',
      );
      final deadline = DateTime.now().add(ceiling);
      while (true) {
        final text = await metrics(server.port);
        final counted = counter
            .allMatches(text)
            .fold(0, (sum, match) => sum + int.parse(match[1]!));
        if (counted == handed) {
          break;
        }
        if (DateTime.now().isAfter(deadline)) {
          fail('$counted of $handed were counted: $text');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      // Logged, by each worker a line a second at most.
      final errors = await logged(
        server,
        (record) => '${record['message']}'.startsWith('Uncaught error in'),
      );
      expect(errors.length, inInclusiveRange(1, handed));
      expect(await answering(server), {
        'ok daravel-worker-0',
        'ok daravel-worker-1',
      });
      expect(server.running, isTrue, reason: '${server.errorOutput}');
      // Each worker became ready once, and the supervisor saw none end.
      expect(workerLines(server), ['Worker 0 ready', 'Worker 1 ready']);
    });

    test("a StackOverflowError a worker's server zone is handed ends that "
        'worker, the supervisor starts it again, and requests are answered '
        'afterwards', () async {
      // The worker may be gone before its answer is.
      await exchange(
        server.port,
        'GET /__inject?kind=stack-overflow',
        ceiling: const Duration(seconds: 2),
      ).then<void>((_) {}, onError: (Object _) {});
      await logged(
        server,
        (record) => '${record['message']}'.contains('respawning in'),
      );
      // Ready a third time: the one that was started again.
      final deadline = DateTime.now().add(ceiling);
      while (workerLines(server)
              .where((line) => line.endsWith(' ready'))
              .length <
          3) {
        if (DateTime.now().isAfter(deadline)) {
          fail('no worker became ready again: ${server.output}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(await answering(server, 1), isNotEmpty);
      expect(server.running, isTrue, reason: '${server.errorOutput}');
    });
  });

  test('an Exception the server\'s zone is handed leaves the process '
      'serving; a StackOverflowError ends it, with a code that is not 0 and '
      'the error on its error output', () async {
    final server = await ServerProcess.start(script: script, givenPort: true);
    addTearDown(server.dispose);
    final kept = await exchange(server.port, 'GET /__inject?kind=exception');
    expect(kept.status, 200);
    final line = await logged(
      server,
      (record) => '${record['message']}'.startsWith('Uncaught error in'),
    );
    expect(
      line.single['message'],
      "Uncaught error in the server's zone: FormatException: handed to the "
      'server',
    );
    expect(
      utf8.decode((await exchange(server.port, 'GET /ok')).body),
      'ok main',
    );
    expect(server.running, isTrue, reason: '${server.errorOutput}');
    // The process may be gone before its answer is.
    await exchange(
      server.port,
      'GET /__inject?kind=stack-overflow',
    ).then<void>((_) {}, onError: (Object _) {});
    expect(await server.ended(), isNot(0));
    expect('${server.errorOutput}', contains('Stack Overflow'));
  });

  test('a port that is taken ends the process as a failure to bind does: '
      'with code 255 and the error on its error output', () async {
    final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(taken.close);
    await expectLater(
      ServerProcess.start(script: script, onPort: taken.port),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('ended with 255'), contains('SocketException')),
        ),
      ),
    );
    // It compiles the server and starts it, which waits 120 s each.
  }, timeout: const Timeout(Duration(minutes: 5)));

  group('DB_POOL_SIZE=auto with five isolates on PostgreSQL:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['5'],
        environment: {'SERVED_DB_CONNECTION': 'pgsql', 'DB_POOL_SIZE': 'auto'},
      );
    });

    tearDownAll(() async => process?.dispose());

    test('every worker has the pool its server sized, and the server says '
        'so', () async {
      final said = <String>{};
      final deadline = DateTime.now().add(ceiling);
      while (said.length < 5 && DateTime.now().isBefore(deadline)) {
        final answer = await exchange(server.port, 'GET /sizing');
        expect(answer.status, 200, reason: '$answer');
        said.add(utf8.decode(answer.body));
      }
      expect(said, {for (var i = 0; i < 5; i++) '5 8 daravel-worker-$i'});
      await logged(
        server,
        (record) =>
            record['message'] ==
            'DB_POOL_SIZE=auto: 8 each for 5 HTTP isolates, 40 connections '
                'at most.',
      );
    });
  });

  group('APP_ISOLATES=auto:2 in the environment:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['env'],
        environment: {
          'SERVED_DB_CONNECTION': 'pgsql',
          'SERVED_HASH_CONCURRENCY': '0',
          'APP_ISOLATES': 'auto:2',
          // Shared by the isolates: auto is not held to 1 for it.
          'CACHE_STORE': 'process',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test('the server runs the isolates of its plan', () async {
      final plan = planServerSizing(
        isolates: 'auto:2',
        pool: null,
        server: true,
        processors: usableProcessors,
        memory: usableMemory,
        budget: 16,
      );
      final isolates = plan.isolates!;
      final said = <String>{};
      final deadline = DateTime.now().add(ceiling);
      while (said.length < isolates && DateTime.now().isBefore(deadline)) {
        final answer = await exchange(server.port, 'GET /sizing');
        expect(answer.status, 200, reason: '$answer');
        said.add(utf8.decode(answer.body));
      }
      expect(said, {
        for (var i = 0; i < isolates; i++)
          '$isolates ${plan.pool} '
              '${isolates == 1 ? 'main' : 'daravel-worker-$i'}',
      });
      await logged(server, (record) => record['message'] == plan.describe());
    });
  });

  group('APP_ISOLATES unset:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['env'],
        environment: {
          'SERVED_DB_CONNECTION': 'pgsql',
          'SERVED_HASH_CONCURRENCY': '0',
          'CACHE_STORE': 'process',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test('the server runs the isolates of auto, and says it is the '
        'default', () async {
      final plan = planServerSizing(
        isolates: null,
        pool: null,
        server: true,
        processors: usableProcessors,
        memory: usableMemory,
        budget: 16,
      );
      final isolates = plan.isolates!;
      final said = <String>{};
      final deadline = DateTime.now().add(ceiling);
      while (said.length < isolates && DateTime.now().isBefore(deadline)) {
        final answer = await exchange(server.port, 'GET /sizing');
        expect(answer.status, 200, reason: '$answer');
        said.add(utf8.decode(answer.body));
      }
      expect(said, {
        for (var i = 0; i < isolates; i++)
          '$isolates ${plan.pool} '
              '${isolates == 1 ? 'main' : 'daravel-worker-$i'}',
      });
      final line = plan.describe()!;
      expect(line, startsWith('APP_ISOLATES=auto (the default): '));
      await logged(server, (record) => record['message'] == line);
    });
  });

  group(
    'APP_ISOLATES unset with a store of one isolate that only the booted '
    'application shows:',
    () {
      ServerProcess? process;
      late ServerProcess server;

      setUpAll(() async {
        server = process = await ServerProcess.start(
          script: script,
          givenPort: true,
          arguments: ['env'],
          environment: {
            'SERVED_DB_CONNECTION': 'pgsql',
            'SERVED_HASH_CONCURRENCY': '0',
            'CACHE_STORE': 'local',
          },
        );
      });

      tearDownAll(() async => process?.dispose());

      test('the server holds itself to one isolate after its one boot, and '
          'says why', () async {
        final plan = planServerSizing(
          isolates: null,
          pool: null,
          server: true,
          processors: usableProcessors,
          memory: usableMemory,
          budget: 16,
        );
        await logged(
          server,
          (record) =>
              record['message'] ==
              'APP_ISOLATES=auto (the default): 1 HTTP isolate '
                  '(CACHE_STORE=local keeps its state in each isolate; '
                  'seen once booted, so the database pool and hashing '
                  'were sized for ${plan.isolates}). Database pool: '
                  '${plan.pool} each, ${plan.pool} connections at most.',
        );
        // Its providers booted once.
        expect(
          records(
            server,
          ).where((record) => record['message'] == 'provider booted in main'),
          hasLength(1),
        );
        expect(
          utf8.decode((await exchange(server.port, 'GET /sizing')).body),
          // The environment of the main isolate keeps the number it
          // booted with, as the line says.
          '${plan.isolates} ${plan.pool} main',
        );
        // Neither the advice for several isolates nor that for one: the
        // line says why.
        expect(
          records(server).where(
            (record) =>
                '${record['message']}'.contains('CACHE_STORE=local is kept') ||
                '${record['message']}'.startsWith('APP_ISOLATES=1 on'),
          ),
          isEmpty,
        );
      });
    },
    skip:
        planServerSizing(
              isolates: null,
              pool: null,
              server: true,
              processors: usableProcessors,
              memory: usableMemory,
              budget: 16,
            ).isolates ==
            1
        ? 'auto is one isolate here anyway'
        : null,
  );

  group(
    'APP_ISOLATES unset with a default connection of SQLite in memory that '
    'only the booted application shows:',
    () {
      ServerProcess? process;
      late ServerProcess server;

      setUpAll(() async {
        server = process = await ServerProcess.start(
          script: script,
          givenPort: true,
          arguments: ['env'],
          environment: {
            'SERVED_DB_CONNECTION': 'tenant',
            'SERVED_HASH_CONCURRENCY': '0',
            'CACHE_STORE': 'process',
          },
        );
      });

      tearDownAll(() async => process?.dispose());

      test('the server starts, held to one isolate after its one boot, and '
          'says why', () async {
        final answer = await exchange(server.port, 'GET /ok');
        expect(answer.status, 200, reason: '$answer');
        expect(utf8.decode(answer.body), 'ok main');
        await logged(
          server,
          (record) => '${record['message']}'.startsWith(
            'APP_ISOLATES=auto (the default): 1 HTTP isolate (SQLite: one '
            'isolate writes; seen once booted, so the database pool and '
            'hashing were sized for ',
          ),
        );
      });
    },
    skip:
        planServerSizing(
              isolates: null,
              pool: null,
              server: true,
              processors: usableProcessors,
              memory: usableMemory,
              budget: 16,
            ).isolates ==
            1
        ? 'auto is one isolate here anyway'
        : null,
  );

  group('APP_ISOLATES=auto with two processes given by serveWith:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        onPort: await _freePair(),
        arguments: ['env'],
        environment: {
          'SERVED_DB_CONNECTION': 'pgsql',
          'SERVED_HASH_CONCURRENCY': '0',
          'SERVED_PROCESSES': '2',
          'SERVED_EMPTY_POOL': 'true',
          // Two embedded isolates in each process: a pool below 10 on any
          // number of processors.
          'SERVED_EMBED_PROBE': 'true',
          'SERVED_EMBED_SCHEDULER': 'true',
          'SERVED_CHILD_CONFLICT': 'true',
          'APP_ISOLATES': 'auto',
          // The process cache of each process is its own; nothing here
          // shares state.
          'CACHE_STORE': 'process',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test('the processes share the processors, and a child is handed the '
        'numbers', () async {
      final plan = planServerSizing(
        isolates: 'auto',
        pool: null,
        server: true,
        processes: 2,
        embedded: 2,
        processors: usableProcessors,
        memory: usableMemory,
        budget: 16,
      );
      await logged(server, (record) => record['message'] == plan.describe());
      // Each child, on its own port, runs what its parent sized: its own
      // withEnv and arguments name other numbers (SERVED_CHILD_CONFLICT),
      // and DB_POOL_SIZE= in its withEnv hides what its parent's
      // environment says. So does one started again.
      final expected = '${plan.isolates} ${plan.pool} true probe';
      Future<String> topology(int port, {String? not}) async {
        final deadline = DateTime.now().add(ceiling);
        while (true) {
          try {
            final answer = await exchange(port, 'GET /topology');
            if (answer.status == 200) {
              final [numbers, pid, _] = utf8.decode(answer.body).split('|');
              expect(numbers, expected);
              if (pid != not) {
                return pid;
              }
            }
          } on TestFailure {
            rethrow;
          } on Object {
            // A child that is starting.
          }
          if (DateTime.now().isAfter(deadline)) {
            fail('the process on port $port did not answer');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      final first = await topology(server.port);
      await topology(server.port + 1);
      // As many HTTP isolates serve as were sized, not as its arguments
      // name.
      final serving = <String>{};
      final deadline = DateTime.now().add(ceiling);
      while (serving.length < plan.isolates!) {
        try {
          final answer = await exchange(server.port, 'GET /topology');
          if (answer.status == 200) {
            serving.add(utf8.decode(answer.body).split('|').last);
          }
        } on Object {
          // A connection the server dropped: ask again.
        }
        if (DateTime.now().isAfter(deadline)) {
          fail('${serving.length} of ${plan.isolates} isolates answered');
        }
      }
      await exchange(server.port, 'GET /exit-process');
      await topology(server.port, not: first);
    });
  });

  group('numbers given to two processes:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        onPort: await _freePair(),
        arguments: ['env'],
        environment: {
          'SERVED_DB_CONNECTION': 'pgsql',
          'SERVED_PROCESSES': '2',
          'SERVED_CHILD_CONFLICT': 'true',
          'APP_ISOLATES': '2',
          // As .env may write it: handed as 6.
          'DB_POOL_SIZE': '06',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test('a child runs its parent\'s, as with auto, over its own withEnv, '
        'and so do its HTTP workers', () async {
      for (final port in [server.port, server.port + 1]) {
        final serving = <String>{};
        final deadline = DateTime.now().add(ceiling);
        while (serving.length < 2) {
          try {
            final answer = await exchange(port, 'GET /topology');
            if (answer.status == 200) {
              final [numbers, _, isolate] = utf8.decode(answer.body).split('|');
              expect(numbers, '2 6 false ');
              serving.add(isolate);
            }
          } on TestFailure {
            rethrow;
          } on Object {
            // A child that is starting.
          }
          if (DateTime.now().isAfter(deadline)) {
            fail('on port $port, only $serving answered');
          }
        }
        expect(serving, {'daravel-worker-0', 'daravel-worker-1'});
      }
    });
  });

  group('numbers given to one process:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['env'],
        environment: {
          'SERVED_DB_CONNECTION': 'pgsql',
          'SERVED_WORKER_CONFLICT': 'true',
          'SERVED_EMBED_PROBE': 'true',
          'APP_ISOLATES': '2',
          // Kept in each isolate: the server warns.
          'CACHE_STORE': 'memory',
          // As .env may write it: handed as 6.
          'DB_POOL_SIZE': '06',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test('its HTTP workers and embedded isolates run its pool, over their '
        'own withEnv', () async {
      await logged(
        server,
        (record) => record['message'] == 'embedded sizing 2 6',
      );
      // CACHE_STORE=memory, set above.
      await logged(
        server,
        (record) =>
            record['level'] == 'warning' &&
            (record['message'] as String).startsWith(
              'With 2 HTTP isolates, CACHE_STORE=memory is kept in each',
            ),
      );
      final serving = <String>{};
      final deadline = DateTime.now().add(ceiling);
      while (serving.length < 2) {
        try {
          final answer = await exchange(server.port, 'GET /topology');
          if (answer.status == 200) {
            final [numbers, _, isolate] = utf8.decode(answer.body).split('|');
            expect(numbers, startsWith('2 6 '));
            serving.add(isolate);
          }
        } on TestFailure {
          rethrow;
        } on Object {
          // Starting.
        }
        if (DateTime.now().isAfter(deadline)) {
          fail('only $serving answered');
        }
      }
      expect(serving, {'daravel-worker-0', 'daravel-worker-1'});
    });
  });

  group('isolates: -1 for two processes:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        onPort: await _freePair(),
        arguments: ['-1'],
        environment: {
          'SERVED_DB_CONNECTION': 'pgsql',
          'SERVED_PROCESSES': '2',
          'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test('each child serves in its process', () async {
      for (final port in [server.port, server.port + 1]) {
        final deadline = DateTime.now().add(ceiling);
        while (true) {
          try {
            final answer = await exchange(port, 'GET /topology');
            if (answer.status == 200) {
              final [numbers, _, isolate] = utf8.decode(answer.body).split('|');
              expect(numbers, startsWith('1 10 '));
              expect(isolate, 'main');
              break;
            }
          } on TestFailure {
            rethrow;
          } on Object {
            // A child that is starting.
          }
          if (DateTime.now().isAfter(deadline)) {
            fail('the process on port $port did not answer');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    });
  });

  group('an embedded worker with --isolates over APP_ISOLATES=auto:1:', () {
    ServerProcess? process;
    late ServerProcess server;

    setUpAll(() async {
      server = process = await ServerProcess.start(
        script: script,
        givenPort: true,
        arguments: ['5'],
        environment: {
          'SERVED_DB_CONNECTION': 'pgsql',
          'SERVED_EMBED_PROBE': 'true',
          'APP_ISOLATES': 'auto:1',
          'DB_POOL_SIZE': 'auto',
        },
      );
    });

    tearDownAll(() async => process?.dispose());

    test('is handed the isolates the server runs and their pool', () async {
      await logged(
        server,
        (record) => record['message'] == 'embedded sizing 5 6',
      );
    });
  });
}
