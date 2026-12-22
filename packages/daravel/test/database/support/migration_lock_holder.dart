import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// Takes the migration lock of the SQLite file it is given and keeps it until
/// the process is killed.
Future<void> main(List<String> args) async {
  final db = DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(driver: 'sqlite', database: args.single),
      },
    ),
  );
  await Migrator(db, const []).locked(() async {
    stdout.writeln('held');
    await stdout.flush();
    await Future<void>.delayed(const Duration(minutes: 5));
  });
}
