@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// A value whose own code starts a statement while it is written.
final class _Starts {
  _Starts(this.start, {this.fails = false});

  final void Function() start;
  final bool fails;

  Object? toJson() {
    start();
    if (fails) {
      throw StateError('no JSON');
    }
    return 'written';
  }
}

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group(
    'a value whose own code runs a statement while it is written',
    skip: skip,
    () {
      Future<MySqlDriver> open(int pool) async {
        final uri = Uri.parse(_url!);
        final user = uri.userInfo.split(':');
        final db = MySqlDriver(
          host: uri.host,
          port: uri.hasPort ? uri.port : 3306,
          database: uri.path.replaceFirst('/', ''),
          username: user.first,
          password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          maxConnections: pool,
        );
        await db.connect();
        addTearDown(db.close);
        return db;
      }

      const insert = 'INSERT INTO value_starts VALUES (?, ?)';

      late MySqlDriver other;
      setUp(() async {
        other = await open(1);
        await other.execute('DROP TABLE IF EXISTS value_starts');
        await other.execute(
          'CREATE TABLE value_starts (id INT PRIMARY KEY, body TEXT)',
        );
        addTearDown(() => other.execute('DROP TABLE value_starts'));
      });

      Future<Map<Object?, Object?>> rows() async => {
        for (final row in await other.select('SELECT * FROM value_starts'))
          row['id']: row['body'],
      };

      for (final kept in [false, true]) {
        final when = kept ? 'kept statements' : 'new statements';
        for (final pool in [1, 2]) {
          for (final fails in [false, true]) {
            test(
              '$when, pool of $pool, ${fails ? 'and fails' : 'written'}',
              () async {
                final db = await open(pool);
                if (kept) {
                  await Future.wait([
                    for (var i = 0; i < pool; i++)
                      db.execute(insert, [100 + i, 'x']),
                  ]);
                  await db.execute('DELETE FROM value_starts');
                }
                late Future<int> second;
                final first = db.execute(insert, [
                  1,
                  {
                    'v': _Starts(
                      () => second = db.execute(insert, [2, 'second']),
                      fails: fails,
                    ),
                  },
                ]);
                if (fails) {
                  await expectLater(first, throwsA(isA<Object>()));
                } else {
                  expect(await first, 1);
                }
                expect(await second.timeout(const Duration(seconds: 5)), 1);
                expect(await rows(), {
                  if (!fails) 1: '{"v":"written"}',
                  2: 'second',
                });
              },
            );
          }
        }

        for (final fails in [false, true]) {
          test(
            '$when, in a transaction, ${fails ? 'and fails' : 'written'}',
            () async {
              final db = await open(1);
              if (kept) {
                await db.execute(insert, [100, 'x']);
                await db.execute('DELETE FROM value_starts');
              }
              await db.transaction((tx) async {
                late Future<int> second;
                final first = tx.execute(insert, [
                  1,
                  {
                    'v': _Starts(
                      () => second = tx.execute(insert, [2, 'second']),
                      fails: fails,
                    ),
                  },
                ]);
                if (fails) {
                  await expectLater(first, throwsA(isA<Object>()));
                } else {
                  expect(await first, 1);
                }
                expect(await second.timeout(const Duration(seconds: 5)), 1);
              });
              expect(await rows(), {
                if (!fails) 1: '{"v":"written"}',
                2: 'second',
              });
            },
          );
        }
      }

      test('a statement that changes the session: neither comes into the '
          'turn of the other', () async {
        final db = await open(1);
        late Future<int> second;
        await db.transaction((tx) async {
          await tx.execute('SET @value_starts = ?', [
            {
              'v': _Starts(() => second = tx.execute(insert, [2, 'second'])),
            },
          ]);
          expect(await second.timeout(const Duration(seconds: 5)), 1);
          final row = (await tx.select('SELECT @value_starts AS v')).single;
          expect(row['v'], '{"v":"written"}');
        });
        expect(await rows(), {2: 'second'});
      });
    },
  );
}
