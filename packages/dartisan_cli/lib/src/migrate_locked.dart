import 'dart:io';

import 'package:daravel/daravel.dart';

/// [work] of a `migrate` command behind the lock of the [migrator]'s
/// database, saying so when another process has it, and which migrations that
/// one did meanwhile.
Future<List<String>> migrateLocked(
  Migrator migrator,
  Future<List<String>> Function() work,
) => migrator.locked(
  work,
  onWait: () => stdout.writeln(
    'Another process is migrating this database; waiting for it to finish.',
  ),
  onSkipped: (migration) => stdout.writeln(
    'Skipped: $migration (another process has done it meanwhile)',
  ),
);
