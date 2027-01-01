import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart' show LogHandler, LogRecord, Logger;
import 'package:daravel/src/server/swap_report.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// `bin/server serve:swap` (#447): how it learns what became of a swap, from
/// the file the launcher writes ([SwapReport]). The signal is a function
/// here, which plays the launcher.
void main() {
  late Directory base;
  late List<int> signalled;
  final reports = <SwapReport>[];

  setUp(() async {
    base = await Directory.systemTemp.createTemp('daravel_swap_report_');
    Directory(p.join(base.path, 'storage')).createSync();
    signalled = [];
  });

  tearDown(() async {
    for (final report in reports) {
      await report.close();
    }
    reports.clear();
    await deleteTempDirectory(base);
  });

  String framework(String name) =>
      p.join(base.path, 'storage', 'framework', name);

  Future<SwapReport> launcher({
    int port = 8000,
    bool swaps = true,
    String program = '',
  }) async {
    final report = await SwapReport.open(
      base.path,
      port: port,
      limit: const Duration(seconds: 20),
      logger: Logger(minimumLevel: .critical),
    );
    reports.add(report!);
    report.serving(hangupSwaps: swaps, program: program);
    return report;
  }

  Future<SwapAnswer> ask({
    void Function()? launcher,
    int? port,
    Duration? timeout,
    String? program,
    String? refused,
  }) => requestSwap(
    [base.path],
    port: port,
    timeout: timeout,
    program: program,
    signal: (pid) {
      signalled.add(pid);
      launcher?.call();
      return refused;
    },
  );

  test('a swap that took over ends with 0 and says what serves', () async {
    final report = await launcher();
    final answer = await ask(
      launcher: () {
        report.swapping();
        Timer(
          const Duration(milliseconds: 300),
          () => report.ended(swapped: true, message: 'release 2 serves'),
        );
      },
    );
    expect(answer, (code: 0, message: 'release 2 serves'));
    expect(signalled, [pid]);
  });

  test('a swap that was rolled back ends with 1 and the reason; the next one '
      'is not taken for it', () async {
    final report = await launcher();
    void outcome({required bool swapped, required String message}) {
      report
        ..swapping()
        ..ended(swapped: swapped, message: message);
    }

    expect(
      await ask(launcher: () => outcome(swapped: false, message: 'no port')),
      (code: 1, message: 'no port'),
    );
    expect(
      await ask(launcher: () => outcome(swapped: true, message: 'serves')),
      (code: 0, message: 'serves'),
    );
  });

  group('a release that asks', () {
    const one = '/srv/app/releases/1/bin/server';
    const two = '/srv/app/releases/2/bin/server';
    const three = '/srv/app/releases/3/bin/server';

    /// Asked by [program], a server that ran [before] runs [now].
    Future<SwapAnswer> outcome({
      required String? program,
      required String before,
      required String now,
    }) async {
      final report = await launcher(program: before);
      return ask(
        program: program,
        launcher: () => report
          ..swapping()
          ..ended(swapped: true, message: 'Swapped.', program: now),
      );
    }

    for (final program in [two, '/srv/app/releases/2/bin/dartisan']) {
      test('by ${p.url.basename(program)} learns with 1 that the server runs '
          'the one before again: the path it was started by does not lead to '
          'this one', () async {
        final answer = await outcome(program: program, before: one, now: one);
        expect(answer.code, 1);
        expect(
          answer.message,
          allOf(
            startsWith('Swapped. '),
            contains('/srv/app/releases/2'),
            contains('current/bin/server'),
          ),
        );
      });
    }

    test('learns the same when both lie in one directory', () async {
      const before = '/srv/app/bin/server-1';
      final answer = await outcome(
        program: '/srv/app/bin/server-2',
        before: before,
        now: before,
      );
      expect(answer.code, 1);
      expect(answer.message, contains('/srv/app/bin/server-2'));
    });

    for (final (program, before, now, what) in [
      (two, one, two, 'serves now'),
      (two, two, two, 'served before too, and reads its .env anew'),
      (
        '/srv/app/releases/2/bin/dartisan',
        two,
        two,
        'served before too, and asks by its dartisan',
      ),
      (
        two,
        '/srv/app/releases/2/bin/dartisan',
        '/srv/app/releases/2/bin/dartisan',
        'is served by its dartisan, before too',
      ),
      (one, one, two, 'is the one before'),
      (null, one, one, 'is not known (dartisan serve:swap)'),
    ]) {
      test('gets 0 when it $what', () async {
        expect(await outcome(program: program, before: before, now: now), (
          code: 0,
          message: 'Swapped.',
        ));
      });
    }

    test('gets 1 when another new one serves, to which the path of the server '
        'leads by now', () async {
      final answer = await outcome(program: three, before: one, now: two);
      expect(answer.code, 1);
      expect(answer.message, allOf(contains(two), contains(three)));
    });
  });

  group('a release that asks, with another swap over before it looks,', () {
    const one = '/srv/app/releases/1/bin/server';
    const two = '/srv/app/releases/2/bin/server';
    const three = '/srv/app/releases/3/bin/server';

    /// Release 2 asks; its swap ends as [first], the one after as [second].
    Future<SwapAnswer> outcome(
      ({bool swapped, String runs}) first,
      ({bool swapped, String runs}) second, {
      String? program = two,
      List<int> left = const [],
    }) async {
      final report = await launcher(program: one);
      return ask(
        program: program,
        launcher: () {
          for (final (:swapped, :runs) in [first, second]) {
            report
              ..swapping()
              ..ended(
                swapped: swapped,
                message: 'Over.',
                program: runs,
                left: left,
              );
          }
        },
      );
    }

    test('gets 1 when that one put a third release there', () async {
      final answer = await outcome(
        (swapped: false, runs: one),
        (swapped: true, runs: three),
      );
      expect(answer.code, 1);
      expect(answer.message, allOf(contains(two), contains(three)));
    });

    test('gets 0 when that one was rolled back to it', () async {
      final answer = await outcome(
        (swapped: true, runs: two),
        (swapped: false, runs: two),
      );
      expect(answer.code, 0);
      expect(answer.message, contains(two));
    });

    for (final runs in [two, three]) {
      test('gets 2 when a process still runs that should not, whether it '
          'serves (${runs == two}) or not', () async {
        final last = (swapped: runs == three, runs: runs);
        final answer = await outcome(
          (swapped: true, runs: two),
          last,
          left: [1000],
        );
        expect(answer.code, 2);
      });
    }

    test('gets 2 when it does not say which it is: nothing tells whether it '
        'serves', () async {
      final answer = await outcome(
        (swapped: false, runs: one),
        (swapped: true, runs: three),
        program: null,
      );
      expect(answer.code, 2);
      expect(answer.message, contains(three));
    });
  });

  test('2 when a process of the release that was rolled back still '
      'runs', () async {
    final report = await launcher();
    expect(
      await ask(
        launcher: () => report
          ..swapping()
          ..ended(swapped: false, message: 'One is left.', left: [1000]),
      ),
      (code: 2, message: 'One is left.'),
    );
  });

  test('2 when the new release has taken over and does not listen any '
      'more', () async {
    final report = await launcher();
    expect(
      await ask(
        launcher: () => report
          ..swapping()
          ..ended(swapped: true, message: 'It is down.', down: [0]),
      ),
      (code: 2, message: 'It is down.'),
    );
  });

  test('two that ask at once learn the outcome of the one swap', () async {
    final report = await launcher();
    var swaps = 0;
    void hangUp() {
      if (swaps++ > 0) {
        return; // Refused by the launcher: one is running.
      }
      report.swapping();
      Timer(
        const Duration(milliseconds: 500),
        () => report.ended(swapped: true, message: 'serves'),
      );
    }

    final answers = await Future.wait([
      ask(launcher: hangUp),
      ask(launcher: hangUp),
    ]);
    // The second may come when the swap runs already: refused, not signalled.
    expect(answers.map((a) => a.code), contains(0));
    for (final answer in answers.where((a) => a.code != 0)) {
      expect(answer.code, 1);
      expect(answer.message, contains('already running'));
    }
  });

  test('2 when the server is told to stop during the swap', () async {
    final report = await launcher();
    final answer = await ask(
      launcher: () => report
        ..swapping()
        ..stopping()
        ..ended(swapped: false, message: 'Swap rolled back: stopping.'),
    );
    expect(answer.code, 2);
    expect(answer.message, contains('is stopping'));
  });

  /// Something in the place of the file the launcher writes first, so that
  /// it cannot write any.
  void fillDisk() =>
      Directory(framework('server-8000.json.tmp/full'))
          .createSync(recursive: true);

  test('the file of a launcher that was killed goes when the next one cannot '
      'write its own, and the port is free again', () async {
    fillDisk();
    File(framework('server-8000.json'))
        .writeAsStringSync(jsonEncode({'pid': 4242, 'id': 'dead'}));
    final log = <String>[];
    final report = await SwapReport.open(
      base.path,
      port: 8000,
      limit: Duration.zero,
      logger: Logger(minimumLevel: .warning, handlers: [_Lines(log)]),
    );
    expect(report, isNull);
    expect(log.single, contains('cannot learn how a swap'));
    expect(File(framework('server-8000.json')).existsSync(), isFalse);
    expect((await ask()).code, 2);
    expect(signalled, isEmpty);
    // Nothing holds the lock any more.
    Directory(framework('server-8000.json.tmp')).deleteSync(recursive: true);
    await launcher();
  });

  test(
    'what cannot be written later leaves no file that says otherwise',
    () async {
      final report = await launcher();
      fillDisk();
      report.swapping();
      expect(File(framework('server-8000.json')).existsSync(), isFalse);
      expect((await ask()).code, 2);
      Directory(framework('server-8000.json.tmp')).deleteSync(recursive: true);
      report.ended(swapped: true, message: 'serves');
      expect((await ask(timeout: const Duration(milliseconds: 1))).code, 2);
      expect(signalled, [pid]);
    },
  );

  test('the file written first is a new one: a link in its place is not '
      'followed', () async {
    final report = await launcher();
    final victim = File(p.join(base.path, 'victim'))..writeAsStringSync('mine');
    final name = framework('server-8000.json.tmp');
    if (Platform.isWindows) {
      // One that needs no privilege, and is written through as well.
      final made = await Process.run('cmd', [
        '/c', 'mklink', '/H', name, victim.path, //
      ]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
    } else {
      Link(name).createSync(victim.path);
    }
    report.swapping();
    expect(victim.readAsStringSync(), 'mine');
    expect((await ask()).message, contains('already running'));
  });

  group('nothing is signalled, and it ends with', () {
    tearDown(() => expect(signalled, isEmpty));

    test('2 while the server stops, whatever ends meanwhile', () async {
      final report = await launcher()
        ..swapping()
        ..stopping()
        ..ended(swapped: false, message: 'Swap rolled back: stopping.');
      final answer = await ask();
      expect(answer.code, 2);
      expect(answer.message, contains('is stopping'));
      await report.close();
    });

    test('2 when the holder of the lock did not write the file', () async {
      await launcher();
      final file = File(framework('server-8000.json'));
      file.writeAsStringSync(
        jsonEncode({
          ...jsonDecode(file.readAsStringSync()) as Map<String, Object?>,
          'pid': 4242,
          'id': '4242-of-another',
        }),
      );
      expect((await ask()).code, 2);
    });

    for (final wrong in [1, 0, -1, -4242]) {
      test('2 when the file names pid $wrong', () async {
        await launcher();
        final file = File(framework('server-8000.json'));
        file.writeAsStringSync(
          jsonEncode({
            ...jsonDecode(file.readAsStringSync()) as Map<String, Object?>,
            'pid': wrong,
          }),
        );
        final answer = await ask();
        expect(answer.code, 2);
        expect(answer.message, contains('pid $wrong'));
      });
    }

    test('2 where no server ever ran', () async {
      final answer = await ask();
      expect(answer.code, 2);
      expect(answer.message, contains(base.path));
      // Asking leaves nothing behind.
      expect(Directory(framework('')).existsSync(), isFalse);
    });

    test('2 after the server has stopped', () async {
      final report = await launcher();
      await report.close();
      expect(File(framework('server-8000.json')).existsSync(), isFalse);
      expect((await ask()).code, 2);
    });

    test('2 when a launcher that was killed left its file, whoever has its '
        'pid now', () async {
      final report = await launcher();
      final left = File(framework('server-8000.json')).readAsStringSync();
      await report.close();
      File(framework('server-8000.json')).writeAsStringSync(left);
      expect((jsonDecode(left) as Map)['pid'], pid);
      expect((await ask()).code, 2);
    });

    test('2 when the launcher runs on another machine', () async {
      await launcher();
      final file = File(framework('server-8000.json'));
      file.writeAsStringSync(
        jsonEncode({
          ...jsonDecode(file.readAsStringSync()) as Map<String, Object?>,
          'host': 'another-machine',
        }),
      );
      final answer = await ask();
      expect(answer.code, 2);
      expect(answer.message, contains('another-machine'));
    });

    test('1 while a swap runs', () async {
      (await launcher()).swapping();
      final answer = await ask();
      expect(answer.code, 1);
      expect(answer.message, contains('a swap is already running'));
    });

    test('1 where the signal would stop the server: in a terminal', () async {
      await launcher(swaps: false);
      final answer = await ask();
      expect(answer.code, 1);
      expect(answer.message, contains('terminal'));
    });

    test('1 while the server starts', () async {
      final report = await SwapReport.open(
        base.path,
        port: 8000,
        limit: Duration.zero,
        logger: Logger(minimumLevel: .critical),
      );
      reports.add(report!);
      final answer = await ask();
      expect(answer.code, 1);
      expect(answer.message, contains('starting'));
    });

    test('64 when several servers run and none is named', () async {
      await launcher();
      await launcher(port: 9000);
      final answer = await ask();
      expect(answer.code, 64);
      expect(answer.message, allOf(contains('8000'), contains('9000')));
    });
  });

  test('the command line tells that serve:swap was asked for', () {
    final line = File(p.join(base.path, 'cmdline'));
    bool lost(List<String> words) {
      line.writeAsStringSync([...words, ''].join('\x00'));
      return swapArgumentLost(commandLine: line.path);
    }

    expect(lost(['/srv/bin/server', 'serve:swap']), isTrue);
    expect(lost(['/dart', 'bin/server.dart', 'serve:swap', '-x']), isTrue);
    expect(lost(['/srv/bin/server']), isFalse);
    expect(lost(['serve:swap']), isFalse);
    expect(swapArgumentLost(commandLine: '${line.path}-none'), isFalse);
  });

  test('--port chooses the server', () async {
    await launcher();
    final other = await launcher(port: 9000);
    final answer = await ask(
      port: 9000,
      launcher: () => other
        ..swapping()
        ..ended(swapped: true, message: '9000 serves'),
    );
    expect(answer, (code: 0, message: '9000 serves'));
  });

  test('a signal that cannot be sent is a refusal', () async {
    await launcher();
    final answer = await ask(refused: 'not allowed');
    expect(answer, (code: 1, message: 'Swap refused: not allowed.'));
  });

  test('2 when the time is up', () async {
    await launcher();
    final answer = await ask(timeout: const Duration(milliseconds: 500));
    expect(answer.code, 2);
    expect(answer.message, contains('0.5s'));
  });

  test('2 when the server ends during the swap', () async {
    final report = await launcher();
    final answer = await ask(
      launcher: () {
        report.swapping();
        unawaited(report.close());
      },
    );
    expect(answer.code, 2);
    expect(answer.message, contains('ended'));
  });

  test('2 when another launcher has started in its place', () async {
    final report = await launcher();
    late final Future<void> replaced;
    final answer = await ask(
      timeout: const Duration(seconds: 10),
      // Between its first look and the next one.
      launcher: () => replaced = Future.delayed(
        const Duration(milliseconds: 30),
        () => report.close().then((_) => launcher()),
      ),
    );
    await replaced;
    expect(answer.code, 2);
    expect(answer.message, contains('ended'));
  });

  test('without storage/, or where another launcher has the port, the server '
      'runs without a report', () async {
    await launcher();
    final log = <String>[];
    final logger = Logger(minimumLevel: .warning, handlers: [_Lines(log)]);
    Future<SwapReport?> open(String path) =>
        SwapReport.open(path, port: 8000, limit: Duration.zero, logger: logger);
    expect(await open(base.path), isNull);
    expect(await open(p.join(base.path, 'none')), isNull);
    expect(log, hasLength(2));
    expect(log, everyElement(contains('serve:swap')));
  });

  test('and nothing is logged for a caller that wants the error', () async {
    final log = <String>[];
    await expectLater(
      SwapReport.open(
        p.join(base.path, 'none'),
        port: 8000,
        limit: Duration.zero,
        logger: Logger(minimumLevel: .warning, handlers: [_Lines(log)]),
        throws: true,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(log, isEmpty);
  });

  test('where another launcher has the port, it is told so instead, if it '
      'asks', () async {
    final first = await launcher();
    final log = <String>[];
    var held = 0;
    Future<SwapReport?> open() => SwapReport.open(
      base.path,
      port: 8000,
      limit: Duration.zero,
      logger: Logger(minimumLevel: .warning, handlers: [_Lines(log)]),
      wait: const Duration(milliseconds: 50),
      onHeld: () => held++,
    );
    expect(await open(), isNull);
    expect(held, 1);
    expect(log, isEmpty);
    await first.close();
    reports.add((await open())!);
    expect(held, 1);
  });

  test('the server with an APP_PORT is found where the directory cannot be '
      'listed', () async {
    await launcher();
    final framework = Directory(p.join(base.path, 'storage', 'framework'));
    void mode(String mode) => Process.runSync('chmod', [mode, framework.path]);
    mode('311');
    addTearDown(() => mode('755'));
    try {
      framework.listSync();
      return markTestSkipped('This user may list it all the same.');
    } on FileSystemException {
      expect((await runningServer(base.path, 8000))?.pid, pid);
    }
  }, testOn: '!windows');

  test('a file whose name is that of no port is no report', () async {
    await launcher();
    final framework = p.join(base.path, 'storage', 'framework');
    File(p.join(framework, 'server-${'9' * 30}.json')).writeAsStringSync('{}');
    expect((await runningServers(base.path)).single.appPort, 8000);
    final answer = await ask(refused: 'not now');
    expect(answer, (code: 1, message: 'Swap refused: not now.'));
  });

  test('the first and the last port have a report, and the numbers beside them '
      'have none', () async {
    for (final port in [0, 1, 65535, 65536]) {
      await launcher(port: port);
    }
    final running = await runningServers(base.path);
    expect(running.map((one) => one.appPort), unorderedEquals([1, 65535]));
  });

  test('the servers that run here tell of themselves, each for its '
      'APP_PORT', () async {
    Future<List<(int, bool, String)>> running() async => [
      for (final one in await runningServers(base.path))
        (one.appPort, one.stops, one.ports.join(' ')),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    expect(await runningServers(p.join(base.path, 'none')), isEmpty);
    expect(await running(), isEmpty);
    final report = await launcher();
    expect(await running(), [(8000, false, '')]);
    report.serving(hangupSwaps: true, ports: [8004, 8005]);
    expect((await runningServers(base.path)).single.pid, pid);
    final (:appPort, pid: _, :stops, :ports) = (await runningServer(
      base.path,
      8000,
    ))!;
    expect((appPort, stops), (8000, false));
    expect(ports, [8004, 8005]);
    expect(await runningServer(base.path, 9000), isNull);
    final other = await launcher(port: 9000);
    expect(await running(), [(8000, false, '8004 8005'), (9000, false, '')]);
    report.swapping();
    expect((await running()).first, (8000, false, '8004 8005'));
    report.stopping();
    expect((await running()).first, (8000, true, '8004 8005'));

    // One that was killed leaves its report behind.
    final file = File(
      p.join(base.path, 'storage', 'framework', 'server-8000.json'),
    );
    final left = file.readAsStringSync();
    await report.close();
    file.writeAsStringSync(left);
    expect(await running(), [(9000, false, '')]);
    await other.close();
    expect(await running(), isEmpty);
  });
}

final class _Lines implements LogHandler {
  _Lines(this.lines);

  final List<String> lines;

  @override
  void handle(LogRecord record) => lines.add(record.message);

  @override
  Future<void> close() async {}
}
