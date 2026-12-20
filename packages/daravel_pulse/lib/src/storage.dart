import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'config.dart';
import 'recorder.dart';

/// Where the recorders of every server keep what they saw, so that the
/// dashboard of any of them shows the whole cluster and a restart keeps
/// the history (`PULSE_STORAGE_DRIVER`). Without one (`process`, the
/// default) the data lives in the process.
abstract interface class PulseStorage {
  /// Writes [changes] ([PulseRecorder.takeChanges]): each minute and
  /// bucket in it replaces what its recorder wrote of it before. Changes
  /// taken before the last ones stored (a smaller `sequence`) are left
  /// out, and the result is false: give them back
  /// ([PulseRecorder.giveBack]) so that the next take has them.
  Future<bool> store(Map<String, Object?> changes);

  /// The reports ([PulseRecorder.report]) of every recorder that wrote
  /// something since [from], one per recorder, for [PulseSnapshot.build].
  Future<List<Map<String, Object?>>> reports({required DateTime from});
}

/// [PulseStorage] in the database (`PULSE_STORAGE_DRIVER=database`), in
/// the tables of [CreatePulseTables] on [connection] (`PULSE_DB_CONNECTION`,
/// the default connection when null). Each recorder writes its own rows
/// only, so servers never wait on one another; rows older than
/// [PulseRecorder.retention] are removed as the recorders write.
final class DatabasePulseStorage implements PulseStorage {
  /// Storage in [db].
  DatabasePulseStorage(this.db, {this.connection});

  /// The databases.
  final DatabaseManager db;

  /// The connection of the tables; the default one when null.
  final String? connection;

  static final Object _writing = Object();

  /// Whether the current code is a write of the storage: its own queries
  /// are not recorded.
  static bool get writing => Zone.current[_writing] == true;

  DateTime? _prunedAt;

  QueryBuilder _table(String name) => db.table(name, connection: connection);

  /// The most bytes of one group's JSON: longer, its texts are shortened.
  static const int maxGroupBytes = 60000;

  /// The most entries (a group of a bucket of a recorder) of one kind the
  /// dashboard reads, the newest: past them a card leaves the oldest out.
  static const int maxEntriesPerKind = 5000;

  /// Rows of one statement: under every driver's limit of bound values.
  static const int _chunk = 500;

  /// Inside a transaction of the application on [connection], nothing is
  /// written and the result is false: Pulse's write would be a savepoint
  /// of it, gone if it rolls back after the recorder forgot the changes.
  /// The next write, from the publish timer, has them.
  @override
  Future<bool> store(Map<String, Object?> changes) async {
    if (db.inTransactionOn(connection)) {
      return false;
    }
    return runZoned(() async {
      // The first writes of several servers at once can deadlock on
      // MySQL (gap locks of the delete before the insert): tried again.
      final stored = await db.transaction(
        () => _store(changes),
        connection: connection,
        attempts: 5,
      );
      if (stored) {
        // Outside the write's transaction: its locks stay short.
        await _prune(changes['instance']! as String);
      }
      return stored;
    }, zoneValues: {_writing: true});
  }

