import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;

import 'chaos_client.dart';

/// Something an application does, which the proxy hurts.
final class ChaosStep {
  const ChaosStep(
    this.name,
    this.run, {
    this.before,
    this.isBig = false,
    this.isSlow = false,
  });

  final String name;
  final Future<void> Function(ChaosWorld world) run;

  /// Runs before the network is hurt.
  final Future<void> Function(ChaosWorld world)? before;

  /// Whether it moves megabytes.
  final bool isBig;

  /// Whether it waits for a time limit.
  final bool isSlow;
}

const _insert = r'INSERT INTO work VALUES ($1::bigint, 1), ($1::bigint, 2)';
const _insertOne = r'INSERT INTO work VALUES ($1::bigint, $2::int)';

Future<void> _single(ChaosWorld world) async {
  await _select(world, 3);
  final mark = world.mark();
  await world.claim('insert', mark, [1, 2], () async {
    final count = await world.driver.execute(_insert, [mark]);
    if (count != 2) {
      throw Violation(2, 'an insert of two rows was told $count');
    }
  });
}

/// A select that knows its answer: [count] rows with a mark of its own.
Future<void> _select(ChaosWorld world, int count) {
  final mark = world.mark();
  return world.reading(
    'select',
    () => world.driver.select(
      r'SELECT $1::bigint AS mark, n, repeat(chr(97 + n % 26), n) AS body '
      r'FROM generate_series(1, $2::int) n ORDER BY n',
      [mark, count],
    ),
    (rows) => _isAnswer(rows, mark, count),
  );
}

String? _isAnswer(List<Map<String, Object?>> rows, int mark, int count) {
  if (rows.length != count) {
    return 'got ${rows.length} rows, not $count';
  }
  for (final (i, row) in rows.indexed) {
    final n = i + 1;
    if (row.length != 3 ||
        row['mark'] != mark ||
        row['n'] != n ||
        row['body'] != String.fromCharCode(97 + n % 26) * n) {
      return 'row $n of $mark is $row';
    }
  }
  return null;
}

Future<void> _value(ChaosWorld world) {
  final mark = world.mark();
  return world.claim('insertGetId', mark, [7], () async {
    final id = await world.driver.insertGetId(
      r'INSERT INTO work VALUES ($1::bigint, 7) RETURNING mark',
      [mark],
    );
    if (id != mark) {
      throw Violation(2, 'insertGetId of $mark gave $id');
    }
  });
}

/// `SELECT *` of a table that somebody has changed since it was prepared.
Future<void> _changeShape(ChaosWorld world) async {
  final driver = world.driver;
  for (var i = 0; i < 4; i++) {
    await Future.wait([
      for (var j = 0; j < world.pool; j++)
        driver.select('SELECT * FROM shape ORDER BY id'),
    ]);
  }
  final shape = world.shape = 'c${world.mark()}';
  await world.see(
    'ALTER TABLE ${world.schema}.shape ADD COLUMN $shape int DEFAULT 5',
  );
}

Future<void> _stale(ChaosWorld world) async {
  final shape = world.shape;
  await world.reading(
    'stale select',
    () => world.driver.select('SELECT * FROM shape ORDER BY id'),
    (rows) =>
        rows.length == 2 && rows.first[shape] == 5 && rows.last['name'] == 'two'
        ? null
        : 'a table with a new column $shape gave $rows',
  );
  final drop = 'ALTER TABLE ${world.schema}.shape DROP COLUMN $shape';
  try {
    await world.see("SET lock_timeout = '300ms'");
    await world.see(drop);
  } on pg.ServerException catch (error) {
    if (error.code != '55P03') rethrow;
    // Half of a select is with the server, which waits for the rest of it on a
    // network that is down.
    await world.proxy.heal();
    await world.see('SET lock_timeout = 0');
    await world.see(drop);
  } finally {
    await world.see('SET lock_timeout = 0');
  }
  // Found out on the way, or by the server's error.
  await world.reading(
    'stale select',
    () => world.driver.select('SELECT * FROM shape ORDER BY id'),
    (rows) => rows.length == 2 && !rows.first.containsKey(shape)
        ? null
        : 'a table without the column $shape gave $rows',
  );
}

Future<void> _transaction(ChaosWorld world) => _transactionOf(world, 3);

