import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// Whether a statement ends the transaction is read from its text, on the
/// isolate that serves every request: in one pass, whatever the text.
void main() {
  late FakeMySql server;
  late MySQLConnection connection;

  setUp(() async {
    server = await FakeMySql.start();
    connection = await MySQLConnection.createConnection(
      host: '127.0.0.1',
      port: server.port,
      userName: 'u',
      password: 'p',
      secure: false,
    );
    await connection.connect();
  });
  tearDown(() => server.close());

  final blanks = ' ' * 25;
  for (final (what, sql) in [
    ('an indented statement', '${blanks}UPDATE t SET a = 1'),
    ('an indented statement in a script', 'SELECT 1;\n${blanks}SELECT 2'),
    ('blanks behind a comment', '/* a */$blanks/* b */${blanks}SELECT 1'),
    ('many comments', '${'/**/ # a\n-- b\n' * 25}SELECT 1'),
  ]) {
    test('$what is read at once', () async {
      final watch = Stopwatch()..start();
      await connection.transactional((tx) => tx.execute(sql));
      expect(watch.elapsedMilliseconds, lessThan(1000));
    });
  }

  for (final (end, begin) in [
    ('$blanks\n\tCOMMIT', '$blanks\n\tSTART  TRANSACTION'),
    ('/* a */  # b\n -- c\n  rollback', '/* a */  # b\n -- c\n  begin'),
    ('SELECT 1; $blanks COMMIT', 'BEGIN'),
  ]) {
    test('what ends one is still seen: ${end.trim()}', () async {
      await connection.transactional((tx) async {
        await tx.execute(end);
        await expectLater(
          tx.execute('UPDATE t SET a = 1'),
          throwsA(isA<MySQLClientException>()),
        );
        await tx.execute(begin);
      });
    });
  }
}
