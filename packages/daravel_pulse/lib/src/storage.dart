import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';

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

  /// Rows of one statement: under every driver's limit of bound values.
  static const int _chunk = 500;

  @override
  Future<bool> store(Map<String, Object?> changes) => runZoned(() async {
    final stored = await db.transaction(
      () => _store(changes),
      connection: connection,
    );
    if (stored) {
      // Outside the write's transaction: its locks stay short.
      await _prune(
        changes['reported_at']! as int,
        changes['instance']! as String,
      );
    }
    return stored;
  }, zoneValues: {_writing: true});

  Future<bool> _store(Map<String, Object?> changes) async {
    final instance = changes['instance']! as String;
    final sequence = changes['sequence']! as int;
    final known = await _table('daravel_pulse_workers')
        .where('instance', instance)
        .first();
    // The recorder's own count, not the clock: a clock stepping back
    // loses nothing, and only a write taken before the last one stored is
    // left out (its recorder takes it again).
    if (known != null && _int(known['sequence']) >= sequence) {
      return false;
    }
    await _table('daravel_pulse_workers').where('instance', instance).delete();
    await _table('daravel_pulse_workers').insert({
      'instance': instance,
      'worker': changes['worker'],
      'sequence': sequence,
      'started_at': changes['started_at'],
      'reported_at': changes['reported_at'],
      'requests_total': changes['requests_total'],
      'in_flight': changes['in_flight'],
      'memory_bytes': changes['memory_bytes'],
    });
    final minutes = [
      for (final row in changes['minutes']! as List<Object?>)
        (row! as List<Object?>).cast<int>(),
    ];
    for (final part in _parts(minutes)) {
      await _table('daravel_pulse_minutes')
          .where('instance', instance)
          .whereIn('minute', [for (final row in part) row[0]])
          .delete();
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
    for (final part in _parts(buckets)) {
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
              'data': jsonEncode(group),
            },
    ];
    for (final part in _parts(rows)) {
      await _table('daravel_pulse_entries').insert(part);
    }
    return true;
  }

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
  /// time (the one holding the `prune` lease for a minute), a few hundred
  /// rows per statement. A failure waits for the next minute.
  Future<void> _prune(int now, String holder) async {
    final at = DateTime.fromMillisecondsSinceEpoch(now, isUtc: true);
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
      await _deleteOld(
        'daravel_pulse_minutes',
        (rows) => rows.where('minute', '<', oldest ~/ 60000),
      );
      await _deleteOld(
        'daravel_pulse_entries',
        (rows) => rows.where(
          'bucket_at',
          '<=',
          oldest - PulseRecorder.bucket.inMilliseconds,
        ),
      );
      await _deleteOld(
        'daravel_pulse_workers',
        (rows) => rows.where('reported_at', '<', oldest),
      );
    } on Object {
      // Pruning is housekeeping: the write is stored.
    }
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

  /// Deletes the rows of [table] that [old] selects, [_chunk] at a time.
  Future<void> _deleteOld(
    String table,
    QueryBuilder Function(QueryBuilder rows) old,
  ) async {
    while (true) {
      final ids = [
        for (final row in await old(
          _table(table),
        ).select(['id']).orderBy('id').limit(_chunk).get())
          row['id'],
      ];
      if (ids.isEmpty) {
        return;
      }
      await _table(table).whereIn('id', ids).delete();
      if (ids.length < _chunk) {
        return;
      }
    }
  }

  @override
  Future<List<Map<String, Object?>>> reports({required DateTime from}) =>
      runZoned(() => _reports(from), zoneValues: {_writing: true});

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
    for (final row
        in await _table('daravel_pulse_entries')
            .where(
              'bucket_at',
              '>',
              start - PulseRecorder.bucket.inMilliseconds,
            )
            .orderBy('id')
            .get()) {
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
final class CreatePulseTables extends Migration {
  /// The migration creating the Pulse tables.
  const CreatePulseTables();

  /// The tables it creates.
  static const List<String> tables = [
    'daravel_pulse_workers',
    'daravel_pulse_minutes',
    'daravel_pulse_entries',
    'daravel_pulse_leases',
  ];

  @override
  String get name => '2026_12_21_000000_create_daravel_pulse_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('daravel_pulse_workers', (table) {
      table.id();
      table.string('instance', length: 191).unique();
      table.string('worker', length: 191);
      table.bigInteger('sequence');
      table.bigInteger('started_at');
      table.bigInteger('reported_at').index();
      table.bigInteger('requests_total');
      table.integer('in_flight');
      table.bigInteger('memory_bytes').nullable();
    });
    await schema.create('daravel_pulse_minutes', (table) {
      table.id();
      table.string('instance', length: 191);
      table.bigInteger('minute');
      table.integer('requests');
      table.integer('errors');
      table.integer('slow');
      table.bigInteger('micros');
      table.index(['instance', 'minute']);
      table.index(['minute']);
    });
    await schema.create('daravel_pulse_entries', (table) {
      table.id();
      table.string('instance', length: 191);
      table.bigInteger('bucket_at');
      table.string('kind', length: 32);
      table.text('data');
      table.index(['instance', 'bucket_at']);
      table.index(['bucket_at']);
    });
    await schema.create('daravel_pulse_leases', (table) {
      table.string('name', length: 64).primary();
      table.string('holder', length: 191);
      table.bigInteger('expires_at');
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in tables.reversed) {
      await schema.dropIfExists(table);
    }
  }
}
