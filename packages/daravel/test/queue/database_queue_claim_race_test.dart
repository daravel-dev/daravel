import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// Holds the next UPDATE that a [GatedDriver] runs after [arm], until
/// [open]: a worker's claim, between its SELECT and its UPDATE.
final class ClaimGate {
  bool _armed = false;
  final Completer<void> _reached = Completer<void>();
  final Completer<void> _open = Completer<void>();

  /// Holds the next UPDATE.
  void arm() => _armed = true;

  /// Completes once the held UPDATE is waiting.
  Future<void> get reached => _reached.future;

  /// Lets the held UPDATE run.
  void open() => _open.complete();

  Future<void> _pass(String sql) async {
    if (!_armed || !sql.trimLeft().toUpperCase().startsWith('UPDATE')) {
      return;
    }
    _armed = false;
    _reached.complete();
    await _open.future;
  }
}

/// A driver whose UPDATEs pass a [ClaimGate] first.
final class GatedDriver implements DatabaseDriver {
  /// [inner], with its UPDATEs held by [gate] when it is armed.
  GatedDriver(this._inner, this.gate);

  final DatabaseDriver _inner;

  /// The gate the UPDATEs pass.
  final ClaimGate gate;

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    await gate._pass(sql);
    return _inner.execute(sql, bindings);
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _inner.transaction(body);
}

/// Opens a fresh [DatabaseManager] whose driver is a [GatedDriver] on
/// [gate].
typedef GatedOpener = DatabaseManager Function(ClaimGate gate);

final class Ping extends Job {
  const Ping();

  @override
  String get jobName => 'ping';

  @override
  Map<String, Object?> toJson() => const {};

  @override
  Future<void> handle(JobContext context) async {}
}

