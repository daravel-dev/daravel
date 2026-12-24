import 'dart:io';

/// Runs the tests of the MySQL or the PostgreSQL driver as they are, with
/// the drivers' plain sockets on the native core (#762):
///
///     dart run tool/driver_suites.dart mysql|postgres [args of dart test]
///
/// in this directory, with DARAVEL_TEST_MYSQL or DARAVEL_TEST_PG set as for
/// the driver's own run. `DARAVEL_TEST_SOCKETS=io` runs the same on
/// `dart:io`'s sockets. Each file runs through one written here, which
/// chooses the sockets and calls its `main`. For the Unix sockets there are
/// DARAVEL_TEST_MYSQL_SOCKET and DARAVEL_TEST_PG_SOCKET.
Future<void> main(List<String> args) async {
  final (package, uses) = switch (args.firstOrNull) {
    'mysql' => ('daravel_mysql', RegExp('')),
    'postgres' => (
      'daravel',
      RegExp(r"'DARAVEL_TEST_PG'|PgWireConnection|openPgSocket"),
    ),
    _ => throw ArgumentError('mysql or postgres?'),
  };
  final to = Directory('test/generated');
  if (to.existsSync()) to.deleteSync(recursive: true);
  to.createSync();
  final root = '../$package/test/';
  final files =
      Directory(root)
          .listSync(recursive: true)
          .whereType<File>()
          .map((file) => file.path.replaceAll(r'\', '/'))
          .where((path) => path.endsWith('_test.dart'))
          .toList()
        ..sort();
  for (final path in files) {
    final source = File(path).readAsStringSync();
    if (!source.contains(uses)) continue;
    // The file's own timeout, platform and tags.
    final annotations = RegExp(
      r'^@(Timeout|TestOn|Tags|Retry)\(.*\)$',
      multiLine: true,
    ).allMatches(source).map((match) => match[0]).join('\n');
    final name = path.substring(root.length).replaceAll('/', '__');
    File('${to.path}/$name').writeAsStringSync('''
$annotations
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../$path' as file;
import '../support/native_sockets.dart';

void main() {
  // Where the tests look for their fixtures. All files here are of one
  // package, and nothing runs beside them.
  Directory.current = Directory('../$package');
  onNativeSockets(file.main);
}
''');
  }
  final tests = await Process.start(
    Platform.resolvedExecutable,
    // They share one database.
    ['test', to.path, '--concurrency=1', ...args.skip(1)],
    mode: ProcessStartMode.inheritStdio,
  );
  exitCode = await tests.exitCode;
  to.deleteSync(recursive: true);
}