  Future<bool> _store(Map<String, Object?> changes) async {
    final instance = changes['instance']! as String;
    final sequence = changes['sequence']! as int;
    final worker = {
      'worker': changes['worker'],
      'sequence': sequence,
      'started_at': changes['started_at'],
      'reported_at': changes['reported_at'],
      'requests_total': changes['requests_total'],
      'in_flight': changes['in_flight'],
      'memory_bytes': changes['memory_bytes'],
    };
    // The recorder's own count, not the clock: a clock stepping back
    // loses nothing, and only a write taken before the last one stored is
    // left out (its recorder takes it again). The UPDATE locks the row
    // until the commit, so two writes of one recorder at once take turns,
    // and the second sees the first's sequence.
    //
    // A first write (no row yet: an instance is one process's) inserts,
    // and has nothing of its own to delete: on MySQL an UPDATE or DELETE
    // of rows not there takes gap locks, on which the first writes of
    // several servers at once deadlock.
    final first = !await _table('daravel_pulse_workers')
        .where('instance', instance)
        .exists();
    if (!first) {
      final updated = await _table('daravel_pulse_workers')
          .where('instance', instance)
          .where('sequence', '<', sequence)
          .update(worker);
      if (updated == 0) {
        return false;
      }
    } else {
      try {
        // In a savepoint: on PostgreSQL a failed statement would end the
        // whole transaction.
        await db.transaction(
          () =>
              _table('daravel_pulse_workers')
                  .insert({'instance': instance, ...worker}),
          connection: connection,
        );
      } on UniqueConstraintViolationException {
        // Another write of this recorder made the row first: this one is
        // taken again with the next.
        return false;
      }
    }
    final minutes = [
      for (final row in changes['minutes']! as List<Object?>)
        (row! as List<Object?>).cast<int>(),
    ];
    for (final part in _parts(minutes)) {
      if (!first) {
        await _table('daravel_pulse_minutes')
            .where('instance', instance)
            .whereIn('minute', [for (final row in part) row[0]])
            .delete();
      }
      await _table('daravel_pulse_minutes').insert([
        for (final row in part)
          {
            'instance': instance,
            'minute': row[0],
            'requests': row[1],
            'errors': row[2],
            'slow': row[3],
            'micros': row[4],
          },
      ]);
    }
    final buckets = [
      for (final bucket in changes['buckets']! as List<Object?>)
        bucket! as Map<String, Object?>,
    ];
    for (final part
        in first ? const <List<Map<String, Object?>>>[] : _parts(buckets)) {
      await _table('daravel_pulse_entries')
          .where('instance', instance)
          .whereIn('bucket_at', [for (final bucket in part) bucket['at']])
          .delete();
    }
    final rows = [
      for (final bucket in buckets)
        for (final kind in PulseRecorder.kinds)
          for (final group in (bucket[kind] as List<Object?>?) ?? const [])
            {
              'instance': instance,
              'bucket_at': bucket['at'],
              'kind': kind,
              'data': _fit(group),
            },
    ];
    for (final part in _parts(rows)) {
      await _table('daravel_pulse_entries').insert(part);
    }
    return true;
  }

  /// [group] as JSON of at most [maxGroupBytes] (a MySQL `TEXT` holds
  /// 65,535): its texts shortened when it is longer, so that one long
  /// group (a drift's description) never blocks the write of the rest.
  static String _fit(Object? group) {
    var data = jsonEncode(group);
    for (final max in const [4000, 500, 60]) {
      if (utf8.encode(data).length <= maxGroupBytes) {
        return data;
      }
      data = jsonEncode(_clip(group, max));
    }
    return data;
  }

  static Object? _clip(Object? value, int max) => switch (value) {
    final String text when text.length > max => '${text.substring(0, max)}…',
    final Map<Object?, Object?> map => {
      // The group's key stays whole: the dashboard merges by it.
      for (final MapEntry(:key, :value) in map.entries)
        key: key == 'key' ? value : _clip(value, max),
    },
    final List<Object?> list => [for (final item in list) _clip(item, max)],
    _ => value,
  };

  static Iterable<List<T>> _parts<T>(List<T> rows) sync* {
    for (var i = 0; i < rows.length; i += _chunk) {
      yield rows.sublist(
        i,
        i + _chunk > rows.length ? rows.length : i + _chunk,
      );
    }
  }

