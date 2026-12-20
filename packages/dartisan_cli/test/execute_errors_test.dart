import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// A project command that throws [error].
final class _Throwing extends Command<int> {
  _Throwing(this.error);

  final Object error;

  @override
  String get name => 'throw';

  @override
  String get description => 'Throws.';

  @override
  Never run() => throw error;
}

final class _Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// `execute` reports a framework error, a StateError, an ArgumentError
/// and a timeout as one line and exit code 1 (`commandFailureReport`, the
/// same lines as the `dartisan` of daravel_test); any other error is
/// rethrown with its stack trace.
void main() {
  Future<(int, String)> execute(
    Object error, {
    Map<String, String>? environment,
  }) async {
    // A buffer, nothing to close.
    // ignore: close_sinks
    final err = _Capture();
    final code = await IOOverrides.runZoned(
      () => DartisanRunner(
        () => throw StateError('not booted'),
        commands: [(_) => _Throwing(error)],
        environment: environment,
      ).execute(['throw']),
      stderr: () => err,
    );
    return (code, err.buffer.toString());
  }

  test('a StateError is one line and exit code 1', () async {
    expect(await execute(StateError('no queue')), (
      1,
      'Error: Bad state: no queue\n',
    ));
  });

  test("DARAVEL_DEBUG=true of the runner's environment keeps the stack "
      'trace', () async {
    final (code, err) = await execute(
      StateError('no queue'),
      environment: {'DARAVEL_DEBUG': 'true'},
    );
    expect(code, 1);
    expect(err, startsWith('Error: Bad state: no queue\n'));
    expect(err, contains('execute_errors_test.dart'));
  });

  test('another error is rethrown', () async {
    await expectLater(
      execute(const FormatException('kaboom')),
      throwsA(isA<FormatException>()),
    );
  });
}
