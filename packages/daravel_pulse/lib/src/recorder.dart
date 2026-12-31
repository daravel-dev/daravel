import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';

/// What one isolate saw: request counts by minute, and slow requests, slow
/// queries, exceptions and slow jobs grouped by what they have in common
/// (route, SQL, exception class and place, job name), in ten-minute
/// buckets kept for a day. Memory stays bounded: at most [maxGroups]
/// groups of a kind per bucket.
final class PulseRecorder {
  /// A recorder keeping [maxGroups] groups per card.
  PulseRecorder({this.maxGroups = 50, String? worker})
    : worker = _fit(
        worker ?? Isolate.current.debugName ?? '${Isolate.current.hashCode}',
      ) {
    instance = '${this.worker}#${_token()}';
  }

  /// The longest [worker]: longer names keep their start and a hash of
  /// the whole, so that [instance] fits its 160-character column.
  static const int maxWorkerLength = 150;

  static String _fit(String name) {
    if (name.length <= maxWorkerLength) {
      return name;
    }
    // FNV-1a over the UTF-16 code units: two long names stay apart.
    var hash = 0x811c9dc5;
    for (final unit in name.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    final tail = hash.toRadixString(16).padLeft(8, '0');
    return '${name.substring(0, maxWorkerLength - tail.length - 1)}~$tail';
  }

  static final math.Random _random = math.Random.secure();

  static String _token() =>
      [for (var i = 0; i < 4; i++) _random.nextInt(256).toRadixString(16)]
          .map((byte) => byte.padLeft(2, '0'))
          .join();

  /// How long recorded data is kept.
  static const Duration retention = Duration(hours: 24);

  /// The width of a bucket of grouped entries.
  static const Duration bucket = Duration(minutes: 10);

  /// The kinds of grouped entries.
  static const List<String> kinds = [
    'requests',
    'queries',
    'exceptions',
    'jobs',
    'storms',
    'work_storms',
    'pool_waits',
    'parity_drifts',
    'left_out:requests',
    'left_out:queries',
    'left_out:exceptions',
    'left_out:jobs',
    'left_out:storms',
    'left_out:work_storms',
    'left_out:pool_waits',
    'left_out:parity_drifts',
  ];

  /// How the kind begins that counts, for the kind named after it, what came
  /// after the [maxGroups] different ones of its ten minutes: a kind for each,
  /// so that in a [PulseStorage] none takes the places of another.
  static const String _leftOut = 'left_out:';

  /// What [recordStorm] is given in place of a request's method for the work
  /// that is none. These are a kind of their own (`work_storms`), and so have
  /// their own groups, their own entries of a [PulseStorage] and their own
  /// places on the card: a batch of jobs takes none from the requests. A
  /// server of 1.36 on the same storage does not read that kind.
  static const Set<String> _work = {'JOB', 'TASK', 'SCOPE'};

  /// The most groups per card.
  final int maxGroups;

  /// This isolate's name (`daravel-worker-N` under a supervisor).
  final String worker;

  /// This recorder among every one that writes to the same storage:
  /// [worker] and a random token, so that two servers, or a server before
  /// and after a restart, never write over each other.
  late final String instance;

  int _sequence = 0;

  final Set<int> _changedMinutes = <int>{};
  final Set<int> _changedBuckets = <int>{};

  /// How many minutes and buckets are marked as changed, waiting for
  /// [takeChanges].
  int get pendingChanges => _changedMinutes.length + _changedBuckets.length;

  /// When recording started.
  final DateTime startedAt = Clock.now();
  int _requestsTotal = 0;
  int _inFlight = 0;

  /// Minute → `[requests, server errors, slow requests, total µs]`.
  final SplayTreeMap<int, List<int>> _minutes = SplayTreeMap();

  /// Bucket start (ms) → kind → key → group.
  final SplayTreeMap<int, Map<String, Map<String, _Group>>> _buckets =
      SplayTreeMap();

  /// Called after each recording (the publisher schedules a send).
  void Function()? onRecord;

  /// The requests recorded.
  int get requestsTotal => _requestsTotal;

  /// The requests in progress.
  int get inFlight => _inFlight;

  /// Counts a request starting.
  void requestStarted() => _inFlight++;

  /// Counts a request; [slow] lists it under its route as well.
  void recordRequest({
    required String method,
    required String route,
    required int status,
    required Duration duration,
    required bool slow,
  }) {
    _inFlight = _inFlight > 0 ? _inFlight - 1 : 0;
    _requestsTotal++;
    final now = Clock.now();
    final minute = _minutes.putIfAbsent(
      now.millisecondsSinceEpoch ~/ 60000,
      () => [0, 0, 0, 0],
    );
    minute[0]++;
    if (status >= 500) {
      minute[1]++;
    }
    if (slow) {
      minute[2]++;
      _group('requests', '$method $route', now, duration, {
        'method': method,
        'route': route,
        'status': status,
      });
    }
    minute[3] += duration.inMicroseconds;
    _changedMinutes.add(now.millisecondsSinceEpoch ~/ 60000);
    _recorded(now);
  }

  /// Lists a slow query under its SQL (bindings are never kept).
  /// Lists a request that ran [statement] [count] times, or [total] queries
  /// in all; fast queries add up, so no threshold of time would catch it.
  /// Other work than a request has `JOB`, `TASK` or `SCOPE` as its [method],
  /// and its name as its [route].
  void recordStorm({
    required String method,
    required String route,
    required String statement,
    required int count,
    required int total,
    required Duration duration,
  }) {
    final now = Clock.now();
    final text = _clip(statement, 1000);
    final kind = _work.contains(method) ? 'work_storms' : 'storms';
    _group(kind, '$method $route|$statement', now, duration, {
      'method': method,
      'route': route,
      'sql': text,
      'repeats': count,
      'queries': total,
    });
    _recorded(now);
  }

  /// Lists a query that waited [waited] for a connection.
  void recordPoolWait(String connection, Duration waited) {
    final now = Clock.now();
    _group('pool_waits', connection, now, waited, {'connection': connection});
    _recorded(now);
  }

  /// Lists a route that answered differently from the upstream. It holds the
  /// paths and kinds of the differences, never values.
  void recordParityDrift(ShadowParityDrift drift) {
    final now = Clock.now();
    _group(
      'parity_drifts',
      '${drift.method} ${drift.path}',
      now,
      Duration.zero,
      {
        'method': drift.method,
        'path': _clip(drift.path, 200),
        'drifts': [
          for (final item in drift.drifts)
            item.path.isEmpty
                ? '${item.kind}: ${item.ours} vs ${item.theirs}'
                : item.ours == null
                ? '${item.kind}: ${item.path}'
                : '${item.kind}: ${item.path} (${item.ours} vs ${item.theirs})',
        ].join(', '),
      },
    );
    _recorded(now);
  }

  static final RegExp _whitespace = RegExp(r'\s+');

  /// Records a query on [connection].
  void recordQuery(String sql, String connection, Duration duration) {
    final now = Clock.now();
    final text = sql.replaceAll(_whitespace, ' ').trim();
    _group('queries', '$connection\u0000$text', now, duration, {
      'sql': _clip(text, 1000),
      'connection': connection,
    });
    _recorded(now);
  }

  /// Lists an exception under its class and the first frame of [stack].
  void recordException(Object error, StackTrace stack) {
    final now = Clock.now();
    final type = error.runtimeType.toString();
    final frames = stack.toString().trimRight().split('\n');
    final location = _location(frames);
    _group('exceptions', '$type\u0000$location', now, Duration.zero, {
      'class': type,
      'location': location,
      'message': _clip(_message(error), 300),
      'trace': frames.take(15).join('\n'),
    });
    _recorded(now);
  }

  /// Lists a slow or failed job under its name.
  void recordJob(
    String name,
    String queue,
    Duration duration, {
    bool failed = false,
  }) {
    final now = Clock.now();
    final group = _group('jobs', '$queue\u0000$name', now, duration, {
      'job': name,
      'queue': queue,
    });
    if (failed && group != null) {
      group.failed++;
    }
    _recorded(now);
  }

  /// What changed since the last call, for a [PulseStorage]: the report's
  /// fields ([report]), [instance] and a `sequence` that grows with each
  /// call (whatever the clock does), with only the minutes and the
  /// buckets recorded into since then, each whole (the totals so far, so
  /// that writing one again changes nothing).
  Map<String, Object?> takeChanges() {
    final own = _own();
    final changes = {
      ...own,
      'instance': instance,
      'sequence': ++_sequence,
      'minutes': _minuteRows(_changedMinutes.contains),
      'buckets': [
        for (final MapEntry(:key, :value) in _buckets.entries)
          if (_changedBuckets.contains(key)) {'at': key, ..._json(value)},
      ],
    };
    _changedMinutes.clear();
    _changedBuckets.clear();
    return changes;
  }

  /// What changed since the last call, for the other workers of the server
  /// (there is no [PulseStorage] then): the report's fields without its
  /// minutes and buckets, and [instance]; and the ten minutes recorded
  /// into, each whole: `at`, its `minutes` and its `groups`.
  @internal
  ({Map<String, Object?> own, List<Map<String, Object?>> parts}) takeParts() {
    final own = _own()..['instance'] = instance;
    final width = bucket.inMilliseconds;
    final starts = {
      ..._changedBuckets,
      for (final minute in _changedMinutes)
        minute * 60000 - minute * 60000 % width,
    };
    _changedMinutes.clear();
    _changedBuckets.clear();
    return (
      own: own,
      parts: [
        for (final start in starts)
          {
            'at': start,
            'minutes': _minuteRows(
              (minute) =>
                  minute * 60000 >= start && minute * 60000 < start + width,
            ),
            'groups': _json(_buckets[start] ?? const {}),
          },
      ],
    );
  }

  /// Marks the ten minutes of [part] ([takeParts]), which did not arrive,
  /// as changed again.
  @internal
  void giveBackPart(Map<String, Object?> part) =>
      _changedBuckets.add(part['at']! as int);

  /// Marks what [changes] ([takeChanges]) held as changed again, after a
  /// write of it failed: the next [takeChanges] has it.
  void giveBack(Map<String, Object?> changes) {
    for (final row in changes['minutes']! as List<Object?>) {
      _changedMinutes.add((row! as List<Object?>).first! as int);
    }
    for (final bucket in changes['buckets']! as List<Object?>) {
      _changedBuckets.add((bucket! as Map<String, Object?>)['at']! as int);
    }
  }

  /// What this isolate recorded, as sendable data for
  /// [PulseSnapshot.build] (and the coordinator, under a supervisor).
  Map<String, Object?> report() => {
    ..._own(),
    'minutes': _minuteRows((_) => true),
    'buckets': [
      for (final MapEntry(:key, :value) in _buckets.entries)
        {'at': key, ..._json(value)},
    ],
  };

  /// The report's fields about the isolate itself, once what is older than
  /// [retention] is gone.
  Map<String, Object?> _own() {
    _prune(Clock.now());
    return {
      'worker': worker,
      'started_at': startedAt.millisecondsSinceEpoch,
      'requests_total': _requestsTotal,
      'in_flight': _inFlight,
      'memory_bytes': ProcessInfo.currentRss,
      'reported_at': Clock.now().millisecondsSinceEpoch,
    };
  }

  List<List<int>> _minuteRows(bool Function(int minute) where) => [
    for (final MapEntry(:key, :value) in _minutes.entries)
      if (where(key)) [key, ...value],
  ];

  static Map<String, Object?> _json(Map<String, Map<String, _Group>> kinds) => {
    for (final MapEntry(key: kind, value: groups) in kinds.entries)
      kind: [for (final group in groups.values) group.toJson()],
  };

  _Group? _group(
    String kind,
    String key,
    DateTime now,
    Duration duration,
    Map<String, Object?> details,
  ) {
    final ms = now.millisecondsSinceEpoch;
    final start = ms - ms % bucket.inMilliseconds;
    _changedBuckets.add(start);
    final groups = _buckets
        .putIfAbsent(start, () => {})
        .putIfAbsent(kind, () => {});
    // A digest of the whole key: the shown texts are cut, the key never
    // is, so two groups alike in their first characters stay apart, and
    // one cut to fit a storage stays one.
    final digest = sha256.convert(utf8.encode(key)).toString();
    var group = groups[digest];
    if (group == null) {
      if (groups.length >= maxGroups) {
        // Straight to its one group: this runs most when there is too much.
        _buckets[start]!
            .putIfAbsent('$_leftOut$kind', () => {})
            .putIfAbsent(kind, () => _Group(kind))
            .add(ms, duration, const {});
        return null;
      }
      group = groups[digest] = _Group(digest);
    }
    return group..add(ms, duration, details);
  }

  void _recorded(DateTime now) {
    _prune(now);
    onRecord?.call();
  }

  void _prune(DateTime now) {
    final oldest = now.subtract(retention).millisecondsSinceEpoch;
    // As in PulseSnapshot, drop a minute only once it ends.
    final firstMinute = oldest ~/ 60000;
    while (_minutes.isNotEmpty && _minutes.firstKey()! < firstMinute) {
      _minutes.remove(_minutes.firstKey());
    }
    while (_buckets.isNotEmpty &&
        _buckets.firstKey()! + bucket.inMilliseconds <= oldest) {
      _buckets.remove(_buckets.firstKey());
    }
    // The marks go with what they mark: without a storage nothing takes
    // them.
    _changedMinutes.removeWhere((minute) => minute < firstMinute);
    _changedBuckets.removeWhere(
      (start) => start + bucket.inMilliseconds <= oldest,
    );
  }

  static String _clip(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…';

  static String _message(Object error) {
    final text = error.toString();
    final type = error.runtimeType.toString();
    return text.startsWith('$type: ') ? text.substring(type.length + 2) : text;
  }

  /// The first frame in application code, else the first frame.
  static String _location(List<String> frames) {
    final pattern = RegExp(r'\((.+?:\d+)(?::\d+)?\)\s*$');
    String? first;
    for (final frame in frames) {
      final at = pattern.firstMatch(frame)?.group(1);
      if (at == null) {
        continue;
      }
      first ??= at;
      if (!at.startsWith('dart:') &&
          !at.startsWith('package:daravel/') &&
          !at.startsWith('package:daravel_pulse/')) {
        return at;
      }
    }
    return first ?? '';
  }
}

final class _Group {
  _Group(this.key);

  final String key;
  int count = 0;
  int failed = 0;
  double maxMs = 0;
  double totalMs = 0;
  int lastAt = 0;
  Map<String, Object?> details = const {};

  _Group add(int at, Duration duration, Map<String, Object?> latest) {
    final ms = duration.inMicroseconds / 1000;
    count++;
    totalMs += ms;
    if (ms > maxMs) {
      maxMs = ms;
    }
    if (at >= lastAt) {
      lastAt = at;
      details = latest;
    }
    return this;
  }

  Map<String, Object?> toJson() => {
    'key': key,
    'count': count,
    'failed': failed,
    'max_ms': maxMs,
    'total_ms': totalMs,
    'last_at': lastAt,
    ...details,
  };
}

/// The dashboard's data: the reports of every isolate merged over a
/// window.
abstract final class PulseSnapshot {
  /// The windows the dashboard offers.
  static const Map<String, Duration> windows = {
    '1h': Duration(hours: 1),
    '6h': Duration(hours: 6),
    '24h': Duration(hours: 24),
  };

  /// The snapshot key of each kind of group, but for the two that share the
  /// `query_storms`.
  static const Map<String, String> _output = {
    'requests': 'slow_requests',
    'queries': 'slow_queries',
    'exceptions': 'exceptions',
    'jobs': 'jobs',
    'pool_waits': 'pool_waits',
    'parity_drifts': 'parity_drifts',
  };

  /// Merges [reports] over [window] ending at [now]: totals, a 60-point
  /// series, the top [limit] groups of each kind, and the workers. With
  /// [liveSince], the workers and the memory are those of the reports
  /// made since (the servers running); what the others recorded counts.
  static Map<String, Object?> build(
    Iterable<Map<String, Object?>> reports, {
    required Duration window,
    required DateTime now,
    int limit = 10,
    DateTime? liveSince,
  }) {
    final end = now.millisecondsSinceEpoch;
    final from = end - window.inMilliseconds;
    final step = window.inMilliseconds ~/ 60;
    final series = [
      for (var i = 0; i < 60; i++) [from + i * step, 0, 0, 0],
    ];
    var requests = 0, errors = 0, slow = 0, micros = 0;
    final groups = {
      for (final kind in PulseRecorder.kinds)
        kind: <String, Map<String, Object?>>{},
    };
    final workers = <Map<String, Object?>>[];
    int? memory;
    for (final report in reports) {
      final live =
          liveSince == null ||
          ((report['reported_at'] as int?) ?? 0) >=
              liveSince.millisecondsSinceEpoch;
      if (live) {
        workers.add({
          'name': report['worker'],
          'started_at': report['started_at'],
          'requests_total': report['requests_total'],
          'in_flight': report['in_flight'],
          'reported_at': report['reported_at'],
        });
        // One process: every isolate reports the same resident memory.
        memory ??= report['memory_bytes'] as int?;
      }
      for (final row in report['minutes']! as List<Object?>) {
        final minute = (row! as List<Object?>).cast<int>();
        final at = minute[0] * 60000;
        if (at + 60000 <= from || at > end) {
          continue;
        }
        requests += minute[1];
        errors += minute[2];
        slow += minute[3];
        micros += minute[4];
        final point = series[((at - from) ~/ step).clamp(0, 59)];
        point[1] += minute[1];
        point[2] += minute[2];
        point[3] += minute[3];
      }
      for (final bucket in report['buckets']! as List<Object?>) {
        final map = bucket! as Map<String, Object?>;
        final at = map['at']! as int;
        if (at + PulseRecorder.bucket.inMilliseconds <= from || at > end) {
          continue;
        }
        for (final kind in PulseRecorder.kinds) {
          for (final entry in (map[kind] as List<Object?>?) ?? const []) {
            _merge(groups[kind]!, entry! as Map<String, Object?>);
          }
        }
      }
    }
    workers.sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
    return {
      'generated_at': end,
      'window_ms': window.inMilliseconds,
      'memory_bytes': memory,
      'workers': workers,
      'requests': {
        'total': requests,
        'errors': errors,
        'slow': slow,
        'avg_ms': requests == 0 ? 0 : micros / requests / 1000,
        'series': series,
      },
      for (final MapEntry(key: kind, value: name) in _output.entries)
        name: _top(groups[kind]!.values, kind, limit),
      // One card, with places of their own for the requests and for the rest.
      'query_storms': [
        for (final kind in const ['storms', 'work_storms'])
          ..._top(groups[kind]!.values, kind, limit),
      ]..sort((a, b) => (b['max_ms']! as num).compareTo(a['max_ms']! as num)),
      // How often something was too much for the places of its ten minutes.
      'left_out': _leftOut(groups),
    };
  }

  static Map<String, int> _leftOut(
    Map<String, Map<String, Map<String, Object?>>> groups,
  ) {
    final counts = <String, int>{};
    for (final MapEntry(key: kind, :value) in groups.entries) {
      if (!kind.startsWith(PulseRecorder._leftOut)) {
        continue;
      }
      for (final MapEntry(key: of, value: group) in value.entries) {
        final name = _output[of] ?? 'query_storms';
        counts[name] = (counts[name] ?? 0) + (group['count']! as int);
      }
    }
    return counts;
  }

  static void _merge(
    Map<String, Map<String, Object?>> into,
    Map<String, Object?> group,
  ) {
    final key = group['key']! as String;
    final existing = into[key];
    if (existing == null) {
      into[key] = Map.of(group);
      return;
    }
    final newer = (group['last_at']! as int) >= (existing['last_at']! as int);
    final merged = newer ? Map.of(group) : existing;
    merged
      ..['count'] = (existing['count']! as int) + (group['count']! as int)
      ..['failed'] = (existing['failed']! as int) + (group['failed']! as int)
      ..['total_ms'] =
          (existing['total_ms']! as num) + (group['total_ms']! as num)
      ..['max_ms'] = [
        existing['max_ms']! as num,
        group['max_ms']! as num,
      ].reduce((a, b) => a > b ? a : b)
      ..['last_at'] = [
        existing['last_at']! as int,
        group['last_at']! as int,
      ].reduce((a, b) => a > b ? a : b);
    into[key] = merged;
  }

  static List<Map<String, Object?>> _top(
    Iterable<Map<String, Object?>> groups,
    String kind,
    int limit,
  ) {
    final list = [
      for (final group in groups)
        {
          ...group,
          'avg_ms': (group['total_ms']! as num) / (group['count']! as int),
        }..remove('key'),
    ];
    int byCount(Map<String, Object?> a, Map<String, Object?> b) =>
        (b['count']! as int).compareTo(a['count']! as int);
    int byMax(Map<String, Object?> a, Map<String, Object?> b) =>
        (b['max_ms']! as num).compareTo(a['max_ms']! as num);
    list.sort(
      kind == 'exceptions'
          ? (a, b) {
              final c = byCount(a, b);
              return c != 0
                  ? c
                  : (b['last_at']! as int).compareTo(a['last_at']! as int);
            }
          : (a, b) {
              final c = byMax(a, b);
              return c != 0 ? c : byCount(a, b);
            },
    );
    return list.take(limit).toList();
  }
}
