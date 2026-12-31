import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/exception.dart';

import '../../daravel/test/database/support/time_storm.dart';
import 'support/fake_mysql.dart';

/// Work whose time runs out under many callers at once, on a fake server; how
/// to give a seed is in `time_storm.dart`. The one of PostgreSQL is
/// `postgres_time_storm_test.dart` in daravel.
void main() {
  timeStorms('everybody is told one thing, once, when time cancels', (
    random,
    onClose,
  ) async {
    final connections = 1 + random.nextInt(4);
    final shared = const [0, 4, 8, 8][random.nextInt(4)];
    final server = await FakeMySql.start();
    onClose(server.close);
    server.other = (_, text) =>
        text.contains('@@server_uu') ? MySqlReply.text('one') : null;
    final driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: connections,
      sharedReads: shared,
      connectTimeout: const Duration(seconds: 30),
      queryTimeout: const Duration(seconds: 20),
      statementTimeoutMode: StatementTimeoutMode.client,
      onWarning: (_) {},
      metrics: MetricsRegistry(),
    );
    onClose(driver.close);
    await driver.connect();
    String read(int kind) => 'SELECT ? AS n LIMIT ${kind + 1}';
    // Only a statement that a connection has prepared, and that was short,
    // goes out with others.
    for (var round = 0; round < 2; round++) {
      for (var kind = 0; kind < 24; kind++) {
        await Future.wait([
          for (var i = 0; i < connections; i++) driver.select(read(kind), [i]),
        ]);
      }
    }
    server.asked.clear();
    final slow = <int>{};
    server.before = (value) async {
      if (slow.contains(value)) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      if (random.nextInt(20) == 0) {
        await Future<void>.delayed(Duration(milliseconds: random.nextInt(8)));
      }
    };
    return (
      driver: driver,
      setup: '$connections connections, shared reads $shared',
      connections: connections,
      read: read,
      inFlight: () => driver.inFlight,
      // What the driver says of a read under way, and of one that waited to run
      // once more. Another text is that of a batch nobody answered, which has
      // five seconds more; and a limit of the driver's own is another kind.
      isTimeUp: (Object error) =>
          error is MySQLTimeoutException &&
          error.message.startsWith('Query timed out'),
      slow: slow,
      wasAsked: server.asked.contains,
      // The driver has a PING behind each batch, and nowhere else.
      together: () => server.asked.where((value) => value == null).length,
    );
  });
}
