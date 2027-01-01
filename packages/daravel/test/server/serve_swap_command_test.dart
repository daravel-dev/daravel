import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/compiled_program.dart';
import '../support/side_by_side.dart';
import '../support/temp_directory.dart';
import 'support/free_port.dart';

/// `bin/server serve:swap` (#447) with real processes: a server as `dartisan
/// new` makes it, and the same program asked to swap it. The swap itself needs
/// SIGHUP, so on Windows only what comes before the signal is seen here;
/// swap_report_test.dart has the rest without one.
void main() {
  final built = Directory.systemTemp.createTempSync('daravel_swap_built_');
  setUpAll(() async {
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'swap_command_server.dart'),
      built,
    );
  });
  tearDownAll(() => deleteTempDirectory(built));

  sideBySide('a server and serve:swap', atOnce: 4, commands);
}

/// The server's program, compiled once for all the cases.
late final String program;

void commands(Cases cases) {
  final Cases(:test, :long, :group, :setUp) = cases;
  late Directory directory;
  late int port;
  late Map<String, String> environment;
  final output = StringBuffer();

  void release(String version) =>
      File(p.join(directory.path, 'version')).writeAsStringSync(version);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('daravel_swap_command_');
    addTearDown(() => deleteTempDirectory(directory));
    release('1');
    Directory(p.join(directory.path, 'storage')).createSync();
    port = await freePort(4);
    environment = {
      'SERVED_DIRECTORY': directory.path,
      'APP_PORT': '$port',
      'APP_ISOLATES': '1',
    };
  });

  /// Starts the server, which writes to [to] and is killed after the test. The
  /// second one is over when all that it wrote is there.
  Future<(Process, Future<void>)> start(
    Map<String, String> settings,
    StringBuffer to,
  ) async {
    final server = await Process.start(
      Platform.resolvedExecutable,
      [program],
      environment: {...environment, ...settings},
    );
    final written = [
      for (final stream in [server.stdout, server.stderr])
        stream.transform(utf8.decoder).forEach(to.write),
    ].wait;
    addTearDown(() async {
      server.kill(ProcessSignal.sigkill);
      await server.exitCode.timeout(const Duration(seconds: 20));
    });
    return (server, written);
  }

  /// Starts the server where it is to fail, and returns what it says.
  Future<String> refused(Map<String, String> settings) async {
    final said = StringBuffer();
    final (server, written) = await start(settings, said);
    // Its last words may come after its end.
    final code = await written
        .then((_) => server.exitCode)
        .timeout(
          const Duration(minutes: 1),
          onTimeout: () => fail('It serves:\n$said'),
        );
    expect(code, isNot(0), reason: '$said');
    return '$said';
  }

  Future<Process> serve(
    Map<String, String> settings, {
    String until = 'Proxy upstream',
  }) async {
    final (server, _) = await start(settings, output);
    int? code;
    unawaited(server.exitCode.then((value) => code = value));
    final waited = Stopwatch()..start();
    while (!'$output'.contains(until)) {
      if (code != null || waited.elapsed > const Duration(minutes: 2)) {
        fail('no "$until", exit code $code:\n$output');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return server;
  }

  Future<void> until(Future<bool> Function() isSo) async {
    final waited = Stopwatch()..start();
    while (!await isSo()) {
      if (waited.elapsed > const Duration(minutes: 1)) {
        fail('It does not come to that:\n$output');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<ProcessResult> swap([List<String> options = const []]) => Process.run(
    Platform.resolvedExecutable,
    [program, 'serve:swap', ...options],
    environment: environment,
  );

  Future<Object?> served(
    int port, [
    String what = 'version',
    String path = '/version',
  ]) async {
    final client = HttpClient();
    try {
      final request = await client.get('127.0.0.1', port, path);
      final response = await request.close();
      final body = await utf8.decodeStream(response);
      return (jsonDecode(body) as Map<String, Object?>)[what];
    } finally {
      client.close(force: true);
    }
  }

  test('where no server runs it ends with 2, and with 64 for an option it '
      'does not know', () async {
    final none = await swap();
    expect(none.exitCode, 2, reason: '${none.stdout}${none.stderr}');
    expect('${none.stderr}'.trim().split('\n'), hasLength(1));
    final unknown = await swap(['--prot=1']);
    expect(unknown.exitCode, 64);
    expect('${unknown.stderr}', contains('--prot'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test(
    'a program that does not hand its arguments on starts no second server',
    () async {
      final lost = await Process.run(
        Platform.resolvedExecutable,
        [program, 'serve:swap'],
        environment: {...environment, 'SERVED_WITHOUT_ARGUMENTS': '1'},
      );
      expect(lost.exitCode, 64, reason: '${lost.stdout}${lost.stderr}');
      expect('${lost.stderr}', contains('arguments: arguments'));
    },
    testOn: 'linux',
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test('SERVER_SWAP=true leaves a server alone whose code says how many '
      'processes it runs', () async {
    await serve({
      'SERVER_SWAP': 'true',
      'SERVED_PROCESSES': '1',
    }, until: 'listening on');
    expect('$output', isNot(contains('Proxy upstream')));
    expect(await served(port), '1');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a storage directory that is away at the start is looked for again, '
      'with one warning', () async {
    final storage = Directory(p.join(directory.path, 'storage'))..deleteSync();
    await serve(const {
      'SERVER_SWAP': 'true',
      'CACHE_STORE': 'process',
    }, until: 'asked for again every minute');
    expect('$output', contains('There is no storage directory'));
    expect('serve:swap'.allMatches('$output'), hasLength(1));
    expect(storage.existsSync(), isFalse);
  }, timeout: const Timeout(Duration(minutes: 3)));

  group('a second server on the port', () {
    const settings = {'SERVER_SWAP': 'true', 'CACHE_STORE': 'process'};

    test('ends and names the one that serves there', () async {
      await serve(settings);
      // Not that of `dart`, which on Windows starts the program as its child.
      final report = jsonDecode(
        File(
          p.join(directory.path, 'storage', 'framework', 'server-$port.json'),
        ).readAsStringSync(),
      );
      final {'pid': Object? pid} = report as Map<String, Object?>;
      expect(
        await refused(settings),
        allOf(contains('pid $pid '), contains('port $port')),
      );
      expect(await served(port), '1');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test(
      'ends as well where the first serves on its other port since a '
      'swap',
      () async {
        await serve(settings);
        release('2');
        final swapped = await swap();
        expect(swapped.exitCode, 0, reason: '${swapped.stderr}\n$output');
        expect(await refused(settings), contains('serves on port ${port + 1}'));
        expect(await served(port + 1), '2');
      },
      testOn: '!windows', // It has no SIGHUP.
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test('ends as well while the process of the first is started '
        'again', () async {
      await serve(settings);
      // The next process of it does not listen before this file is gone.
      final held = File(p.join(directory.path, 'held'))..createSync();
      addTearDown(() {
        if (held.existsSync()) held.deleteSync();
      });
      Process.killPid(await served(port, 'pid') as int, ProcessSignal.sigkill);
      Future<bool> listens() =>
          served(port).then((_) => true, onError: (Object _) => false);
      await until(() async => !await listens());
      expect(await refused(settings), contains('serves on port $port'));
      expect(await listens(), isFalse);
      held.deleteSync();
      await until(listens);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('serves beside one with another APP_PORT, unless that has its '
        'port', () async {
      var other = port;
      while ((other - port).abs() < 8) {
        other = await freePort(4);
      }
      const two = {
        'APP_PROCESSES': '2',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      };
      await serve(two);
      output.clear();
      await serve({...settings, 'APP_PORT': '$other'});
      expect(await served(port), '1');
      expect(await served(other), '1');
      expect(
        await refused({...settings, 'APP_PORT': '${port + 1}'}),
        allOf(
          contains('APP_PORT=$port '),
          contains('listens on port ${port + 1}.'),
        ),
      );
    }, timeout: const Timeout(Duration(minutes: 3)));

    test(
      'can be swapped though the one before it took long to stop',
      () async {
        final first = await serve(settings);
        output.clear();
        // The first one has its last request until this file is there.
        final answer = File(p.join(directory.path, 'answer'));
        addTearDown(() {
          if (answer.existsSync()) answer.deleteSync();
        });
        final slow = served(port, 'version', '/slow');
        final asked = File(p.join(directory.path, 'asked'));
        await until(() async => asked.existsSync());
        asked.deleteSync();
        String state() {
          final report = File(
            p.join(directory.path, 'storage', 'framework', 'server-$port.json'),
          );
          return report.existsSync() ? report.readAsStringSync() : '';
        }

        first.kill();
        await serve(settings);
        expect(state(), contains('"stopping"'), reason: 'it is the first one');
        answer.createSync();
        expect(await slow, '1');
        expect(await first.exitCode, 0);
        await until(() async => state().contains('"serving"'));
        release('2');
        final swapped = await swap();
        expect(swapped.exitCode, 0, reason: '${swapped.stderr}\n$output');
        expect(await served(port + 1), '2');
      },
      testOn: '!windows', // Where a signal ends it at once.
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test(
      'takes it over from one that stops',
      () async {
        final first = await serve(settings);
        output.clear();
        release('2');
        first.kill();
        await serve(settings);
        expect(await first.exitCode, 0);
        expect(await served(port), '2');
      },
      testOn: '!windows', // Where a signal ends it at once.
      timeout: const Timeout(Duration(minutes: 3)),
    );
  });

  for (final settings in [
    {'APP_PROCESSES': '2', 'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true'},
    // One process and its launcher; its state is its own, as without it.
    {'SERVER_SWAP': 'true', 'CACHE_STORE': 'process'},
    // Its schedule goes over to the next release.
    {'SERVER_SWAP': 'true', 'SERVER_EMBED_SCHEDULER': 'true'},
  ]) {
    long(
      'with $settings it waits for the outcome',
      timeout: const Timeout(Duration(minutes: 5)),
      () async {
        final server = await serve(settings);
        final processes = int.parse(settings['APP_PROCESSES'] ?? '1');
        for (var bank = 0; bank < 2; bank++) {
          for (var i = 0; i < processes; i++) {
            expect(
              '$output',
              contains('server 127.0.0.1:${port + bank * processes + i} '),
            );
          }
        }
        expect(await served(port), '1');
        release('2');
        final first = await swap();
        if (Platform.isWindows) {
          expect(first.exitCode, 1, reason: '${first.stdout}${first.stderr}');
          expect('${first.stderr}', contains('SIGHUP'));
        } else {
          expect(first.exitCode, 0, reason: '${first.stderr}\n$output');
          expect('${first.stdout}', contains('Swapped to generation 1'));
          expect('${first.stdout}'.trim().split('\n'), hasLength(1));
          expect(await served(port + processes), '2');

          release('unready');
          final second = await swap();
          expect(second.exitCode, 1, reason: '${second.stderr}\n$output');
          expect('${second.stderr}', contains('was not ready'));
          expect(await served(port + processes), '2');
          if (settings.containsKey('SERVER_EMBED_SCHEDULER')) {
            // The release that never got ready ran nothing, and from one of
            // the other two to the next no second was left out, or no more
            // than a busy machine left out in the life of one.
            final ticks = <String, List<int>>{};
            for (final line in File(
              p.join(directory.path, 'ticks'),
            ).readAsLinesSync()) {
              final [version, second] = line.split(' ');
              (ticks[version] ??= []).add(int.parse(second));
            }
            expect(ticks.keys, unorderedEquals(['1', '2']));
            final pauses = [
              for (final seconds in ticks.values)
                for (var i = 1; i < seconds.length; i++)
                  seconds[i] - seconds[i - 1],
            ];
            expect(pauses, everyElement(lessThan(5)), reason: '$ticks');
            expect(
              ticks['2']!.first - ticks['1']!.last,
              lessThanOrEqualTo(pauses.fold<int>(1, max)),
              reason: '$ticks',
            );
          }
        }

        // Killed outright, it leaves its file: nobody is signalled then.
        server.kill(ProcessSignal.sigkill);
        await server.exitCode;
        final left = Directory(p.join(directory.path, 'storage', 'framework'))
            .listSync()
            .map((file) => p.basename(file.path));
        expect(left, contains('server-$port.json'));
        final after = await swap();
        expect(after.exitCode, 2, reason: '${after.stdout}${after.stderr}');
      },
    );
  }
}
