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
  /// older than what the recorder wrote last are left out.
  Future<void> store(Map<String, Object?> changes);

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

  @override
  Future<void> store(Map<String, Object?> changes) => runZoned(
    () => db.transaction(() => _store(changes), connection: connection),
    zoneValues: {_writing: true},
  );

  Future<void> _store(Map<String, Object?> changes) async {
    final instance = changes['instance']! as String;
    final reportedAt = changes['reported_at']! as int;
    final known = await _table('daravel_pulse_workers')
        .where('instance', instance)
        .first();
    if (known != null && _int(known['reported_at']) > reportedAt) {
      return;
    }
    await _table('daravel_pulse_workers').where('instance', instance).delete();
    await _table('daravel_pulse_workers').insert({
      'instance': instance,
      'worker': changes['worker'],
      'started_at': changes['started_at'],
      'reported_at': reportedAt,
      'requests_total': changes['requests_total'],
      'in_flight': changes['in_flight'],
      'memory_bytes': changes['memory_bytes'],
    });
    final minutes = [
      for (final row in changes['minutes']! as List<Object?>)
        (row! as List<Object?>).cast<int>(),
    ];
    if (minutes.isNotEmpty) {
      await _table('daravel_pulse_minutes')
          .where('instance', instance)
          .whereIn('minute', [for (final row in minutes) row[0]])
          .delete();
      await _table('daravel_pulse_minutes').insert([
        for (final row in minutes)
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
    if (buckets.isNotEmpty) {
      await _table('daravel_pulse_entries')
          .where('instance', instance)
          .whereIn('bucket_at', [for (final bucket in buckets) bucket['at']])
          .delete();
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
      if (rows.isNotEmpty) {
        await _table('daravel_pulse_entries').insert(rows);
      }
    }
    await _prune(reportedAt);
  }

  /// Removes what is older than [PulseRecorder.retention], at most once a
  /// minute per storage.
  Future<void> _prune(int now) async {
    final at = DateTime.fromMillisecondsSinceEpoch(now, isUtc: true);
    final last = _prunedAt;
    if (last != null && at.difference(last) < const Duration(minutes: 1)) {
      return;
    }
    _prunedAt = at;
    final oldest = now - PulseRecorder.retention.inMilliseconds;
    await _table('daravel_pulse_minutes')
        .where('minute', '<', oldest ~/ 60000)
        .delete();
    await _table('daravel_pulse_entries')
        .where('bucket_at', '<=', oldest - PulseRecorder.bucket.inMilliseconds)
        .delete();
    await _table('daravel_pulse_workers')
        .where('reported_at', '<', oldest)
        .delete();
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
/// `daravel_pulse_minutes` and `daravel_pulse_entries`, named apart from
/// Laravel Pulse's `pulse_*` tables, whose shape differs.
final class CreatePulseTables extends Migration {
  /// The migration creating the Pulse tables.
  const CreatePulseTables();

  /// The tables it creates.
  static const List<String> tables = [
    'daravel_pulse_workers',
    'daravel_pulse_minutes',
    'daravel_pulse_entries',
  ];

  @override
  String get name => '2026_12_21_000000_create_daravel_pulse_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('daravel_pulse_workers', (table) {
      table.id();
      table.string('instance', length: 191).unique();
      table.string('worker');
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
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in tables.reversed) {
      await schema.dropIfExists(table);
    }
  }
}
