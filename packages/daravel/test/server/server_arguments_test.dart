import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The arguments of `bin/server`, which `serveWith` is handed to refuse.
void main() {
  Future<(int, String)> serve(List<String> arguments) async {
    final err = StringBuffer();
    final code = await IOOverrides.runZoned(
      () => Application.serveWith(
        () => throw StateError('The application was created.'),
        arguments: arguments,
      ),
      stderr: () => _Capture(err),
    );
    return (code, '$err');
  }

  test('an argument is refused before the application is created', () async {
    final (code, message) = await serve(['--port', '8080']);
    expect(code, 64);
    expect(
      message,
      allOf(
        contains('--port 8080'),
        contains('APP_PORT'),
        contains('dartisan serve'),
      ),
    );
  });

  test('the value after a `=` is not repeated: it may be a secret', () async {
    final (code, message) = await serve(['--key=s3cret']);
    expect(code, 64);
    expect(message, allOf(contains('--key'), isNot(contains('s3cret'))));
  });

  test('without arguments it goes on', () async {
    await expectLater(serve([]), throwsStateError);
  });
}

final class _Capture implements Stdout {
  _Capture(this.buffer);

  final StringBuffer buffer;

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
