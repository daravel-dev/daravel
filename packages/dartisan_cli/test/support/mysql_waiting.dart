import 'package:daravel/daravel.dart';

/// Waits until the MySQL or MariaDB of [db] runs a statement like [sql] that
/// does not get on: five looks in a row find it, so it waits for a lock.
Future<void> mysqlWaiting(DatabaseManager db, String sql) async {
  final watch = Stopwatch()..start();
  for (var seen = 0; seen < 5;) {
    final found = await db.select(
      'SELECT id FROM information_schema.processlist '
      'WHERE id <> CONNECTION_ID() AND info LIKE ?',
      [sql],
    );
    seen = found.isEmpty ? 0 : seen + 1;
    if (watch.elapsed > const Duration(seconds: 30)) {
      throw StateError('No statement waits that is like $sql');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
