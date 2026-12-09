import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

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
}
