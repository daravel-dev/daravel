@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What one borrower of a pooled connection leaves on it is gone for the next.
///
/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`;
/// skipped without it.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres session (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }

  Future<PostgresDriver> open([
    PostgresClient client = PostgresClient.daravel,
  ]) async {
    final uri = Uri.parse(url);
    final driver = PostgresDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: uri.userInfo.split(':').first,
      password: Uri.decodeComponent(uri.userInfo.split(':').last),
      maxConnections: 1,
      client: client,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  test('a moment written in two pieces is that of each run', () async {
    final db = await open();
    const sql = "SELECT 'no'\n'w'::timestamptz AS at";
    final seen = <Object?>{};
    for (var i = 0; i < 6; i++) {
      seen.add('${(await db.select(sql)).single['at']}');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(seen, hasLength(6));
  });
}
