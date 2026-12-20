import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What `dartisan` writes to stderr for an error a command threw (#533,
/// #888).
void main() {
  final trace = StackTrace.fromString('#0 main (command_test.dart:1:1)');

  test('one line for the errors dartisan reports; null for the others', () {
    expect(
      commandFailureReport(
        StateError('no queue'),
        trace,
        const [],
        environment: const {},
      ),
      'Error: Bad state: no queue',
    );
    expect(
      commandFailureReport(
        const FormatException('kaboom'),
        trace,
        const [],
        environment: const {},
      ),
      isNull,
    );
  });

  test('DARAVEL_DEBUG=true, in any case, or --verbose keeps the stack '
      'trace', () {
    for (final value in ['true', 'TRUE', 'True']) {
      expect(
        commandFailureReport(
          TimeoutException('no answer in 1s'),
          trace,
          const [],
          environment: {'DARAVEL_DEBUG': value},
        ),
        'Error: no answer in 1s\n$trace',
        reason: value,
      );
    }
    expect(
      commandFailureReport(ArgumentError('bad --limit'), trace, const [
        '--verbose',
      ], environment: const {}),
      'Error: Invalid argument(s): bad --limit\n$trace',
    );
    for (final value in ['false', '1', '']) {
      expect(
        commandFailureReport(
          StateError('no queue'),
          trace,
          const [],
          environment: {'DARAVEL_DEBUG': value},
        ),
        'Error: Bad state: no queue',
        reason: value,
      );
    }
  });
}
