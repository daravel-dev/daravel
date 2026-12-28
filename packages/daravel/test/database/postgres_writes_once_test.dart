@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/chaos_client.dart';
import 'support/test_databases.dart';

/// Every plain write runs once and its caller is told the truth, while the
/// statements the client keeps go stale, the statement in front of a write is
/// refused, writes are cancelled and connections are cut. No table has a unique
/// key that would hide a second run: a trigger writes a line for each.
///
/// Runs when `DARAVEL_TEST_PG` is set, and through a pooler with
/// `DARAVEL_TEST_PGBOUNCER`, for some seconds in all. `DARAVEL_ONCE_SECONDS`
/// is how long each test goes on instead, `DARAVEL_ONCE_SEED` what it chooses
/// by; the order in which things happen is another one in each run all the
/// same.
///
/// `DARAVEL_ONCE_PGBOUNCER` is the URL of one more PgBouncer, in transaction
/// mode, to cut the connections between it and PostgreSQL: its server is this
/// machine at its own port + 1, where the test puts a proxy
/// (`server_login_retry = 1`, or it refuses clients for 15 s after each login
/// that was cut).
void main() {
  final environment = Platform.environment;
  final shared = environment['DARAVEL_TEST_PG'];
  if (shared == null || shared.isEmpty) {
    test('writes once (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  final seconds = int.tryParse(environment['DARAVEL_ONCE_SECONDS'] ?? '');
  final seed =
      int.tryParse(environment['DARAVEL_ONCE_SEED'] ?? '') ??
      (seconds == null ? 1 : Random().nextInt(1 << 30));
  final time = seconds == null
      ? const Duration(milliseconds: 2200)
      : Duration(seconds: seconds);

  // A superuser may call every function, also a revoked one.
  const role = 'daravel_writes_once';
  late final String url;
  setUpAll(() async {
    Future<void> admin(String sql) async {
      final db = postgresFromUrl(shared);
      try {
        await db.unprepared(sql);
      } finally {
        await db.closeAll();
      }
    }

    // One that a killed run left may still have rights in its database.
    await admin('''
DO \$\$ BEGIN CREATE ROLE $role LOGIN PASSWORD 'secret';
EXCEPTION WHEN duplicate_object THEN NULL; END \$\$''');
    addTearDown(() => admin('DROP ROLE $role'));
    url = await ownPostgresDatabase(shared, 'writes_once');
  });

  const direct = 'Each write runs once';
  const cut = 'and one is in doubt only when its connection was cut';
  const variable = 'DARAVEL_TEST_PGBOUNCER';
  const behind = 'DARAVEL_ONCE_PGBOUNCER';
  for (final (name, pooler, isCut) in [
    (direct, null, false),
    ('$direct, $cut', null, true),
    ('$direct, through a pooler', variable, false),
    ('$direct, through a pooler, $cut', variable, true),
    ('$direct, through a pooler, $cut behind it', behind, true),
  ]) {
    test(
      name,
      () async {
        final database = Uri.parse(url).path;
        var address = pooler != null
            // The pooler knows no role but that of its URL.
            ? Uri.parse(environment[pooler]!).replace(path: database)
            : Uri.parse(url).replace(userInfo: '$role:secret');
        ChaosProxy? proxy;
        if (pooler == behind) {
          final server = Uri.parse(shared);
          proxy = await ChaosProxy.start(
            server.host,
            server.port,
            at: address.port + 1,
          );
          addTearDown(proxy.stop);
        } else if (isCut) {
          proxy = await ChaosProxy.start(address.host, address.port);
          addTearDown(proxy.stop);
          address = address.replace(host: proxy.host, port: proxy.port);
        }
        final writes = _Writes(
          open: () => postgresFromUrl('$address', pool: 6),
          admin: postgresFromUrl(url),
          proxy: proxy,
          seed: seed,
        );
        addTearDown(writes.close);
        await writes.prepare(role);
        await writes.run(
          time,
          isEnough: () =>
              writes.count(_Told.success) > 100 &&
              writes.count(_Told.cancelled) > 0 &&
              writes.count(_Told.failure) > 0 &&
              (!isCut || writes.count(_Told.doubt) > 0),
        );
        final wrong = await writes.judge();
        final told = 'DARAVEL_ONCE_SEED=$seed\n${writes.summary}';
        printOnFailure(told);
        if (seconds != null) {
          print(told);
        }
        expect(wrong, isEmpty, reason: wrong.take(20).join('\n'));
        expect(writes.count(_Told.success), greaterThan(100));
        expect(writes.count(_Told.cancelled), greaterThan(0));
        expect(writes.count(_Told.failure), greaterThan(0));
        expect(writes.count(_Told.doubt), isCut ? greaterThan(0) : 0);
      },
      skip: pooler != null && (environment[pooler] ?? '').isEmpty
          ? '$pooler not set'
          : null,
      timeout: Timeout(time * 2 + const Duration(minutes: 1)),
    );
  }
}

/// What the caller of a write was told.
enum _Told {
  /// It has run.
  success,

  /// It failed, and nothing of it is there.
  failure,

  /// Its caller had given it up.
  cancelled,

  /// Nobody knows.
  doubt,
}

/// One write, which leaves a line [op], [marker] in `once_log` for each run.
final class _Write {
  _Write(this.op, this.marker);

  final String op;
  final int marker;
  late _Told told;

  /// The rows it changed, as its caller was told, and the `id` it was given.
  int changed = 1;
  Object? id;
  Object? error;

  @override
  String toString() =>
      '$op $marker was told ${told.name}'
      '${told == _Told.success ? ' ($changed changed, id $id)' : ': $error'}';
}

final class _Writes {
  _Writes({
    required this.open,
    required this.admin,
    required this.proxy,
    required this.seed,
  });

  /// Opens the application.
  final DatabaseManager Function() open;

  /// An eye on the server, which owns the tables.
  final DatabaseManager admin;

  /// Where connections of [app] are cut; null for none.
  final ChaosProxy? proxy;
  final int seed;

  static const String _setConfig =
      'FUNCTION pg_catalog.set_config(text, text, boolean)';
  static const int _rows = 50;

  final List<_Write> _writes = [];

  /// Markers of rows that are there for certain, for a delete each.
  final List<int> _toDelete = [];
  int _markers = 0;

  /// The application of this round, and whether that is over.
  late DatabaseManager app;
  bool _isOver = false;
  final Map<String, int> _tally = {};

  int count(_Told told) => _writes.where((w) => w.told == told).length;

  String get summary => [
    '${_writes.length} writes: '
        '${[for (final told in _Told.values) '${count(told)} ${told.name}'].join(', ')}',
    for (final MapEntry(:key, :value) in _tally.entries) '$value x $key',
  ].join('\n');

  void _note(String what) => _tally[what] = (_tally[what] ?? 0) + 1;

  Future<void> close() async {
    await proxy?.heal();
    await admin.closeAll();
  }

  Future<void> prepare(String role) => admin.unprepared('''
DROP TABLE IF EXISTS once_work, once_row, once_log, once_dial;
CREATE TABLE once_dial (mode int);
INSERT INTO once_dial VALUES (4);
CREATE TABLE once_log (op text, marker bigint, id bigint);
CREATE TABLE once_work (id bigserial, marker int, note text);
CREATE INDEX ON once_work (marker);
CREATE TABLE once_row (id int PRIMARY KEY, marker int, note text);
INSERT INTO once_row (id) SELECT generate_series(1, $_rows);
-- What an application's own trigger may do to the session, by the dial.
CREATE OR REPLACE FUNCTION once_trouble() RETURNS trigger LANGUAGE plpgsql AS \$\$
DECLARE dial int;
BEGIN
  SELECT mode INTO dial FROM once_dial;
  IF dial = 1 AND random() < 0.2 THEN
    EXECUTE 'DEALLOCATE ALL';
  ELSIF dial = 2 AND random() < 0.3 THEN
    PERFORM pg_sleep(random() * 0.02);
  ELSIF dial = 3 AND random() < 0.2 THEN
    PERFORM set_config('plan_cache_mode', 'force_generic_plan', false);
  ELSIF dial = 4 AND random() < 0.2 THEN
    RAISE EXCEPTION 'refused by the trigger';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END \$\$;
-- Through jsonb: PL/pgSQL keeps the types of the columns it names.
CREATE OR REPLACE FUNCTION once_log() RETURNS trigger LANGUAGE plpgsql AS \$\$
DECLARE changed jsonb;
BEGIN
  IF TG_OP = 'DELETE' THEN changed := to_jsonb(OLD);
  ELSE changed := to_jsonb(NEW); END IF;
  INSERT INTO once_log VALUES
    (TG_OP, (changed->>'marker')::bigint, (changed->>'id')::bigint);
  RETURN NULL;
END \$\$;
CREATE TRIGGER trouble BEFORE INSERT OR DELETE ON once_work
  FOR EACH ROW EXECUTE FUNCTION once_trouble();
CREATE TRIGGER trouble BEFORE UPDATE ON once_row
  FOR EACH ROW EXECUTE FUNCTION once_trouble();
CREATE TRIGGER log AFTER INSERT OR DELETE ON once_work
  FOR EACH ROW EXECUTE FUNCTION once_log();
CREATE TRIGGER log AFTER UPDATE ON once_row
  FOR EACH ROW EXECUTE FUNCTION once_log();
GRANT ALL ON once_work, once_work_id_seq, once_row, once_log, once_dial TO $role;
''');

  /// Rounds of an application each: a connection that was refused `set_config`
  /// puts nothing in front of its writes any more. They go on for [time], and
  /// on a busy machine until the writes are enough to judge by.
  Future<void> run(Duration time, {required bool Function() isEnough}) async {
    const round = Duration(milliseconds: 700);
    const longest = Duration(seconds: 45);
    final watch = Stopwatch()..start();
    final random = Random(seed);
    while (watch.elapsed < time || !isEnough() && watch.elapsed < longest) {
      app = open();
      _isOver = false;
      final over = Timer(round, () => _isOver = true);
      try {
        await Future.wait([
          for (var i = 0; i < 10; i++) _write(Random(random.nextInt(1 << 30))),
          _change(random, round * 0.6),
          if (proxy case final proxy?) _cut(proxy, random),
        ]);
      } finally {
        over.cancel();
        _isOver = true;
        await app.closeAll();
      }
    }
  }

  Future<void> _write(Random random) async {
    while (!_isOver) {
      final marker = ++_markers;
      final note = 'x' * random.nextInt(30);
      final (write, work) = switch (random.nextInt(6)) {
        0 || 1 => (
          _Write('INSERT', marker),
          (_Write write) async {
            await app.table('once_work').insert({
              'marker': marker,
              'note': note,
            });
          },
        ),
        2 => (
          _Write('INSERT', marker),
          (_Write write) async {
            write.id = await app.table('once_work').insertGetId({
              'marker': marker,
              'note': note,
            });
          },
        ),
        3 when _toDelete.isNotEmpty => (
          _Write('DELETE', _toDelete.removeLast()),
          (_Write write) async {
            write.changed = await app
                .table('once_work')
                .where('marker', '=', write.marker)
                .delete();
          },
        ),
        _ => (
          _Write('UPDATE', marker),
          (_Write write) async {
            write.changed = await app
                .table('once_row')
                .where('id', '=', 1 + random.nextInt(_rows))
                .update({'marker': marker, 'note': note});
          },
        ),
      };
      final token = CancellationToken();
      final timer = random.nextInt(4) == 0
          ? Timer(Duration(microseconds: random.nextInt(9000)), token.cancel)
          : null;
      try {
        await token.run(() => work(write));
        write.told = _Told.success;
        if (write.op == 'INSERT') {
          _toDelete.add(write.marker);
        }
      } on Object catch (error) {
        write
          ..error = error
          ..told = switch (error) {
            OperationCancelledException() => _Told.cancelled,
            UnknownWriteException() => _Told.doubt,
            _ => _Told.failure,
          };
        final line = '${rootOf(error)}'.split('\n').first;
        // Without what differs from one socket to the next.
        _note('${error.runtimeType}, ${line.split(', address').first}');
      } finally {
        timer?.cancel();
      }
      _writes.add(write);
    }
  }

  /// By what it changes: whether it is the other way round now.
  final Map<int, bool> _turned = {};

  /// What is next, so that each has its turn in a short run too.
  final List<int> _changes = [], _dials = [];

  static int _next(List<int> left, int kinds, Random random) {
    if (left.isEmpty) {
      left.addAll([for (var i = 0; i < kinds; i++) i]..shuffle(random));
    }
    return left.removeLast();
  }

  /// Makes what the sessions of [app] keep go stale. Nothing is revoked before
  /// [untouched] is over.
  Future<void> _change(Random random, Duration untouched) async {
    final watch = Stopwatch()..start();
    await admin.unprepared('GRANT EXECUTE ON $_setConfig TO PUBLIC');
    _turned[6] = false;
    while (!_isOver) {
      await Future<void>.delayed(
        Duration(milliseconds: 2 + random.nextInt(30)),
      );
      final what = _next(_changes, proxy == null ? 7 : 8, random);
      if (what == 6 && watch.elapsed < untouched) {
        continue;
      }
      final on = _turned[what] = !(_turned[what] ?? false);
      await admin.unprepared(switch (what) {
        0 || 1 => 'UPDATE once_dial SET mode = ${_next(_dials, 5, random)}',
        2 =>
          'ALTER TABLE once_work ALTER note TYPE ${on ? 'varchar(99)' : 'text'}',
        // A kept `RETURNING "id"` is refused then (0A000).
        3 =>
          'TRUNCATE once_work; '
              'ALTER TABLE once_work ALTER id TYPE ${on ? 'int' : 'bigint'}',
        4 => 'ALTER TABLE once_row ALTER marker TYPE ${on ? 'bigint' : 'int'}',
        5 =>
          on
              ? 'ALTER TABLE once_row DROP CONSTRAINT once_row_pkey'
              : 'ALTER TABLE once_row ADD PRIMARY KEY (id)',
        6 =>
          on
              ? 'REVOKE EXECUTE ON $_setConfig FROM PUBLIC'
              : 'GRANT EXECUTE ON $_setConfig TO PUBLIC',
        _ =>
          'SELECT pg_terminate_backend(pid) FROM ('
              'SELECT pid FROM pg_stat_activity WHERE pid <> pg_backend_pid() '
              'AND datname = current_database() '
              "AND query LIKE '%once_%' AND query NOT LIKE '%pg_stat_activity%' "
              'ORDER BY random() LIMIT 1) one',
      });
    }
  }

  /// Hurts one connection after the other, at any byte.
  Future<void> _cut(ChaosProxy proxy, Random random) async {
    const acts = ['cut', 'cut', 'glue', 'reset', 'half', 'orphan', 'hole'];
    while (!_isOver) {
      await proxy.arm(
        Chaos(
          act: acts[random.nextInt(acts.length)],
          dir: random.nextBool() ? 'up' : 'down',
          at: random.nextInt(4000),
          ms: random.nextInt(30),
          mode: random.nextInt(4) == 0 ? 'chop' : 'whole',
          seed: random.nextInt(1 << 30),
        ),
      );
      await Future<void>.delayed(
        Duration(milliseconds: 40 + random.nextInt(80)),
      );
    }
    await proxy.heal();
  }

  /// Whether [error] is one that a write of which nothing ran may fail with:
  /// the trigger's own, or, where connections are cut, that the server is out
  /// of reach.
  bool _isDeserved(Object? error) => switch (error) {
    DatabaseUnreachableException() => proxy != null,
    QueryException(previous: pg.ServerException(:final code, :final trace))
        // `set_config` is refused in front of a write too: not for its caller.
        when (code == 'P0001' || code == '42501') &&
            (trace ?? '').contains('once_trouble') =>
      true,
    // The last words of the server or of the pooler, of a login that broke off
    // (28P01) and of a statement that was not handed on (08P01). Of the first
    // login of an application they come as they are.
    QueryException(previous: final pg.ServerException last) ||
    final pg.ServerException last =>
      proxy != null && last.severity == pg.Severity.fatal,
    _ => false,
  };

  /// What was told and is not so.
  Future<List<String>> judge() async {
    // The server may still be at a write whose connection was cut.
    final watch = Stopwatch()..start();
    while ((await admin.select(
      'SELECT 1 FROM pg_stat_activity WHERE pid <> pg_backend_pid() '
      "AND datname = current_database() AND state <> 'idle'",
    )).isNotEmpty) {
      if (watch.elapsed > const Duration(seconds: 20)) {
        return ['a session is still busy'];
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final runs = <(Object?, Object?), List<Object?>>{};
    for (final row in await admin.select('SELECT * FROM once_log')) {
      runs.putIfAbsent((row['op'], row['marker']), () => []).add(row['id']);
    }
    final wrong = <String>[];
    for (final write in _writes) {
      final ids = runs[(write.op, write.marker)] ?? const [];
      if (write.told == _Told.doubt || write.told == _Told.cancelled) {
        _note('${write.told.name}, and it ran ${ids.length} times');
      }
      final isRight = switch (write.told) {
        // A row that `TRUNCATE` took before is no row for a delete.
        _Told.success =>
          ids.length == write.changed &&
              (write.op == 'DELETE' || write.changed == 1) &&
              (write.id == null || write.id == ids.single),
        _Told.failure => ids.isEmpty && _isDeserved(write.error),
        _Told.cancelled => ids.length <= (proxy == null ? 0 : 1),
        _Told.doubt => proxy != null && ids.length <= 1,
      };
      if (!isRight) {
        wrong.add('$write, and it ran ${ids.length} times $ids');
      }
    }
    return wrong;
  }
}
