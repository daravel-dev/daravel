@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

// The framework's database-independent suites, run here because only this
// package has the MySQL driver. Not published (.pubignore): the imports
// reach into the workspace.
import '../../daravel/test/broadcasting/cluster_races_test.dart'
    show RacingDriver, clusterRaceTests;
import '../../daravel/test/broadcasting/scaling_test.dart' show scalingTests;
import '../../daravel/test/database/binary_columns_test.dart'
    show binaryColumnTests;
import '../../daravel/test/database/bulk_increment_test.dart'
    show bulkIncrementTests;
import '../../daravel/test/database/cache_counter_values_test.dart'
    show cacheCounterValueTests;
import '../../daravel/test/database/cache_lock_insert_test.dart'
    show cacheLockInsertTests;
import '../../daravel/test/database/cache_lock_refresh_test.dart'
    show cacheLockRefreshTests;
import '../../daravel/test/database/cache_store_race_test.dart'
    show cacheStoreRaceTests;
import '../../daravel/test/database/cache_replace_race_test.dart'
    show AfterUpdateDriver, cacheReplaceRaceTests;
import '../../daravel/test/database/cache_store_concurrency_test.dart';
import '../../daravel/test/database/date_queries_and_guards_test.dart';
import '../../daravel/test/database/datetime_precision_test.dart'
    show datetimePrecisionTests;
import '../../daravel/test/database/eager_mixed_keys_test.dart'
    show eagerKeyKindTests;
import '../../daravel/test/database/expression_defaults_test.dart'
    show expressionDefaultTests;
import '../../daravel/test/database/json_column_values_test.dart'
    show jsonColumnValueTests;
import '../../daravel/test/database/json_missing_parents_test.dart'
    show jsonParentTests;
import '../../daravel/test/database/generated_columns_test.dart'
    show generatedColumnTests;
import '../../daravel/test/database/laravel_rows_test.dart'
    show laravelRowsTests;
import '../../daravel/test/database/left_statements_test.dart'
    show leftStatementTests;
import '../../daravel/test/database/limited_writes_test.dart'
    show limitedWriteTests;
import '../../daravel/test/database/model_lost_updates_test.dart'
    show modelLostUpdateTests;
import '../../daravel/test/database/model_uncast_timestamps_test.dart'
    show uncastTimestampTests;
import '../../daravel/test/database/one_of_many_test.dart' show oneOfManyTests;
import '../../daravel/test/database/orm_eager_limit_test.dart'
    show eagerLimitTests;
import '../../daravel/test/database/or_where_variants_test.dart'
    show orWhereVariantTests;
import '../../daravel/test/database/orm_polymorphic_test.dart';
import '../../daravel/test/database/orm_self_relations_and_aggregates_test.dart';
import '../../daravel/test/database/raw_select_names_test.dart'
    show rawSelectNameTests;
import '../../daravel/test/database/paginate_totals_test.dart'
    show paginationTotalTests;
import '../../daravel/test/database/pagination_cursor_join_test.dart'
    show cursorJoinTests;
import '../../daravel/test/database/pagination_cursor_values_test.dart'
    show cursorValueTests;
import '../../daravel/test/database/pivot_values_test.dart'
    show pivotValueTests;
import '../../daravel/test/database/plain_find_test.dart' show plainFindTests;
import '../../daravel/test/database/query_conditions_hold_test.dart'
    show conditionHoldTests;
import '../../daravel/test/database/query_dialects_test.dart'
    show queryDialectTests;
import '../../daravel/test/database/query_findings_test.dart'
    show queryFindingTests;
import '../../daravel/test/database/query_held_values_test.dart'
    show heldValueTests;
import '../../daravel/test/database/query_path_test.dart' show queryPathTests;
import '../../daravel/test/database/query_walk_bounds_test.dart'
    show walkBoundTests;
import '../../daravel/test/database/raw_values_test.dart' show rawValueTests;
import '../../daravel/test/database/relation_without_key_test.dart'
    show relationWithoutKeyTests;
import '../../daravel/test/database/rollback_after_ended_test.dart'
    show rollbackAfterEndedTests;
import '../../daravel/test/database/schema_texts_test.dart'
    show schemaTextTests;
import '../../daravel/test/database/schema_types_test.dart'
    show schemaTypeTests;
import '../../daravel/test/database/through_soft_deletes_test.dart'
    show throughSoftDeletesTests;
import '../../daravel/test/database/statement_stacking_test.dart'
    show statementStackingTests;
import '../../daravel/test/database/transaction_cancel_test.dart'
    show transactionCancelTests;
import '../../daravel/test/database/transaction_concurrency_test.dart';
import '../../daravel/test/database/transaction_level_test.dart'
    show transactionLevelTests;
import '../../daravel/test/database/transaction_timeout_test.dart'
    show transactionTimeoutTests;
import '../../daravel/test/database/where_like_test.dart' show whereLikeTests;
import '../../daravel/test/queue/clear_unique_locks_test.dart'
    show AfterClearRead, clearGateTests, clearRaceTests;
import '../../daravel/test/queue/database_queue_claim_race_test.dart'
    show GatedDriver, databaseQueueClaimRaceTests;
import '../../daravel/test/queue/database_queue_rq2_test.dart'
    show databaseQueueRq2Tests;
import '../../daravel/test/features/feature_test.dart'
    show featureDatabaseTests;

