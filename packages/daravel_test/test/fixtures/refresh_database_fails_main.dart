// Run by `refresh_database_test.dart`: a test file whose `refreshDatabase`
// fails in its `setUpAll`, in the migration, or in the boot with `boot`.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';

final class _Fails extends Migration {
  const _Fails();

  @override
  String get name => '2026_01_01_000000_fails';

  @override
  Future<void> up(SchemaBuilder schema) async => throw StateError('no table');

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

void main(List<String> args) {
  final builder = Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
      .withLogLevel(LogLevel.critical)
      .withMigrations(const [_Fails()])
      .withShutdown((_) async => stdout.writeln('application closed'));
  if (args.contains('boot')) {
    builder.withBindings((_) => throw StateError('no binding'));
  }
  refreshDatabase(builder.create).test('never runs', () {});
}