/// #766: a worker's claim compares what it read. A row that another worker
/// reserved, ran and released between this worker's SELECT and its UPDATE
/// is passed over, not claimed with the attempts it read or before the
/// release's delay. Database-independent (`daravel_mysql`'s
/// `orm_matrix_test.dart` runs it on MySQL and MariaDB).
void databaseQueueClaimRaceTests(GatedOpener open) {
  late DatabaseManager db;
  late ClaimGate gate;
  const table = 'claim_race_jobs';
  final start = DateTime.utc(2027, 1, 1);
  const retryAfter = Duration(seconds: 10);

  setUp(() async {
    gate = ClaimGate();
    db = open(gate);
    final schema = await freshSchema(db, [table]);
    await schema.create(table, (t) {
      t.id();
      t.string('queue').index();
      t.longText('payload');
      t.tinyInteger('attempts').unsigned();
      t.unsignedInteger('reserved_at').nullable();
      t.unsignedInteger('available_at');
      t.unsignedInteger('created_at');
    });
  });
  tearDown(() async {
    await freshSchema(db, [table]);
    await db.closeAll();
  });

  /// A worker whose clock reads [at].
  DatabaseQueue worker(DateTime Function() at) => DatabaseQueue(
    db,
    table: table,
    retryAfter: retryAfter,
    clock: at,
    isKnownJob: (name) => name == 'ping',
  );

  int seconds(DateTime at) => at.millisecondsSinceEpoch ~/ 1000;

  Future<Map<String, Object?>> row(Object id) async =>
      (await db.table(table).where('id', id).first())!;

  int column(Map<String, Object?> row, String name) =>
      (row[name]! as num).toInt();

  /// Starts [c]'s pop and holds it between its SELECT and its claim; the
  /// returned future completes once [c] is let through ([ClaimGate.open]).
  Future<Future<QueuedJob?>> heldPop(DatabaseQueue c) async {
    gate.arm();
    final popped = c.pop('default');
    await gate.reached;
    return popped;
  }

  test('a row released with a delay since the read is passed over: the '
      'delay holds', () async {
    final c = worker(() => start);
    final b = worker(() => start);
    final id = await b.push(JobPayload.forJob(const Ping()), queue: 'default');

    final cPop = await heldPop(c);
    final taken = (await b.pop('default'))!;
    expect(taken.attempts, 1);
    await b.release(taken, const Duration(seconds: 60));
    gate.open();

    expect(await cPop, isNull, reason: 'the row is not due for 60 s');
    final after = await row(id);
    expect(after['reserved_at'], isNull);
    expect(column(after, 'attempts'), 1);
    expect(column(after, 'available_at'), seconds(start) + 60);

    final later = worker(() => start.add(const Duration(seconds: 60)));
    expect((await later.pop('default'))!.attempts, 2);
  });

  test('a row released at once since the read is passed over: no claim '
      'with the attempts read', () async {
    final c = worker(() => start);
    final b = worker(() => start);
    final id = await b.push(JobPayload.forJob(const Ping()), queue: 'default');

    final cPop = await heldPop(c);
    final taken = (await b.pop('default'))!;
    await b.release(taken, Duration.zero);
    gate.open();

    expect(await cPop, isNull, reason: 'its attempts changed since the read');
    final after = await row(id);
    expect(after['reserved_at'], isNull);
    expect(column(after, 'attempts'), 1);

    final next = (await c.pop('default'))!;
    expect(next.id, id);
    expect(next.attempts, 2, reason: 'counted from the row, not the read');
  });

  test('an exhausted row (attempts at 255, which no longer grow) released '
      'with a delay since the read is passed over', () async {
    final c = worker(() => start);
    final b = worker(() => start);
    final id = await db.table(table).insertGetId(<String, Object?>{
      'queue': 'default',
      'payload': JobPayload.forJob(const Ping()).encode(),
      'attempts': 255,
      'reserved_at': null,
      'available_at': seconds(start),
      'created_at': seconds(start),
    });

    final cPop = await heldPop(c);
    final taken = (await b.pop('default'))!;
    expect(taken.attemptsExhausted, isTrue);
    await b.release(taken, const Duration(seconds: 60));
    gate.open();

    expect(await cPop, isNull, reason: 'the row is not due for 60 s');
    final after = await row(id!);
    expect(after['reserved_at'], isNull);
    expect(column(after, 'attempts'), 255);
  });

  test('a stale reservation read is not claimed once another worker, whose '
      'clock is behind, reserved the row again at the same second', () async {
    // A and B at t0; C past t0 + retry_after, so it reads A's reservation
    // as stale.
    final a = worker(() => start);
    final b = worker(() => start);
    final c = worker(() => start.add(retryAfter + const Duration(seconds: 1)));
    final id = await a.push(JobPayload.forJob(const Ping()), queue: 'default');
    final first = (await a.pop('default'))!;

    final cPop = await heldPop(c);
    await a.release(first, Duration.zero);
    final second = (await b.pop('default'))!;
    expect(second.attempts, 2);
    expect(column(await row(id), 'reserved_at'), seconds(start));
    gate.open();

    expect(await cPop, isNull, reason: "B's reservation, not the one read");
    expect(await b.owns(second), isTrue);
    expect(column(await row(id), 'attempts'), 2);
  });

  test('without a race, a row is claimed as before', () async {
    final c = worker(() => start);
    await c.push(JobPayload.forJob(const Ping()), queue: 'default');
    final job = (await c.pop('default'))!;
    expect(job.attempts, 1);
    expect(await c.pop('default'), isNull);
    final stale = worker(() => start.add(retryAfter));
    expect((await stale.pop('default'))!.attempts, 2);
  });
}

void main() {
  group('sqlite', () {
    databaseQueueClaimRaceTests(
      (gate) => DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
        drivers: {
          'sqlite': (name, connection) =>
              GatedDriver(SqliteDriver.fromConfig(name, connection), gate),
        },
      ),
    );
  });
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql', () {
      databaseQueueClaimRaceTests((gate) {
        final plain = postgresFromUrl(url);
        return DatabaseManager(
          plain.config,
          drivers: {
            'pgsql': (name, connection) =>
                GatedDriver(PostgresDriver.fromConfig(name, connection), gate),
          },
        );
      });
    }, tags: 'integration');
  }
}
