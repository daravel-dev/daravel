@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

// The suites of the framework's `database` cache store, as orm_matrix_test.dart
// runs others. Not published (.pubignore): the imports reach into the
// workspace.
import '../../daravel/test/database/database_doubt_test.dart'
    show transactionDoubtTests;
import '../../daravel/test/database/database_outage_test.dart'
    show
        connectionLimitTests,
        databaseOutageTests,
        limitedUser,
        sharedReadTests;
import '../../daravel/test/database/idempotent_database_test.dart'
    show idempotentDatabaseTests;
import '../../daravel/test/database/jwt_denylist_database_test.dart'
    show jwtDenylistDatabaseTests;
import '../../daravel/test/database/maintenance_database_test.dart'
    show maintenanceDatabaseTests;
import '../../daravel/test/database/support/store_server.dart';
import '../../daravel/test/database/transaction_cuts_test.dart'
    show transactionCutTests;
import '../../daravel/test/database/unknown_outcome_test.dart'
    show unknownOutcomeTests;
import '../../daravel/test/queue/lost_release_database_test.dart'
    show lostReleaseDatabaseTests;

/// What keeps its state in the `cache` table: idempotent routes,
/// revoked JWTs and maintenance mode; and a queue whose database goes away
/// under a job. On MySQL or MariaDB with `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('database stores (DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }
  StoreServer server([String? as]) => StoreServer(
    () async => as ?? url,
    connection: 'mysql',
    otherZone: const {'DB_TIMEZONE': '+07:00'},
    configure: (builder) =>
        builder.withDatabaseDriver('mysql', MySqlDriver.fromConfig),
  );

  group('idempotent routes', () => idempotentDatabaseTests(server()));
  group('JWT denylist', () => jwtDenylistDatabaseTests(server()));
  group('maintenance mode', () => maintenanceDatabaseTests(server()));
  group('a release that is lost', () => lostReleaseDatabaseTests(server()));
  for (final shared in [false, true]) {
    group(
      'a server that is gone${shared ? ', shared reads' : ''}',
      () => databaseOutageTests(
        server(),
        env: {if (shared) 'DB_MYSQL_SHARED_READS': '8'},
        refusesAfterCommit: true,
        sleep: 'SELECT SLEEP(5)',
        slowWrite: "INSERT INTO orders (item) SELECT CONCAT('slow', SLEEP(5))",
        // KILL takes no subquery, and a prepared one no user variable.
        kill:
            "SET @id = (SELECT id FROM information_schema.processlist "
            "WHERE info LIKE '%SLEEP(5)%' AND id <> CONNECTION_ID() LIMIT 1); "
            "SET @kill = IF(@id IS NULL, 'DO 0', CONCAT('KILL ', @id)); "
            'PREPARE stop FROM @kill; EXECUTE stop; DEALLOCATE PREPARE stop',
      ),
    );
  }

  group('a transaction in doubt', () => transactionDoubtTests(server()));
  group('an unknown outcome', () => unknownOutcomeTests(server()));
  group('cut transactions', () => transactionCutTests(server()));
  group(
    'cut transactions, autocommit off',
    () => transactionCutTests(
      server(),
      options: {'init_commands': 'SET autocommit = 0'},
    ),
  );
  group(
    'cut transactions, behind a proxy that does not tell of them',
    () => transactionCutTests(server(), hidesTransaction: true),
  );

  group(
    'reads that share a connection',
    () => sharedReadTests(
      server(),
      setting: 'DB_MYSQL_SHARED_READS',
      // The newest is that of the application under test.
      endSession:
          'SET @id = (SELECT id FROM information_schema.processlist '
          'WHERE id <> CONNECTION_ID() ORDER BY id DESC LIMIT 1); '
          "SET @kill = IF(@id IS NULL, 'DO 0', CONCAT('KILL ', @id)); "
          'PREPARE stop FROM @kill; EXECUTE stop; DEALLOCATE PREPARE stop',
    ),
  );

  final root = Platform.environment['DARAVEL_TEST_MYSQL_ROOT'];
  group(
    'too many connections (1226)',
    () => connectionLimitTests(
      server(root),
      create: [
        'DROP USER IF EXISTS $limitedUser',
        "CREATE USER $limitedUser IDENTIFIED BY 'secret' "
            'WITH MAX_USER_CONNECTIONS 1',
        'GRANT ALL ON `${Uri.parse(url).pathSegments.first}`.* '
            'TO $limitedUser',
      ],
      drop: 'DROP USER $limitedUser',
    ),
    skip: root == null ? 'DARAVEL_TEST_MYSQL_ROOT is not set' : null,
  );
}
