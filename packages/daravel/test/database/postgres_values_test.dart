@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`;
/// skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

/// Values that `package:postgres` gives right from 3.8.0.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;
  group('PostgreSQL', skip: skip, () {
    late PostgresDriver db;

    setUp(() async {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      db = PostgresDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 5432,
        database: uri.path.replaceFirst('/', ''),
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        maxConnections: 1,
      );
      await db.connect();
      addTearDown(db.close);
    });

    Future<Object?> value(String sql, [List<Object?> bindings = const []]) =>
        db.select('SELECT $sql AS v', bindings).then((r) => r.single['v']);

    test('a numeric between -1 and 0 keeps its zero', () async {
      expect(await value('(-0.5)::numeric(10,2)'), '-0.50');
      expect(await value('(-0.05)::numeric'), '-0.05');
    });

    test('numeric[] is a list of the decimals, and goes back as one', () async {
      final read = await value("'{1.50,-0.5,NULL}'::numeric[]");
      expect(read, ['1.50', '-0.5', null]);
      expect(await value(r'$1::numeric[]::text', [read]), '{1.50,-0.5,NULL}');
    });

    test('an oid is a number, and finds its row', () async {
      final oid = await value("'pg_class'::regclass::oid");
      expect(oid, isA<int>());
      expect(
        await db.select(r'SELECT relname FROM pg_class WHERE oid = $1', [oid]),
        [
          {'relname': 'pg_class'},
        ],
      );
    });

    test('a script may hold several statements that return rows', () async {
      final session = await value('pg_backend_pid()');
      await db.unprepared('SELECT 1 AS a; SELECT 2 AS b, 3 AS c');
      expect(await value('pg_backend_pid()'), session);
    });
  });
}
