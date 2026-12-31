import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/error_report.dart' show ErrorReport;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class _NoSource implements SourceLocator {
  const _NoSource();

  @override
  List<String>? lines(Uri uri) => null;
}

/// #441: whose code a frame is, and which errors have a built-in solution.
void main() {
  List<String> notes(String package) => ErrorReport.terminalNotes(
    StateError('broken'),
    StackTrace.fromString(
      '#0      Orders.show (package:$package/http/orders.dart:42:5)\n'
      '#1      Kernel.handle (package:daravel/src/http/kernel.dart:1:1)\n',
    ),
    const _NoSource(),
  );

  test('a package of the application may have a name like ours', () {
    for (final name in ['shop', 'daravel_shop', 'daravel_starter']) {
      expect(notes(name), ['at package:$name/http/orders.dart:42']);
    }
  });

  test('every package of this workspace is the framework', () {
    final library = Isolate.resolvePackageUriSync(
      Uri.parse('package:daravel/daravel.dart'),
    )!;
    final packages = Directory.fromUri(library.resolve('../../'));
    final names = [
      for (final entry in packages.listSync())
        if (File(p.join(entry.path, 'pubspec.yaml')).existsSync())
          p.basename(entry.path),
    ];
    expect(names, contains('daravel_pulse'));
    for (final name in names) {
      expect(notes(name), isEmpty, reason: name);
    }
  });

  test('only the errors that ask for APP_KEY propose to make one', () {
    for (final message in [
      'External credentials require APP_KEY_ID',
      'This operation does not require APP_KEY',
      'MY_APP_KEY is not set',
      'The key of the partner (or APP_KEY) is wrong',
    ]) {
      expect(ErrorReport.builtIn(StateError(message)), isEmpty);
    }
  });
}
