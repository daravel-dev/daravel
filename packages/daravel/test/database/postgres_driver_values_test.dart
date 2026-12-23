@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/driver_values.dart';

/// The values of [PostgresDriver] against a real server, with both clients.
/// Runs when `DARAVEL_TEST_PG` is set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres values (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  for (final client in PostgresClient.values) {
    postgresValues(
      'PostgresDriver(client: ${client.name})',
      () => PostgresDriver(
        host: uri.host,
        port: uri.port,
        database: uri.path.substring(1),
        username: uri.userInfo.split(':').first,
        password: Uri.decodeComponent(uri.userInfo.split(':').last),
        maxConnections: 2,
        client: client,
      ),
    );
  }
}