Future<void> _transactionOf(ChaosWorld world, int count) {
  final mark = world.mark();
  var atCommit = false;
  final events = <String>[];
  return world.claim(
    'transaction',
    mark,
    [for (var n = 1; n <= count; n++) n],
    () => world.db.transaction(() async {
      final tx = await world.db.executor();
      world.db.afterRollback(() => events.add('rolled back'));
      for (var n = 1; n <= count; n++) {
        await tx.execute(_insertOne, [mark, n]);
      }
      final seen = await tx.select(
        r'SELECT mark, count(*)::int AS n FROM work WHERE mark = $1::bigint '
        'GROUP BY mark',
        [mark],
      );
      if (seen.singleOrNull?['mark'] != mark || seen.single['n'] != count) {
        throw Violation(2, 'a transaction of $mark sees $seen');
      }
      atCommit = true;
    }),
    atCommit: () => atCommit,
  );
}

Future<void> _nested(ChaosWorld world) {
  final mark = world.mark();
  var atCommit = false;
  return world.claim(
    'nested transaction',
    mark,
    [1, 3, 5],
    () => world.db.transaction(() async {
      Future<void> insert(int n) async =>
          (await world.db.executor()).execute(_insertOne, [mark, n]);
      await insert(1);
      try {
        await world.db.transaction(() async {
          await insert(2);
          throw Undone();
        });
      } on Undone {
        // Its savepoint has undone it.
      }
      await world.db.transaction(() async {
        await insert(3);
        try {
          await world.db.transaction(() async {
            await insert(4);
            // The server's own error, which only the savepoint heals.
            await (await world.db.executor()).select('SELECT 1/0');
          });
        } on QueryException catch (error) {
          if (toldBy(error) != Told.failure) rethrow;
        }
      });
      await insert(5);
      atCommit = true;
    }),
    atCommit: () => atCommit,
  );
}

/// 18 MB there and back.
Future<void> _large(ChaosWorld world) async {
  final mark = world.mark();
  const size = 6 * 1024 * 1024;
  final letters = [for (var n = 1; n <= 3; n++) String.fromCharCode(96 + n)];
  await world.claim('18 MB inserted', mark, [1, 2, 3], () async {
    await world.driver.execute(
      r'INSERT INTO work VALUES ($1::bigint, 1, $2), ($1::bigint, 2, $3), '
      r'($1::bigint, 3, $4)',
      [mark, for (final letter in letters) letter * size],
    );
  });
  final asked = world.mark();
  await world.reading(
    '18 MB selected',
    () => world.driver.select(
      r'SELECT $1::bigint AS mark, n, repeat(chr(96 + n), $2::int) AS body '
      'FROM generate_series(1, 3) n ORDER BY n',
      [asked, size],
    ),
    (rows) {
      for (var n = 1; n <= 3; n++) {
        final row = rows.length == 3 ? rows[n - 1] : const <String, Object?>{};
        final body = row['body'];
        if (row['mark'] != asked ||
            body is! String ||
            body.length != size ||
            body.codeUnitAt(0) != 96 + n ||
            body.codeUnitAt(size - 1) != 96 + n) {
          return 'row $n of 18 MB is not what was asked for';
        }
      }
      return null;
    },
  );
}

/// How long the work of a [_deadline] has.
const _short = Duration(milliseconds: 60);

Future<T> _inTime<T>(Future<T> Function() work, [Duration limit = _short]) {
  final token = CancellationToken()..expireIn(limit, 'too late');
  return token.run(work);
}

Future<void> _deadline(ChaosWorld world) async {
  // One far past its limit, and one that ends about when it passes.
  for (final seconds in [2.0, 0.05 + world.random.nextInt(20) / 1000]) {
    final mark = world.mark();
    await world.claim(
      'insert with a deadline',
      mark,
      [1],
      limit: _short,
      () async {
        await _inTime(
          () => world.driver.execute(
            r'INSERT INTO work SELECT $1::bigint, 1 FROM pg_sleep($2::float8)',
            [mark, seconds],
          ),
        );
      },
    );
    // Long enough to be hit by a cancel that comes late.
    final next = world.mark();
    await world.reading(
      'select after a deadline',
      () => world.driver.select(
        r'SELECT $1::bigint AS mark, pg_sleep(0.1)::text AS slept',
        [next],
      ),
      (rows) => rows.singleOrNull?['mark'] == next ? null : 'got $rows',
    );
  }
}

Future<void> _deadlineInTransaction(ChaosWorld world) async {
  final mark = world.mark();
  var atCommit = false;
  await world.claim(
    'transaction with a deadline',
    mark,
    [1, 2],
    () => _inTime(
      () => world.db.transaction(() async {
        final tx = await world.db.executor();
        await tx.execute(_insertOne, [mark, 1]);
        await tx.select('SELECT pg_sleep(2)');
        await tx.execute(_insertOne, [mark, 2]);
        atCommit = true;
      }),
    ),
    limit: _short,
    atCommit: () => atCommit,
  );
}

