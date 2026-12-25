@Tags(['integration'])
library;

import 'dart:io';

import 'package:test/test.dart';

import 'support/odd_ends.dart';
import 'support/test_databases.dart';

/// The bodies of `support/odd_ends.dart` on SQLite and on both PostgreSQL
/// clients. `daravel_mysql/test/odd_ends_test.dart` has them on MySQL and
/// MariaDB.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  oddEnds({
    'SQLite': sqliteInMemory,
    if (url != null && url.isNotEmpty)
      for (final client in ['daravel', 'package'])
        'PostgreSQL, client $client': () =>
            postgresFromUrl(url, client: client),
  });
}
