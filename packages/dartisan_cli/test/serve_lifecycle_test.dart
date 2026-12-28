import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// A command that fails as `serve --processes` fails when a child never
/// listens: with the supervisor's [TimeoutException].
final class _NeverReadyCommand extends Command<int> {
  @override
  String get name => 'never-ready';

  @override
  String get description => 'Test.';

  @override
  Future<int> run() async => throw TimeoutException(
    'Process 1 did not listen on port 23422 within 30s.',
  );
}

/// What a command writes to stderr, for [IOOverrides].
final class _Captured implements Stdout {
  final StringBuffer text = StringBuffer();

  @override
  void write(Object? object) => text.write(object);

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('serve --max-queue-delay', () {
    test('refuses a value that is not a duration, 0 or off', () async {
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(
          ServeCommand(
            () => fail('a refused option must not create the application'),
          ),
        );
      await expectLater(
        runner.run(['serve', '--max-queue-delay=fast']),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            '--max-queue-delay must be a duration like 200ms or 1s, or 0 or '
                'off.',
          ),
        ),
      );
    });
  });

  test('serve:swap asks the server of the project, and ends with 2 where none '
      'runs, with 64 for a port that is none', () async {
    final project = await Directory.systemTemp.createTemp('daravel_swap_');
    addTearDown(() => project.delete(recursive: true));
    Directory('${project.path}/storage').createSync();
    Future<(int?, String)> swap(List<String> options) async {
      final errors = _Captured();
      addTearDown(errors.close);
      final code = await IOOverrides.runZoned(
        () => DartisanRunner(
          () => Application.configure(basePath: project.path).create(),
        ).run(['serve:swap', ...options]),
        stderr: () => errors,
      );
      return (code, '${errors.text}');
    }

    final (none, said) = await swap(['--port=8000']);
    expect(none, 2);
    expect(said, allOf(contains('on port 8000'), contains(project.path)));
    expect((await swap(['--port=http'])).$1, 64);
  });

  group('serve --max-concurrency', () {
    test('lets auto and its bounds through to the application', () async {
      for (final value in ['auto', 'auto:8-64', 'off', '16']) {
        final runner = CommandRunner<int>('dartisan', 'test')
          ..addCommand(ServeCommand(() => throw StateError('reached')));
        await expectLater(
          runner.run(['serve', '--max-concurrency=$value']),
          throwsA(
            isA<StateError>().having((e) => e.message, 'message', 'reached'),
          ),
          reason: value,
        );
      }
    });

    test('serves with it', () async {
      for (final (value, limit) in [('auto:2-7', 7), ('off', null), ('5', 5)]) {
        Application? app;
        final runner = CommandRunner<int>('dartisan', 'test')
          ..addCommand(
            ServeCommand(
              () => app =
                  Application.configure(basePath: Directory.systemTemp.path)
                      .withEnv(const {
                        'APP_ENV': 'testing',
                        'DB_DATABASE': ':memory:',
                        'HTTP_MAX_CONCURRENCY': '3',
                      })
                      .withLogLevel(LogLevel.critical)
                      .create(),
            ),
          );
        final served = runner.run([
          'serve',
          '--host=127.0.0.1',
          '--port=0',
          '--max-concurrency=$value',
        ]);
        final deadline = DateTime.now().add(const Duration(seconds: 30));
        while (app?.engine?.port == null) {
          if (DateTime.now().isAfter(deadline)) {
            fail('the server did not start');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(app!.engine!.handlerLimit, limit, reason: value);
        await app!.shutdown();
        expect(await served, 0);
      }
    });

    test('--watch hands it to the server it starts', () {
      final source = File('lib/dartisan_cli.dart').readAsStringSync();
      expect(
        source,
        contains(
          "if (concurrency != null) 'HTTP_MAX_CONCURRENCY': '\$concurrency',",
        ),
      );
    });

    test('refuses a value that is not a positive integer, 0 or auto', () async {
      for (final value in ['many', '-1', '1.5', 'auto:9-8', 'auto:0-4']) {
        final runner = CommandRunner<int>('dartisan', 'test')
          ..addCommand(
            ServeCommand(
              () => fail('a refused option must not create the application'),
            ),
          );
        await expectLater(
          runner.run(['serve', '--max-concurrency=$value']),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              '--max-concurrency must be a positive integer, or 0, or auto '
                  '(auto:MIN-MAX).',
            ),
          ),
          reason: value,
        );
      }
    });
  });

  group('serve --processes', () {
    test('a child is not given the host and port of its supervisor', () {
      expect(
        ServeCommand.childArguments([
          '--port=23421',
          '--processes=2',
          '--host',
          '0.0.0.0',
          '--isolates=2',
          '--port',
          '23500',
          '--processes',
          '3',
          '--host=127.0.0.1',
          '--embed-queue',
        ]),
        ['--isolates=2', '--embed-queue'],
      );
    });

    test('a child that never listens is one line and exit code 1', () async {
      final runner = DartisanRunner(Application.configure(basePath: '.').create)
        ..addCommand(_NeverReadyCommand());
      final err = _Captured();
      final code = await IOOverrides.runZoned(
        () => runner.execute(['never-ready']),
        stderr: () => err,
      );
      await err.close();
      expect(code, 1);
      expect(
        '${err.text}',
        'Error: Process 1 did not listen on port 23422 within 30s.\n',
      );
    });
  });

  group('serve --watch', () {
    test('starts a server without a launcher, and says so once where '
        'SERVER_SWAP asks for one', () async {
      final project = await Directory.systemTemp.createTemp('dartisan_watch_');
      addTearDown(() => deleteTempDirectory(project));
      for (final (value, said) in [('true', 1), ('false', 0)]) {
        await File(p.join(project.path, '.env'))
            .writeAsString('SERVER_SWAP=$value\n');
        final out = StringBuffer();
        final server = DevServer(
          root: project.path,
          dart: p.join(project.path, 'no-dart'),
          out: out,
        );
        expect(server.serverEnvironment['SERVER_SWAP'], 'false');
        // It says so before it starts the server, which fails here.
        await expectLater(server.start(), throwsA(isA<ProcessException>()));
        expect('SERVER_SWAP is ignored'.allMatches('$out'), hasLength(said));
      }
    });

    /// A free port, below every ephemeral range (see the supervisor tests
    /// of package:daravel).
    Future<int> freePort() async {
      final random = Random();
      while (true) {
        final port = 20000 + random.nextInt(12000);
        try {
          final socket = await ServerSocket.bind('127.0.0.1', port);
          await socket.close();
          return port;
        } on SocketException {
          // Taken: try another.
        }
      }
    }

    for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint]) {
      test(
        'ends after $signal once it stopped the server',
        testOn: '!windows',
        timeout: const Timeout(Duration(minutes: 4)),
        () async {
          final project = await Directory.systemTemp.createTemp(
            'dartisan_watch_',
          );
          addTearDown(() => deleteTempDirectory(project));
          await File(p.join(project.path, 'pubspec.yaml'))
              .writeAsString('name: demo\nenvironment:\n  sdk: ^3.14.0\n');
          await Directory(p.join(project.path, 'bootstrap')).create();
          // The server: it ends when SIGINT (sent by the watcher) or the
          // end of its stdin (its parent gone) says so.
          await File(p.join(project.path, 'bin', 'server.dart'))
              .create(recursive: true);
          await File(p.join(project.path, 'bin', 'server.dart'))
              .writeAsString('''
import 'dart:io';
import 'dart:math';

Future<void> main() async {
  final port = int.parse(Platform.environment['APP_PORT']!);
  final server = await HttpServer.bind('127.0.0.1', port);
  stdin.listen((_) {}, onDone: () => exit(0));
  print('serving on \$port');
  await for (final request in server) {
    request.response.write('ok');
    await request.response.close();
  }
}
''');
          final port = await freePort();
          // In the project's directory, as a project's CLI runs: not by
          // moving this process's working directory, which the test files
          // running beside share.
          final watcher = await Process.start(Platform.resolvedExecutable, [
            p.absolute('test', 'fixtures', 'dartisan_in.dart'),
            'serve',
            '--watch',
            '--port=$port',
          ], workingDirectory: project.path);
          int? exited;
          unawaited(watcher.exitCode.then((code) => exited = code));
          addTearDown(() async {
            // Not once it has exited: its pid may belong to another
            // process by then. Its server sees its stdin close and ends.
            if (exited == null) {
              watcher.kill(ProcessSignal.sigkill);
              await watcher.exitCode.timeout(const Duration(seconds: 20));
            }
          });
          final output = <String>[];
          final serving = Completer<void>();
          final watching = Completer<void>();
          void line(String line) {
            output.add(line);
            if (line.startsWith('serving on') && !serving.isCompleted) {
              serving.complete();
            }
            if (line.startsWith('Watching') && !watching.isCompleted) {
              watching.complete();
            }
          }

          watcher.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen(line);
          watcher.stderr
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen(line);
          await Future.wait([serving.future, watching.future]).timeout(
            const Duration(minutes: 2),
            onTimeout: () => fail('not serving:\n${output.join('\n')}'),
          );
          final client = HttpClient();
          addTearDown(() => client.close(force: true));
          final request = await client.get('127.0.0.1', port, '/');
          expect(
            await (await request.close()).transform(utf8.decoder).join(),
            'ok',
          );

          watcher.kill(signal);
          final code = await watcher.exitCode.timeout(
            const Duration(seconds: 30),
            onTimeout: () =>
                fail('still running 30 s after $signal:\n${output.join('\n')}'),
          );
          expect(code, 0, reason: output.join('\n'));
          await expectLater(
            client.get('127.0.0.1', port, '/'),
            throwsA(isA<SocketException>()),
            reason: 'the server stopped with the watcher',
          );
        },
      );
    }
  });
}