/// The work is given up from outside, while its statement runs.
Future<void> _cancelled(ChaosWorld world) async {
  final mark = world.mark();
  final token = CancellationToken();
  var atCommit = false;
  final timer = Timer(_short, () => token.cancel('given up'));
  await world.claim(
    'transaction given up',
    mark,
    [1, 2],
    () => token.run(
      () => world.db.transaction(() async {
        final tx = await world.db.executor();
        await tx.execute(_insertOne, [mark, 1]);
        await tx.select('SELECT pg_sleep(0.3)');
        await tx.execute(_insertOne, [mark, 2]);
        atCommit = true;
      }),
    ),
    atCommit: () => atCommit,
  );
  timer.cancel();
}

/// Several requests at once, more than there are connections.
Future<void> _many(ChaosWorld world) => Future.wait([
  for (var i = 0; i < 4; i++) ...[
    _select(world, 1 + i * 7),
    _transactionOf(world, 1 + i % 2),
    _value(world),
    _settingAndSelect(world),
  ],
]);

const _sharedRead =
    r'SELECT $1::bigint AS mark, count(*)::int AS n FROM shape WHERE id > $2';

/// Short reads, so that they share connections when that is on.
Future<void> _proveShort(ChaosWorld world) async {
  for (var i = 0; i < 3; i++) {
    await world.driver.select(_sharedRead, [0, 0]);
  }
}

/// Many short reads at once, each with a mark of its own, in waves; and among
/// them those that need a connection alone.
Future<void> _shared(ChaosWorld world) async {
  Future<void> read() {
    final mark = world.mark();
    final above = mark % 3;
    return world.reading(
      'short read',
      () => world.driver.select(_sharedRead, [mark, above]),
      (rows) =>
          rows.length == 1 &&
              rows.single['mark'] == mark &&
              rows.single['n'] == 2 - above
          ? null
          : 'read $mark above $above got $rows',
    );
  }

  final reads = [for (var i = 0; i < 24; i++) read()];
  // Once they have come to the pool, and before the first answers.
  await Future<void>.delayed(Duration.zero);
  if (world.driver.poolUsage() case final usage?) {
    world.count(
      usage.waiting < reads.length - world.pool
          ? 'short reads: they share'
          : 'short reads: they wait',
    );
  }
  await Future<void>.delayed(const Duration(milliseconds: 1));
  await Future.wait([
    ...reads,
    _transactionOf(world, 1),
    _settingAndSelect(world),
    for (var i = 0; i < 12; i++) read(),
  ]);
}

/// Changes the session, which the next user must not find.
Future<void> _settingAndSelect(ChaosWorld world) async {
  final mark = world.mark();
  await world.reading(
    'setting',
    () => world.driver.select(
      r"SELECT set_config('chaos.left', $1::text, false) AS mark",
      ['$mark'],
    ),
    (rows) => rows.singleOrNull?['mark'] == '$mark' ? null : 'got $rows',
  );
}

/// A new application connects, asks and goes.
Future<void> _login(ChaosWorld world) async {
  final driver = world.newDriver(pool: 1);
  try {
    final connected = await world.within(
      'connect()',
      driver.connect().then((_) => true),
    );
    if (connected == null) {
      return;
    }
    world.count('login: connected');
  } catch (error) {
    world.count('login: ${toldBy(error).name}');
    return;
  }
  final mark = world.mark();
  await world.claim('insert after login', mark, [
    1,
    2,
  ], () => driver.execute(_insert, [mark]));
  await world.within('close()', driver.close());
}

/// All of them.
const chaosSteps = [
  ChaosStep('single statements', _single),
  ChaosStep('insertGetId', _value),
  ChaosStep('stale statements', _stale, before: _changeShape),
  ChaosStep('transaction', _transaction),
  ChaosStep('nested transactions', _nested),
  ChaosStep('large rows', _large, isBig: true),
  ChaosStep('deadline', _deadline, isSlow: true),
  ChaosStep('deadline in a transaction', _deadlineInTransaction, isSlow: true),
  ChaosStep('given up', _cancelled, isSlow: true),
  ChaosStep('many at once', _many),
  ChaosStep('short reads that share', _shared, before: _proveShort),
  ChaosStep('login', _login),
];
