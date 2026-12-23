@Tags(['integration', 'resilience'])
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/chaos_client.dart';
import 'support/chaos_steps.dart';

/// Daravel's PostgreSQL client on a network that does its worst: a proxy
/// (`support/chaos_proxy.dart`, a program of its own) cuts, halves, stalls and
/// chops the bytes between it and a real server, at any byte of what an
/// application does (`support/chaos_steps.dart`). After each time
/// `ChaosWorld.run` compares what the application was told with what the
/// database holds, and looks at what the next user of the pool gets.
///
/// Runs when `DARAVEL_TEST_PG` is set. `DARAVEL_CHAOS_SECONDS` adds a random
/// run of that many seconds, `DARAVEL_CHAOS_WORLDS` of them at once (2);
/// `DARAVEL_CHAOS_SEED` repeats one, `DARAVEL_CHAOS_CLIENT=package` hurts
/// `package:postgres` instead. `DARAVEL_CHAOS_SHARED` says how many short reads
/// share a connection in it; each application has a number of its own without.
void main() {
  final environment = Platform.environment;
  final url = environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'postgres chaos (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  // A busy machine drops the first packet of a connection now and then, and
  // the kernel sends it again after a second.
  const patience = Duration(milliseconds: 2500);

  final seed =
      int.tryParse(environment['DARAVEL_CHAOS_SEED'] ?? '') ??
      Random().nextInt(1 << 31);

  ChaosWorld? shared;
  Future<ChaosWorld> world() async => shared ??= await ChaosWorld.open(
    url,
    connectTimeout: patience,
    queryTimeout: const Duration(milliseconds: 700),
  );
  tearDownAll(() => shared?.close());

  for (final (number, step) in chaosSteps.indexed) {
    test('${step.name}, hurt at many bytes', () async {
      final random = Random(seed + number);
      print('DARAVEL_CHAOS_SEED=$seed');
      final app = await world();
      app.tally.clear();
      final broken = <String>[];
      final watch = Stopwatch()..start();
      var runs = 0;
      final size = await measure(app, step);
      expect(app.violations, isEmpty, reason: 'without a fault');
      while (watch.elapsed < const Duration(milliseconds: 1500)) {
        final chaos = randomChaos(random, step, size, isDead: false);
        await hurt(app, step, chaos, broken);
        runs++;
      }
      // A network that is dead takes every time limit there is: once, for
      // some.
      if (const {'transaction', 'many at once', 'login'}.contains(step.name)) {
        final chaos = randomChaos(random, step, size, isDead: true);
        await hurt(app, step, chaos, broken);
        runs++;
      }
      print('$runs runs over $size bytes: ${app.tally}');
      expect(broken, isEmpty);
    });
  }

  /// An application of its own with one connection.
  Future<ChaosWorld> alone({
    bool tls = false,
    Duration queryTimeout = const Duration(milliseconds: 700),
  }) async {
    final world = await ChaosWorld.open(
      tls ? environment['DARAVEL_TEST_PG_TLS']! : url,
      pool: 1,
      tls: tls,
      client: PostgresDriver.clientOf(environment['DARAVEL_CHAOS_CLIENT']),
      connectTimeout: patience,
      queryTimeout: queryTimeout,
    );
    addTearDown(world.close);
    return world;
  }

  /// A transaction with one insert of [mark]: its error, or null, and which
  /// callback ran.
  Future<(Object?, List<String>)> commit(ChaosWorld world, int mark) async {
    final ran = <String>[];
    try {
      await world.db.transaction(() async {
        unawaited(world.db.afterCommit(() => ran.add('afterCommit')));
        world.db.afterRollback(() => ran.add('afterRollback'));
        await (await world.db.executor()).execute(
          r'INSERT INTO work VALUES ($1::bigint, 1)',
          [mark],
        );
      });
      return (null, ran);
    } catch (error) {
      return (error, ran);
    }
  }

  /// [commit] with [chaos] of the bytes its reply has, on a connection that is
  /// open and keeps its statements.
  Future<(Object?, List<String>, List<int>)> hurtCommit(
    ChaosWorld world,
    Chaos Function(int down) chaos,
  ) async {
    for (var i = 0; i < 4; i++) {
      await commit(world, world.mark()); // The first may meet a dead one.
    }
    await world.proxy.arm(const Chaos());
    await commit(world, world.mark());
    final down = (await world.proxy.stats())['down']! as int;
    final mark = world.mark();
    await world.proxy.arm(chaos(down));
    final (error, ran) = await commit(world, mark);
    await world.proxy.heal();
    return (error, ran, await world.rowsOf(mark));
  }

  test('a COMMIT that the server has confirmed is a success, also when the '
      'connection ends with the answer', () async {
    final world = await alone();
    for (var i = 0; i < 20; i++) {
      final (error, ran, rows) = await hurtCommit(
        world,
        (down) => Chaos(act: i.isEven ? 'glue' : 'cut', at: down),
      );
      expect(rows, [1]);
      expect(ran, ['afterCommit'], reason: 'told: $error');
      expect(error, isNull);
    }
  });

  test('a COMMIT that the server has confirmed is a success, also when the '
      'server shuts down right after it', () async {
    final world = await alone();
    for (var i = 0; i < 4; i++) {
      await commit(world, world.mark());
    }
    await world.proxy.arm(const Chaos());
    await commit(world, world.mark());
    final down = (await world.proxy.stats())['down']! as int;

    // The network holds the answer to COMMIT (18 bytes) for a while.
    await world.proxy.arm(
      Chaos(act: 'stall', at: down - 18, ms: 5000, mode: 'merge'),
    );
    final mark = world.mark();
    final committing = commit(world, mark);
    while ((await world.rowsOf(mark)).isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // As `pg_ctl stop -m fast` does to every session.
    await world.see(
      'SELECT pg_terminate_backend(pid) FROM pg_stat_activity '
      "WHERE application_name LIKE '${world.app}%'",
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await world.proxy.heal();
    final (error, ran) = await committing;
    expect(ran, ['afterCommit'], reason: 'told: $error');
    expect(error, isNull);
  });

  test('a connection lost during COMMIT is reported as unknown, until the '
      'server has said that it is done', () async {
    final world = await alone();
    final wrong = <String>[];
    // `C` of COMMIT has 12 bytes and `Z` 6. A network that is dead takes every
    // time limit there is.
    for (final act in ['cut', 'half', 'reset', 'hole']) {
      for (final left in act == 'hole' ? [18, 6] : [18, 17, 7, 6, 1]) {
        final (error, ran, rows) = await hurtCommit(
          world,
          (down) => Chaos(act: act, at: down - left),
        );
        if (rows.isEmpty) {
          // Cut in front of the answer: COMMIT may not have got through.
          expect((left, act != 'hole', '$ran'), (18, true, '[afterRollback]'));
          expect(error, isNotNull);
          continue;
        }
        // A reset may take along what the kernel had not handed on yet.
        final isRight = left <= 6 && (act != 'reset' || error == null)
            ? error == null && '$ran' == '[afterCommit]'
            : error is UnknownCommitException &&
                  saysUnknown(error) &&
                  // What it was before it had a type of its own.
                  (act == 'hole'
                      ? error is TimeoutException
                      : error is pg.PgException) &&
                  '$ran' == '[afterRollback]';
        if (!isRight) {
          wrong.add('$act, $left bytes missing: "$error", $ran');
        }
      }
    }
    expect(wrong, isEmpty);
  });

  test('a cancel that comes late does not hit the next statement', () async {
    final world = await alone();
    for (var wait = 20; wait <= 200; wait += 20) {
      final mark = world.mark();
      final token = CancellationToken();
      await world.proxy.arm(Chaos(cancel: 'late', cancelMs: wait));
      // The statement waits for a lock, which is free once the proxy has the
      // cancel. Its answer overtakes that, unless the machine is busy.
      await world.see('SELECT pg_advisory_lock($mark)');
      final late = token.run(
        () => world.driver.select(
          r'SELECT $1::int AS mark, pg_advisory_xact_lock($1::int)',
          [mark],
        ),
      );
      final ended = expectLater(
        late
            .then<Object?>((rows) => rows.single['mark'])
            .onError<pg.ServerException>(
              (error, _) => error.code == '57014' ? mark : error,
            ),
        completion(mark),
      );
      while ((await world.see(
        "SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND NOT granted "
        'AND objid = $mark',
      )).isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      token.cancel('too late');
      while ((await world.proxy.stats())['cancels'] == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await world.see('SELECT pg_advisory_unlock($mark)');
      await ended;
      final next = await world.driver.select(
        r'SELECT $1::int AS mark, pg_sleep(0.25)',
        [-mark],
      );
      expect(next.single['mark'], -mark);
      expect((await world.proxy.stats())['cancels'], 1);
    }
  });

  test('a statement that the server has confirmed is a success, also when '
      'its cancel hangs', () async {
    final world = await alone();
    final mark = world.mark();
    await world.proxy.arm(const Chaos(cancel: 'swallow'));
    final token = CancellationToken()
      ..expireIn(const Duration(milliseconds: 100), 'too late');
    Object? told;
    try {
      // Done 100 ms after its limit; the answer comes at once.
      await token.run(
        () => world.driver.execute(
          r'INSERT INTO work SELECT $1::bigint, 1 FROM pg_sleep(0.2)',
          [mark],
        ),
      );
    } catch (error) {
      told = error;
    }
    await world.proxy.heal();
    expect(await world.rowsOf(mark), [1]);
    expect(told, isNull);
  });

  test('a connection keeps no more statements than it may, also of those '
      'that fail', () async {
    final world = await alone();
    await world.see('CREATE UNIQUE INDEX ON ${world.schema}.work (body)');
    await world.driver.execute("INSERT INTO work VALUES (0, 0, 'taken')");
    for (var i = 0; i < 150; i++) {
      for (var run = 0; run < 3; run++) {
        await expectLater(
          world.driver.execute(
            'INSERT INTO work VALUES (\$1::bigint, $i, \$2)',
            [i, 'taken'],
          ),
          throwsA(anything),
        );
      }
    }
    final rows = await world.driver.select(
      'SELECT count(*)::int AS n FROM pg_prepared_statements',
    );
    expect(
      rows.single['n'],
      lessThanOrEqualTo(PostgresDriver.defaultStatementCacheSize),
    );
  });

  test('a big statement over TLS that the network swallows ends', () async {
    final world = await alone(tls: true);
    await world.proxy.arm(const Chaos(act: 'hole', dir: 'up', at: 1000000));
    final mark = world.mark();
    await world.claim('insert', mark, [1], () async {
      await world.driver.execute(
        r'INSERT INTO work VALUES ($1::bigint, 1, $2)',
        [mark, 'x' * 30000000],
      );
    });
    expect(world.violations, isEmpty);
    await world.proxy.heal();
    expect(await world.rowsOf(mark), isEmpty);
  }, skip: (environment['DARAVEL_TEST_PG_TLS'] ?? '').isEmpty);

  test('close() ends a statement that has no answer', () async {
    final world = await alone(queryTimeout: const Duration(seconds: 30));
    await world.proxy.arm(const Chaos(act: 'hole'));
    final statement = expectLater(
      world.driver.select('SELECT 1'),
      throwsA(anything),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await world.db.closeAll().timeout(const Duration(seconds: 8));
    await statement.timeout(const Duration(seconds: 1));
    await world.proxy.heal();
  });

  final seconds = int.tryParse(environment['DARAVEL_CHAOS_SECONDS'] ?? '') ?? 0;
  test(
    'at random for $seconds s',
    () async {
      final client = PostgresDriver.clientOf(
        environment['DARAVEL_CHAOS_CLIENT'],
      );
      final worlds = int.tryParse(environment['DARAVEL_CHAOS_WORLDS'] ?? '');
      final shared = int.tryParse(environment['DARAVEL_CHAOS_SHARED'] ?? '');
      final broken = <String>[];
      final tally = <String, int>{};
      final watch = Stopwatch()..start();
      print('DARAVEL_CHAOS_SEED=$seed, client ${client.name}');
      Future<void> one(int number) async {
        final random = Random(seed + number);
        while (watch.elapsed.inSeconds < seconds) {
          final world = await ChaosWorld.open(
            url,
            client: client,
            pool: 1 + random.nextInt(4),
            sharedReads: shared ?? const [0, 2, 8, 8][random.nextInt(4)],
            connectTimeout: patience,
            queryTimeout: const Duration(milliseconds: 500),
          );
          // A new application now and then, so that a pool that is closing is
          // looked at too.
          for (var i = 0; i < 40 && watch.elapsed.inSeconds < seconds; i++) {
            final step = chaosSteps[random.nextInt(chaosSteps.length)];
            if (step.isBig && random.nextInt(4) != 0) {
              continue;
            }
            await _connectionTable();
            final found = <String>[];
            final size = await measure(world, step);
            found.addAll([
              for (final violation in world.violations)
                '${step.name} without a fault: $violation',
            ]);
            for (var j = 0; j < 4; j++) {
              await hurt(world, step, randomChaos(random, step, size), found);
              tally['runs'] = (tally['runs'] ?? 0) + 1;
            }
            for (final text in found) {
              broken.add(text);
              print(
                'BROKEN (pool ${world.pool}, ${world.sharedReads} shared) '
                '$text',
              );
            }
          }
          world.violations.clear();
          await world.close();
          for (final violation in world.violations) {
            broken.add('close: $violation');
            print('BROKEN close: $violation');
          }
          world.tally.forEach((k, v) => tally[k] = (tally[k] ?? 0) + v);
        }
      }

      // One that cannot go on says so; the others do.
      await Future.wait([
        for (var i = 0; i < (worlds ?? 2); i++)
          one(i).catchError((Object error, StackTrace stack) {
            broken.add('application $i ended: $error');
            print('BROKEN ${broken.last}\n$stack');
          }),
      ]);
      for (final key in tally.keys.toList()..sort()) {
        print('${'${tally[key]}'.padLeft(8)}  $key');
      }
      expect(broken, isEmpty);
    },
    skip: seconds == 0 ? 'DARAVEL_CHAOS_SECONDS is not set' : null,
    timeout: Timeout(Duration(seconds: seconds + 300)),
  );
}

/// Waits while the kernel's table of connections, which every program on the
/// machine shares, is filling up: a closed connection stays in it for two
/// minutes.
Future<void> _connectionTable() async {
  final count = File('/proc/sys/net/netfilter/nf_conntrack_count');
  while (count.existsSync() &&
      (int.tryParse(count.readAsStringSync().trim()) ?? 0) > 80000) {
    await Future<void>.delayed(const Duration(seconds: 5));
  }
}

/// The bytes that [step] sends and gets when nothing is wrong.
Future<({int up, int down})> measure(ChaosWorld world, ChaosStep step) async {
  await step.before?.call(world);
  final stats = await world.run(const Chaos(), step.run);
  return (up: stats['up']! as int, down: stats['down']! as int);
}

/// Runs [step] under [chaos], and adds what it broke to [broken].
Future<void> hurt(
  ChaosWorld world,
  ChaosStep step,
  Chaos chaos,
  List<String> broken,
) async {
  await step.before?.call(world);
  await world.run(chaos, step.run);
  for (final violation in world.violations) {
    broken.add('${step.name} with $chaos: $violation');
  }
}

/// A fault for [step], which moves [size] bytes: two in five near
/// the last byte, where a COMMIT and its answer are. With [isDead] the network
/// goes dead there, without it never; either when it is null.
Chaos randomChaos(
  Random random,
  ChaosStep step,
  ({int up, int down}) size, {
  bool? isDead,
}) {
  const acts = [
    ...['cut', 'cut', 'cut', 'glue', 'reset', 'reset', 'reset', 'half', 'half'],
    ...['half', 'orphan', 'orphan', 'stall', ..._dead],
  ];
  const modes = ['whole', 'whole', 'whole', 'bytes', 'chop', 'merge'];
  const cancels = ['pass', 'pass', 'refuse', 'late', 'linger', 'swallow'];
  final isUp = random.nextInt(5) < 2;
  final total = isUp ? size.up : size.down;
  final near = min(total + 1, 60);
  final at = switch (random.nextInt(5)) {
    0 || 2 => max(0, total - random.nextInt(near)),
    1 when step.isBig => random.nextInt(near),
    _ => random.nextInt(total + 1),
  };
  final act = switch (isDead) {
    null => acts[random.nextInt(acts.length)],
    true => _dead[random.nextInt(_dead.length)],
    false => acts[random.nextInt(acts.length - _dead.length)],
  };
  final waits = isDead != true && step.isSlow && random.nextInt(3) == 0;
  return Chaos(
    act: waits ? 'await-cancel' : act,
    dir: waits || !isUp ? 'down' : 'up',
    at: at,
    ms: random.nextInt(30),
    mode: modes[random.nextInt(modes.length)],
    cancel: step.isSlow
        ? cancels[random.nextInt(cancels.length - (isDead == false ? 1 : 0))]
        : 'pass',
    cancelMs: random.nextInt(120),
    seed: random.nextInt(1 << 31),
  );
}

const _dead = ['hole', 'freeze'];