  /// Removes what is older than [PulseRecorder.retention]: tried at most
  /// once a minute per storage, done by one isolate of the cluster at a
  /// time (the one holding the `prune` lease, renewed for a minute before
  /// each piece), a few hundred rows per statement. A failure, or the
  /// lease taken over or run out, waits for the next minute. Each delete
  /// checks again that its rows are old and that the lease is still held,
  /// in the statement: a row written since it was chosen stays, and an
  /// isolate that stalled past its lease deletes nothing.
  Future<void> _prune(String holder) async {
    final at = Clock.now().toUtc();
    final now = at.millisecondsSinceEpoch;
    final last = _prunedAt;
    if (last != null && at.difference(last) < const Duration(minutes: 1)) {
      return;
    }
    _prunedAt = at;
    try {
      if (!await _lease(now, holder)) {
        return;
      }
      final oldest = now - PulseRecorder.retention.inMilliseconds;
      final List<(String, QueryBuilder Function(QueryBuilder rows))> pieces = [
        (
          'daravel_pulse_minutes',
          (QueryBuilder rows) => rows.where('minute', '<', oldest ~/ 60000),
        ),
        (
          'daravel_pulse_entries',
          (QueryBuilder rows) => rows.where(
            'bucket_at',
            '<=',
            oldest - PulseRecorder.bucket.inMilliseconds,
          ),
        ),
        (
          'daravel_pulse_workers',
          (QueryBuilder rows) => rows.where('reported_at', '<', oldest),
        ),
      ];
      for (final (table, old) in pieces) {
        if (!await _deleteOld(table, old, holder)) {
          return;
        }
      }
    } on Object {
      // Pruning is housekeeping: the write is stored.
    }
  }

  /// The `prune` lease while [holder] holds it, unexpired at [now].
  QueryBuilder _held(String holder, int now) =>
      _table('daravel_pulse_leases')
          .where('name', 'prune')
          .where('holder', holder)
          .where('expires_at', '>', now);

  /// Keeps the `prune` lease of [holder] a minute more from now; false when
  /// another isolate took it over, or it ran out.
  Future<bool> _renew(String holder) async {
    final now = Clock.now().millisecondsSinceEpoch;
    // MySQL counts the rows changed, not those matched: an expiry that
    // stays the same counts none, so the lease is read back.
    await _held(holder, now).update({'expires_at': now + 60000});
    return _held(holder, now).exists();
  }

  /// Takes the `prune` lease until a minute from [now], when nobody holds
  /// it.
  Future<bool> _lease(int now, String holder) async {
    final values = {'holder': holder, 'expires_at': now + 60000};
    final taken = await _table('daravel_pulse_leases')
        .where('name', 'prune')
        .where('expires_at', '<=', now)
        .update(values);
    if (taken > 0) {
      return true;
    }
    if (await _table('daravel_pulse_leases').where('name', 'prune').exists()) {
      return false;
    }
    try {
      await _table('daravel_pulse_leases').insert({'name': 'prune', ...values});
      return true;
    } on QueryException {
      // Another isolate made it first.
      return false;
    }
  }

  /// Deletes the rows of [table] that [old] selects, [_chunk] at a time,
  /// while [holder] keeps the lease; false when it lost it.
  Future<bool> _deleteOld(
    String table,
    QueryBuilder Function(QueryBuilder rows) old,
    String holder,
  ) async {
    while (true) {
      if (!await _renew(holder)) {
        return false;
      }
      final ids = [
        for (final row in await old(
          _table(table),
        ).select(['id']).orderBy('id').limit(_chunk).get())
          row['id'],
      ];
      if (ids.isEmpty) {
        return true;
      }
      await old(_table(table))
          .whereIn('id', ids)
          .whereExists(
            _held(holder, Clock.now().millisecondsSinceEpoch).select(['name']),
          )
          .delete();
      if (ids.length < _chunk) {
        return true;
      }
    }
  }

  /// Inside a transaction of the application on [connection], the reads
  /// are a savepoint of it: one that fails (the tables not made yet) does
  /// not end that transaction on PostgreSQL. An error that ended it all the
  /// same (MySQL rolls the whole transaction back on a deadlock, and on a
  /// lock wait timeout with `innodb_rollback_on_timeout`) is marked
  /// ([endedTransaction]): it must reach the application.
  @override
  Future<List<Map<String, Object?>>> reports({
    required DateTime from,
  }) => runZoned(() async {
    if (!db.inTransactionOn(connection)) {
      return _reports(from);
    }
    try {
      return await db.transaction(() => _reports(from), connection: connection);
    } on Object catch (error) {
      if (!await _transactionUsable()) {
        try {
          _ended[error] = true;
        } on ArgumentError {
          // A string or a number cannot be marked: a StateError can.
          throw StateError('The transaction ended with a Pulse read: $error');
        }
      }
      rethrow;
    }
  }, zoneValues: {_writing: true});

