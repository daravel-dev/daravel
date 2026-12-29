import 'dart:async';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// The values of a statement are those it was called with, also when it has to
/// wait for a connection.
void main() {
  late FakeMySql server;

  Future<MySqlDriver> open({int sharedReads = 0}) async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    final db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      sharedReads: sharedReads,
      statementTimeoutMode: StatementTimeoutMode.client,
      onWarning: (_) {},
    );
    addTearDown(db.close);
    await db.connect();
    return db;
  }

  final calls = <String, Future<Object?> Function(MySqlDriver, List<Object?>)>{
    'execute': (db, values) => db.execute('UPDATE t SET n = ?', values),
    'insertGetId': (db, values) =>
        db.insertGetId('INSERT INTO t VALUES (?)', values),
    'select': (db, values) => db.select('SELECT ? AS n', values),
    'selectColumns': (db, values) => db.selectColumns('SELECT ? AS n', values),
  };
  calls.forEach((name, call) {
    for (final sharedReads in name.startsWith('select') ? [0, 8] : [0]) {
      test('$name keeps the values it was called with while it waits, '
          'sharedReads $sharedReads', () async {
        final db = await open(sharedReads: sharedReads);
        for (var i = 0; i < 4; i++) {
          await call(db, [9]); // A read that is known to be short.
        }
        server.asked.clear();
        final leave = Completer<void>();
        final isIn = Completer<void>();
        final holding = db.transaction((_) {
          isIn.complete();
          return leave.future;
        });
        await isIn.future;
        final values = <Object?>[1];
        final all = [call(db, values)];
        values[0] = 2;
        all.add(call(db, values));
        values.clear();
        leave.complete();
        await Future.wait([holding, ...all]);
        expect(server.asked.nonNulls, [1, 2]);
      });
    }
  });

  test('a list in the values keeps what it held too', () async {
    final db = await open();
    final leave = Completer<void>();
    final isIn = Completer<void>();
    final holding = db.transaction((_) {
      isIn.complete();
      return leave.future;
    });
    await isIn.future;
    final tags = <Object?>['a'];
    final waiting = db.execute('UPDATE t SET n = ?', [tags]);
    tags[0] = 'b';
    leave.complete();
    await Future.wait([holding, waiting]);
    expect(String.fromCharCodes(server.values.last), contains('["a"]'));
  });
}
