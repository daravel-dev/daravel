@Tags(['integration'])
library;

import 'dart:io';

import 'package:test/test.dart';

import 'support/noise_on_a_server.dart';
import 'support/postgres_tap.dart';
import 'support/test_databases.dart';

/// `sql_noise_test.dart` on PostgreSQL, with both clients: the reader of SQL and
/// the end of `DB.transaction` against what the server says that it ran.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('PostgreSQL (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  final seconds = int.tryParse(
    Platform.environment['DARAVEL_SQL_NOISE_SECONDS'] ?? '',
  );
  for (final client in ['daravel', 'package']) {
    test(
      'PostgreSQL and client $client see the same statements in a script',
      () async {
        final uri = Uri.parse(url);
        final tap = await PostgresTap.start(
          uri.host,
          uri.hasPort ? uri.port : 5432,
        );
        addTearDown(tap.close);
        final db = postgresFromUrl(
          uri.replace(host: '127.0.0.1', port: tap.port).toString(),
          client: client,
        );
        addTearDown(db.closeAll);
        await noiseOnAServer(
          db,
          tellsEach: client == 'daravel',
          hears: (script) async {
            tap.begin();
            await script();
            return tap.ran;
          },
        );
      },
      timeout: Timeout(Duration(seconds: (seconds ?? 0) * 2 + 120)),
    );
  }
}