  static final Expando<bool> _ended = Expando<bool>('pulse ended');

  /// Whether [error], from [reports] inside a transaction of the
  /// application, ended that transaction: it must reach the application
  /// rather than be answered with a fallback, or its commit would seem to
  /// succeed.
  static bool endedTransaction(Object error) {
    try {
      return _ended[error] ?? false;
    } on ArgumentError {
      return false;
    }
  }

  /// Whether the transaction of the application still runs queries: not
  /// once a savepoint that could not be rolled back closed it.
  Future<bool> _transactionUsable() async {
    try {
      await db.select('SELECT 1', const <Object?>[], connection);
      return true;
    } on Object {
      return false;
    }
  }

  Future<List<Map<String, Object?>>> _reports(DateTime from) async {
    final start = from.millisecondsSinceEpoch;
    final reports = <String, Map<String, Object?>>{};
    Map<String, Object?> of(String instance) => reports.putIfAbsent(
      instance,
      () => {
        'worker': instance.split('#').first,
        'started_at': null,
        'requests_total': null,
        'in_flight': null,
        'memory_bytes': null,
        'reported_at': null,
        'minutes': <Object?>[],
        'buckets': <Object?>[],
      },
    );
    for (final row in await _table(
      'daravel_pulse_workers',
    ).where('reported_at', '>=', start).orderBy('instance').get()) {
      of('${row['instance']}').addAll({
        'worker': row['worker'],
        'started_at': _int(row['started_at']),
        'requests_total': _int(row['requests_total']),
        'in_flight': _int(row['in_flight']),
        'memory_bytes': row['memory_bytes'] == null
            ? null
            : _int(row['memory_bytes']),
        'reported_at': _int(row['reported_at']),
      });
    }
    for (final row in await _table(
      'daravel_pulse_minutes',
    ).where('minute', '>=', start ~/ 60000 - 1).orderBy('minute').get()) {
      (of('${row['instance']}')['minutes']! as List<Object?>).add([
        _int(row['minute']),
        _int(row['requests']),
        _int(row['errors']),
        _int(row['slow']),
        _int(row['micros']),
      ]);
    }
    final buckets = <String, Map<int, Map<String, List<Object?>>>>{};
    // The newest [maxEntriesPerKind] of each card, by bucket (a catch-up
    // writes old buckets after new ones): every server's groups of a day
    // could be millions.
    final entries = [
      for (final kind in PulseRecorder.kinds)
        ...(await _table('daravel_pulse_entries')
                .where('kind', kind)
                .where(
                  'bucket_at',
                  '>',
                  start - PulseRecorder.bucket.inMilliseconds,
                )
                .orderBy('bucket_at', 'desc')
                .orderBy('id', 'desc')
                .limit(maxEntriesPerKind)
                .get())
            .reversed,
    ];
    for (final row in entries) {
      final instance = '${row['instance']}';
      of(instance);
      buckets
          .putIfAbsent(instance, () => {})
          .putIfAbsent(_int(row['bucket_at']), () => {})
          .putIfAbsent('${row['kind']}', () => [])
          .add(jsonDecode('${row['data']}'));
    }
    for (final MapEntry(key: instance, value: byBucket) in buckets.entries) {
      reports[instance]!['buckets'] = [
        for (final MapEntry(key: at, value: kinds) in byBucket.entries)
          {'at': at, ...kinds},
      ];
    }
    return [...reports.values];
  }

