import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:test/test.dart';

/// A write of the database storage on a connection whose transaction is
/// around one on another connection would wait behind it for ever (SQLite
/// queues a second transaction of its connection): it is refused instead,
/// as inside a transaction on that connection itself.
void main() {
  late Directory dir;
  late DatabaseManager db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pulse_nested_');
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          for (final name in ['main', 'other'])
            name: ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/$name.sqlite',
            ),
        },
      ),
    );
  });

  tearDown(() async {
    await db.closeAll();
    await dir.delete(recursive: true);
  });

  test('a store on A inside a transaction on B, itself inside one on A, '
      'answers false at once', () async {
    final storage = DatabasePulseStorage(db, connection: 'main');
    await db.transaction(() async {
      await db.transaction(() async {
        expect(
          await storage
              .store({'instance': 'web#1', 'sequence': 1})
              .timeout(const Duration(seconds: 5)),
          isFalse,
        );
      }, connection: 'other');
    });
  });
}