/// Runs only when `DARAVEL_TEST_MYSQL` is set (CI: MySQL 8.4, MariaDB 11).
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('ORM matrix (skipped: DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  final config = DatabaseConfig(
    defaultConnection: 'mysql',
    connections: {
      'mysql': ConnectionConfig(
        driver: 'mysql',
        database: uri.path.replaceFirst('/', ''),
        host: uri.host,
        port: uri.hasPort ? uri.port : 3306,
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        options: const {'pool': 2},
      ),
    },
  );
  DatabaseManager open() =>
      DatabaseManager(config, drivers: const {'mysql': MySqlDriver.fromConfig});

  group('polymorphic relations', () => polymorphicTests(open));
  group('lost updates (#851)', () => modelLostUpdateTests(open));
  group('timestamps without a cast', () => uncastTimestampTests(open));
  group('eager-load limit per parent (#869)', () => eagerLimitTests(open));
  group('eager loads by keys of two kinds', () => eagerKeyKindTests(open));
  group('writes keep to the query', () => limitedWriteTests(open));
  group('bulk increments', () => bulkIncrementTests(open));
  group('pivot values', () => pivotValueTests(open));
  group('raw values', () => rawValueTests(open));
  group('a query in each dialect', () => queryDialectTests(open));
  group('texts in a migration', () => schemaTextTests(open));
  group('types in a migration', () => schemaTypeTests(open));
  group('rows of Laravel', () => laravelRowsTests(open));
  group('through what is deleted', () => throughSoftDeletesTests(open));
  group('one of many', () => oneOfManyTests(open));
  group('a parent without a key', () => relationWithoutKeyTests(open));
  group(
    'self relations and aggregates',
    () => selfRelationAndAggregateTests(open),
  );
  group('transaction concurrency', () => transactionConcurrencyTests(open));
  group('transaction timeout', () => transactionTimeoutTests(open));
  group('transaction cancel (#845)', () => transactionCancelTests(open));
  group('transaction level (#532)', () => transactionLevelTests(open));
  group('rollbackAfter, ended by SQL', () => rollbackAfterEndedTests(open));
  group('cache store concurrency', () => cacheStoreConcurrencyTests(open));
  group('cache store races', () => cacheStoreRaceTests(open));
  group('cache counter values (LK-1)', () => cacheCounterValueTests(open));
  group('cache lock insert (LK-1)', () => cacheLockInsertTests(open));
  group('statements left behind', () => leftStatementTests(open));
  group('the way of a query', () => queryPathTests(open));
  group('queries of an unusual shape', () => queryFindingTests(open));
  group('a plain find', () => plainFindTests(open));
  group('walks within their bounds', () => walkBoundTests(open));
  group('values a query holds', () => heldValueTests(open));
  group('conditions that stand', () => conditionHoldTests(open));
  group('a cursor over a join', () => cursorJoinTests(open));
  group('a JSON path without its parents', () => jsonParentTests(open));
  group('a queue that is cleared', () {
    clearRaceTests(open);
    clearGateTests(
      (after) => DatabaseManager(
        config,
        drivers: {
          'mysql': (name, connection) =>
              AfterClearRead(MySqlDriver.fromConfig(name, connection), after),
        },
      ),
      open,
    );
  });
  group('cache lock refresh (#565)', () => cacheLockRefreshTests(open));
  group(
    'cache replace beside another writer',
    () => cacheReplaceRaceTests(
      (after) => DatabaseManager(
        config,
        drivers: {
          'mysql': (name, connection) => AfterUpdateDriver(
            MySqlDriver.fromConfig(name, connection),
            after,
          ),
        },
      ),
    ),
  );
  group('JSON column values (#531)', () => jsonColumnValueTests(open));
  group('date queries and guards', () => dateQueryAndGuardTests(open));
  group('or* where forms (#542)', () => orWhereVariantTests(open));
  group('names of raw selects', () => rawSelectNameTests(open));
  group('feature flags (Pennant table)', () => featureDatabaseTests(open));
  group('database queue (RQ-2)', () => databaseQueueRq2Tests(open));
  group(
    'database queue claim race (#766)',
    () => databaseQueueClaimRaceTests(
      (gate) => DatabaseManager(
        config,
        drivers: {
          'mysql': (name, connection) =>
              GatedDriver(MySqlDriver.fromConfig(name, connection), gate),
        },
      ),
    ),
  );
  group('statement stacking (DB-1)', () => statementStackingTests(open));
  group('pagination totals', () => paginationTotalTests(open));
  group('cursor values', () => cursorValueTests(open));
  group('whereLike (#740)', () => whereLikeTests(open));
  group('generated columns (#541, #478)', () => generatedColumnTests(open));
  group('binary columns (#522)', () => binaryColumnTests(open));
  group(
    'fractional-second precision (#839)',
    () => datetimePrecisionTests(open),
  );
  group('expression defaults (#540)', () => expressionDefaultTests(open));
  group(
    'broadcasting servers at once',
    () => clusterRaceTests(
      (gate) => DatabaseManager(
        config,
        drivers: {
          'mysql': (name, connection) =>
              RacingDriver(MySqlDriver.fromConfig(name, connection), gate),
        },
      ),
    ),
  );
  group(
    'broadcast scaling',
    () => scalingTests(
      databaseUrl: url,
      configure: (builder) =>
          builder.withDatabaseDriver('mysql', MySqlDriver.fromConfig),
    ),
  );
}