  static int _int(Object? value) => switch (value) {
    final int number => number,
    final num number => number.toInt(),
    final BigInt number => number.toInt(),
    _ => int.parse('$value'),
  };
}

/// The Pulse tables of [DatabasePulseStorage]: `daravel_pulse_workers`,
/// `daravel_pulse_minutes`, `daravel_pulse_entries` and
/// `daravel_pulse_leases` (who prunes old rows), named apart from
/// Laravel Pulse's `pulse_*` tables, whose shape differs.
///
/// They are made on [connection], else on `PULSE_DB_CONNECTION` when the
/// application uses `withPulse`, else on the connection of the migrations
/// (as a Laravel migration's `$connection`).
final class CreatePulseTables extends Migration {
  /// The migration creating the Pulse tables, on [connection] when given.
  const CreatePulseTables({this.connection});

  /// The connection of the tables; null: see the class.
  final String? connection;

  /// Pulse's tables on another connection than the migrations': not in
  /// their transaction.
  @override
  bool get withinTransaction => _connection == null;

  String? get _connection {
    if (connection != null) {
      return connection;
    }
    final container = Container.current;
    final config = container.tryMake<ConfigRepository>();
    if (config == null || !config.hasSection<PulseConfig>()) {
      return null;
    }
    final name = config.section<PulseConfig>().storageConnection;
    final db = container.tryMake<DatabaseManager>();
    return name == null || name == db?.config.defaultConnection ? null : name;
  }

  Future<SchemaBuilder> _schema(SchemaBuilder given) async {
    final name = _connection;
    if (name == null) {
      return given;
    }
    return SchemaBuilder(
      await Container.current.make<DatabaseManager>().executor(name),
    );
  }

  /// The length of the `instance` columns: [PulseRecorder.instance] fits
  /// (159 at most), and an index of it with a number stays under InnoDB's
  /// 768 bytes of a key with 4 KB pages (4 bytes a character).
  static const int instanceLength = 160;

  /// The tables it creates.
  static const List<String> tables = [
    'daravel_pulse_workers',
    'daravel_pulse_minutes',
    'daravel_pulse_entries',
    'daravel_pulse_leases',
  ];

  @override
  String get name => '2026_12_21_000000_create_daravel_pulse_tables';

  /// Only the tables not there yet: on a connection of their own,
  /// `migrate:fresh` (which empties the migrations' connection) leaves
  /// them, and runs this again.
  @override
  Future<void> up(SchemaBuilder given) async {
    final schema = await _schema(given);
    await schema.createIfNotExists('daravel_pulse_workers', (table) {
      table.id();
      table.string('instance', length: instanceLength).unique();
      table.string('worker', length: 191);
      table.bigInteger('sequence');
      table.bigInteger('started_at');
      table.bigInteger('reported_at').index();
      table.bigInteger('requests_total');
      table.integer('in_flight');
      table.bigInteger('memory_bytes').nullable();
    });
    await schema.createIfNotExists('daravel_pulse_minutes', (table) {
      table.id();
      table.string('instance', length: instanceLength);
      table.bigInteger('minute');
      table.integer('requests');
      table.integer('errors');
      table.integer('slow');
      table.bigInteger('micros');
      table.index(['instance', 'minute']);
      table.index(['minute']);
    });
    await schema.createIfNotExists('daravel_pulse_entries', (table) {
      table.id();
      table.string('instance', length: instanceLength);
      table.bigInteger('bucket_at');
      table.string('kind', length: 32);
      table.text('data');
      table.index(['instance', 'bucket_at']);
      table.index(['bucket_at']);
      table.index(['kind', 'bucket_at', 'id']);
    });
    await schema.createIfNotExists('daravel_pulse_leases', (table) {
      table.string('name', length: 64).primary();
      table.string('holder', length: 191);
      table.bigInteger('expires_at');
    });
  }

  @override
  Future<void> down(SchemaBuilder given) async {
    final schema = await _schema(given);
    for (final table in tables.reversed) {
      await schema.dropIfExists(table);
    }
  }
}
