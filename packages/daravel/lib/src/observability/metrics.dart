import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';

import '../cache/cache.dart';
import '../database/query_executor.dart';
import '../foundation/config.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/process_clock.dart';
import '../http/client.dart' show HttpBreakerException;
import '../http/client_breaker.dart' show BreakerState;
import '../http/middleware.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../logging/logger.dart';
import '../server/coordinator.dart';

/// Default histogram buckets in seconds (Prometheus client defaults).
const List<double> defaultBuckets = <double>[
  0.005,
  0.01,
  0.025,
  0.05,
  0.1,
  0.25,
  0.5,
  1,
  2.5,
  5,
  10,
];

/// A label value escaped for the exposition format.
String _escapeLabel(String value) => value
    .replaceAll(r'\', r'\\')
    .replaceAll('"', r'\"')
    .replaceAll('\n', r'\n')
    .replaceAll('\r', r'\r');

String _labelKey(Map<String, String> labels) {
  if (labels.isEmpty) {
    return '';
  }
  if (labels.length == 1) {
    final entry = labels.entries.first;
    return '${entry.key}="${_escapeLabel(entry.value)}"';
  }
  final keys = labels.keys.toList()..sort();
  return keys.map((k) => '$k="${_escapeLabel(labels[k]!)}"').join(',');
}

/// Series a metric reads at render time instead of keeping them: each
/// label set with its value (`MetricsRegistry.gauge(collectSeries:)`).
typedef MetricSeries = Iterable<(Map<String, String> labels, double value)>;

/// The series a metric counts new label sets in once it holds
/// [MetricsRegistry.maxSeries] series.
const String overflowSeries = 'overflow="true"';

/// The behaviour shared by [Counter], [Gauge] and [Histogram]: the series
/// limit and the change count [AppMetrics.startPublishing] reads.
abstract base class _Metric {
  _Metric(this.name, this.help, this._registry, [this._limited = true]);

  /// The metric's name.
  final String name;

  /// The metric's help text.
  final String help;

  final MetricsRegistry _registry;
  final bool _limited;

  int get _seriesCount;
  bool _hasSeries(String key);

  /// [key], or [overflowSeries] when [key] is a new series beyond the
  /// registry's limit (counted in `metrics_series_dropped_total`). An
  /// unbounded label (a raw path, a user id) then costs one series, not
  /// one per value, on every worker and on the coordinator.
  String _admit(String key) {
    _registry._changes++;
    final max = _registry.maxSeries;
    if (!_limited ||
        max <= 0 ||
        _seriesCount < max ||
        identical(key, overflowSeries) ||
        _hasSeries(key)) {
      return key;
    }
    _registry._dropped.inc({'metric': name});
    return overflowSeries;
  }
}

/// Monotonic counter.
final class Counter extends _Metric {
  Counter._(
    String name,
    String help,
    MetricsRegistry registry, {
    bool limited = true,
    this._collect,
    this._collectSeries,
  }) : super(name, help, registry, limited);

  final double Function()? _collect;
  final MetricSeries Function()? _collectSeries;
  final Map<String, double> _values = <String, double>{};

  @override
  int get _seriesCount => _values.length;

  @override
  bool _hasSeries(String key) => _values.containsKey(key);

  /// Adds [by] to the series of [labels].
  void inc([Map<String, String> labels = const {}, double by = 1]) =>
      _incKey(_labelKey(labels), by);

  void _incKey(String labelKey, [double by = 1]) {
    final key = _admit(labelKey);
    _values[key] = (_values[key] ?? 0) + by;
  }

  /// The value of the series of [labels].
  double value([Map<String, String> labels = const {}]) =>
      _values[_labelKey(labels)] ?? 0;
}

/// Value that goes up and down.
///
/// Under a supervisor the series of every worker are summed: give a gauge
/// that is not a total (a temperature, a configured limit) a `worker`
/// label, or read it per worker.
final class Gauge extends _Metric {
  Gauge._(
    super.name,
    super.help,
    super._registry,
    this._collect, [
    this._collectSeries,
  ]);

  final double Function()? _collect;
  final MetricSeries Function()? _collectSeries;
  final Map<String, double> _values = <String, double>{};

  @override
  int get _seriesCount => _values.length;

  @override
  bool _hasSeries(String key) => _values.containsKey(key);

  /// Sets the series of [labels] to [value].
  void set(double value, [Map<String, String> labels = const {}]) =>
      _values[_admit(_labelKey(labels))] = value;

  /// Adds [by] to the series of [labels].
  void inc([Map<String, String> labels = const {}, double by = 1]) =>
      _incKey(_labelKey(labels), by);

  void _incKey(String labelKey, double by) {
    final key = _admit(labelKey);
    _values[key] = (_values[key] ?? 0) + by;
  }

  /// Subtracts [by] from the series of [labels].
  void dec([Map<String, String> labels = const {}, double by = 1]) =>
      inc(labels, -by);

  /// The value of the series of [labels].
  double value([Map<String, String> labels = const {}]) =>
      _values[_labelKey(labels)] ?? 0;
}

final class _HistogramSeries {
  _HistogramSeries(int buckets) : counts = List<int>.filled(buckets, 0);
  final List<int> counts;
  double sum = 0;
  int count = 0;
}

/// Cumulative histogram with fixed buckets.
final class Histogram extends _Metric {
  Histogram._(super.name, super.help, super._registry, this.buckets);

  /// The bucket upper bounds.
  final List<double> buckets;
  final Map<String, _HistogramSeries> _series = {};

  @override
  int get _seriesCount => _series.length;

  @override
  bool _hasSeries(String key) => _series.containsKey(key);

  /// Records [value] in the series of [labels].
  void observe(double value, [Map<String, String> labels = const {}]) =>
      _observeKey(value, _labelKey(labels));

  void _observeKey(double value, String labelKey) {
    final series = _series.putIfAbsent(
      _admit(labelKey),
      () => _HistogramSeries(buckets.length),
    );
    for (var i = 0; i < buckets.length; i++) {
      if (value <= buckets[i]) {
        series.counts[i]++;
      }
    }
    series
      ..sum += value
      ..count += 1;
  }

  /// Observations recorded for [labels].
  int count([Map<String, String> labels = const {}]) =>
      _series[_labelKey(labels)]?.count ?? 0;

  /// The series of [labels], its label key built once: code that observes
  /// on every query keeps it and pays for no label map per observation.
  LabelledHistogram labelled(Map<String, String> labels) =>
      LabelledHistogram._(this, _labelKey(labels));
}

/// One series of a [Histogram] ([Histogram.labelled]).
final class LabelledHistogram {
  LabelledHistogram._(this._histogram, this._key);

  final Histogram _histogram;
  final String _key;

  /// Adds [value] to the series.
  void observe(double value) => _histogram._observeKey(value, _key);
}

/// Counters, gauges and histograms rendered in Prometheus text format.
///
/// [snapshot] produces a plain (isolate-sendable) map so the supervisor can
/// merge the registries of every worker ([MetricsRegistry.render] of merged
/// snapshots).
final class MetricsRegistry {
  /// A registry keeping at most [maxSeries] series per metric (`0`: no
  /// limit); see [overflowSeries].
  MetricsRegistry({this.maxSeries = defaultMaxSeries});

  /// The default of [maxSeries] (`METRICS_MAX_SERIES`).
  static const int defaultMaxSeries = 10000;

  /// Series per metric beyond which new label sets are counted in
  /// [overflowSeries] (`0`: no limit).
  final int maxSeries;

  final Map<String, Counter> _counters = <String, Counter>{};
  final Map<String, Gauge> _gauges = <String, Gauge>{};
  final Map<String, Histogram> _histograms = <String, Histogram>{};

  /// Bumped on every update, so a worker publishes only when it changed.
  int _changes = 0;

  /// New series refused by [maxSeries], by metric name (bounded by the
  /// number of metrics, so itself unlimited).
  late final Counter _dropped = _counters.putIfAbsent(
    'metrics_series_dropped_total',
    () => Counter._(
      'metrics_series_dropped_total',
      'Updates counted in the overflow series because the metric reached '
          'METRICS_MAX_SERIES, by metric.',
      this,
      limited: false,
    ),
  );

  /// The counter [name], created on first use; [collect] reads its
  /// unlabelled value at render time (a count kept elsewhere), and
  /// [collectSeries] its labelled series (counts kept by label elsewhere,
  /// so that the code counting pays for no label map).
  Counter counter(
    String name,
    String help, {
    double Function()? collect,
    MetricSeries Function()? collectSeries,
  }) => _counters.putIfAbsent(
    name,
    () => Counter._(
      name,
      help,
      this,
      collect: collect,
      collectSeries: collectSeries,
    ),
  );

  /// [collect] computes the value at render time (e.g. memory), and
  /// [collectSeries] the labelled series (a pool's connections by state).
  Gauge gauge(
    String name,
    String help, {
    double Function()? collect,
    MetricSeries Function()? collectSeries,
  }) => _gauges.putIfAbsent(
    name,
    () => Gauge._(name, help, this, collect, collectSeries),
  );

  /// The histogram [name], created on first use.
  Histogram histogram(
    String name,
    String help, {
    List<double> buckets = defaultBuckets,
  }) => _histograms.putIfAbsent(
    name,
    () => Histogram._(name, help, this, buckets),
  );

  /// Plain-data view of every metric.
  Map<String, Object?> snapshot() => <String, Object?>{
    for (final c in _counters.values)
      c.name: <String, Object?>{
        'type': 'counter',
        'help': c.help,
        'series': <String, Object?>{
          ...c._values,
          if (c._collect != null) '': c._collect(),
          ..._collected(c._collectSeries),
        },
      },
    for (final g in _gauges.values)
      g.name: <String, Object?>{
        'type': 'gauge',
        'help': g.help,
        'series': <String, Object?>{
          ...g._values,
          if (g._collect != null) '': g._collect(),
          ..._collected(g._collectSeries),
        },
      },
    for (final h in _histograms.values)
      h.name: <String, Object?>{
        'type': 'histogram',
        'help': h.help,
        'buckets': h.buckets,
        'series': <String, Object?>{
          for (final e in h._series.entries)
            e.key: <String, Object?>{
              'counts': List<int>.of(e.value.counts),
              'sum': e.value.sum,
              'count': e.value.count,
            },
        },
      },
  };

  static Map<String, Object?> _collected(MetricSeries Function()? collect) =>
      <String, Object?>{
        if (collect != null)
          for (final (labels, value) in collect()) _labelKey(labels): value,
      };

  /// Sums several snapshots (counters, gauges and histogram buckets). Of a
  /// name that is of two types, the first stays and the other is left out.
  static Map<String, Object?> merge(Iterable<Map<String, Object?>> snapshots) =>
      _merge(snapshots);

  /// As [merge]; tells [onConflict] the names that are of two types.
  static Map<String, Object?> _merge(
    Iterable<Map<String, Object?>> snapshots, {
    void Function(String name)? onConflict,
  }) {
    final result = <String, Map<String, Object?>>{};
    for (final snapshot in snapshots) {
      for (final entry in snapshot.entries) {
        final metric = entry.value! as Map<String, Object?>;
        final target = result.putIfAbsent(
          entry.key,
          () => <String, Object?>{
            'type': metric['type'],
            'help': metric['help'],
            if (metric['buckets'] != null) 'buckets': metric['buckets'],
            'series': <String, Object?>{},
          },
        );
        if (metric['type'] != target['type']) {
          onConflict?.call(entry.key);
          continue;
        }
        final series = target['series']! as Map<String, Object?>;
        final places = metric['type'] == 'histogram'
            ? _placesOf(
                target['buckets']! as List<Object?>,
                metric['buckets']! as List<Object?>,
              )
            : const <int>[];
        for (final s in (metric['series']! as Map<String, Object?>).entries) {
          if (metric['type'] == 'histogram') {
            final incoming = s.value! as Map<String, Object?>;
            final from = incoming['counts']! as List<Object?>;
            final add = [
              for (final at in places) at < 0 ? 0 : from[at]! as int,
            ];
            final existing = series[s.key] as Map<String, Object?>?;
            if (existing == null) {
              series[s.key] = <String, Object?>{
                'counts': add,
                'sum': incoming['sum'],
                'count': incoming['count'],
              };
            } else {
              final counts = existing['counts']! as List<int>;
              for (var i = 0; i < counts.length; i++) {
                counts[i] += add[i];
              }
              existing['sum'] =
                  (existing['sum']! as num) + (incoming['sum']! as num);
              existing['count'] =
                  (existing['count']! as int) + (incoming['count']! as int);
            }
          } else {
            series[s.key] = ((series[s.key] as num?) ?? 0) + (s.value! as num);
          }
        }
      }
    }
    return result;
  }

  /// For each of the bounds [to], where the counts of a histogram with the
  /// buckets [from], another isolate's perhaps, have what is up to there. They
  /// include what is below, so for a bound that [from] lacks that is the next
  /// one below it: too few there perhaps, never too many. -1: none is below.
  static List<int> _placesOf(List<Object?> to, List<Object?> from) {
    final places = <int>[];
    var at = -1;
    for (var i = 0; i < to.length; i++) {
      final bound = to[i]! as num;
      if (i < from.length && from[i] == bound) {
        at = i;
      } else {
        while (at + 1 < from.length && (from[at + 1]! as num) <= bound) {
          at++;
        }
      }
      places.add(at);
    }
    return places;
  }

  /// Prometheus exposition format (text 0.0.4) of this registry.
  String render() => renderSnapshot(snapshot());

  /// Prometheus exposition format of a (merged) snapshot.
  static String renderSnapshot(Map<String, Object?> snapshot) {
    final buffer = StringBuffer();
    final names = snapshot.keys.toList()..sort();
    String fmt(Object? v) {
      final n = (v ?? 0) as num;
      return n == n.roundToDouble() && n.abs() < 1e15 ? '${n.toInt()}' : '$n';
    }

    String series(String name, String labels, [String extra = '']) {
      final all = [if (labels.isNotEmpty) labels, if (extra.isNotEmpty) extra];
      return all.isEmpty ? name : '$name{${all.join(',')}}';
    }

    for (final name in names) {
      final metric = snapshot[name]! as Map<String, Object?>;
      final type = metric['type']! as String;
      buffer
        ..writeln('# HELP $name ${metric['help']}')
        ..writeln('# TYPE $name $type');
      final data = metric['series']! as Map<String, Object?>;
      final keys = data.keys.toList()..sort();
      for (final labels in keys) {
        if (type == 'histogram') {
          final h = data[labels]! as Map<String, Object?>;
          final bounds = (metric['buckets']! as List<Object?>).cast<num>();
          final counts = (h['counts']! as List<Object?>).cast<int>();
          for (var i = 0; i < bounds.length; i++) {
            buffer.writeln(
              '${series('${name}_bucket', labels, 'le="${fmt(bounds[i])}"')} ${counts[i]}',
            );
          }
          buffer
            ..writeln(
              '${series('${name}_bucket', labels, 'le="+Inf"')} ${h['count']}',
            )
            ..writeln('${series('${name}_sum', labels)} ${fmt(h['sum'])}')
            ..writeln('${series('${name}_count', labels)} ${h['count']}');
        } else {
          buffer.writeln('${series(name, labels)} ${fmt(data[labels])}');
        }
      }
    }
    return buffer.toString();
  }
}

/// [snapshot] as JSON text, which the VM shares between isolates instead of
/// deep-copying a map on every publish (ADR-031). A snapshot JSON cannot
/// hold (a NaN or infinite value) travels as the map itself.
Object _encodeSnapshot(Map<String, Object?> snapshot) {
  try {
    return jsonEncode(snapshot);
  } on JsonUnsupportedObjectError {
    return snapshot;
  }
}

/// The snapshot map of an [_encodeSnapshot] value.
Map<String, Object?> _decodeSnapshot(Object wire) => wire is String
    ? jsonDecode(wire) as Map<String, Object?>
    : wire as Map<String, Object?>;

/// Coordinator service collecting worker snapshots (`process` scope).
///
/// A scrape asks for `snapshots` and brings the snapshot of its own worker:
/// it gets every worker's latest one as it was published, which the worker
/// being scraped merges and renders, so that
/// work does not run on the coordinator's event loop, in front of rate
/// limits and locks (#148). `collect` answers them merged, here, for a
/// caller that asks the coordinator directly. With [coordinatorStats] (the
/// standard coordinator passes its own `stats`), both add the
/// coordinator's message counters, so a flood of messages from the
/// workers shows on `/metrics`.
///
/// A snapshot larger than [maxSnapshotBytes] is refused (the worker's
/// previous one stays), so one worker cannot make every scrape merge and
/// render megabytes. A worker that exits is forgotten, so its last
/// `http_requests_in_flight` is not served on.
final class MetricsService
    with PrioritizedService
    implements CoordinatorService, WorkerAwareService {
  /// Bulk: put off while lagging, refused while saturated.
  @override
  // One collect per scrape, answered at once: /metrics must work when the
  // coordinator is overloaded, which is when it is needed. Each worker's
  // periodic publish is what may wait or be dropped.
  CoordinatorPriority get priority => CoordinatorPriority.critical;

  @override
  Set<String> get bulkOperations => const {'publish'};

  /// A service merging the workers' metrics.
  MetricsService({
    this.coordinatorStats,
    this.maxSnapshotBytes = defaultMaxSnapshotBytes,
  });

  /// The coordinator service name.
  static const String serviceName = 'metrics';

  /// The default of [maxSnapshotBytes]: 16 MiB.
  static const int defaultMaxSnapshotBytes = 16 * 1024 * 1024;

  /// The largest snapshot (JSON characters) a worker may publish. A scrape
  /// hands every worker's snapshot to the worker being scraped, which
  /// decodes and merges them: up to workers × [maxSnapshotBytes] at once.
  final int maxSnapshotBytes;

  int _refused = 0;

  /// Adds the coordinator's own numbers to the output.
  final Map<String, Object?> Function()? coordinatorStats;

  /// [Coordinator.stats] as metrics, in the shape of
  /// [MetricsRegistry.snapshot]: `coordinator_messages_total` (rate it for
  /// messages per second), `coordinator_rejected_total` and
  /// `coordinator_in_flight`.
  static Map<String, Object?> coordinatorSnapshot(Map<String, Object?> stats) {
    Map<String, Object?> metric(
      String type,
      String help,
      String key,
    ) => <String, Object?>{
      'type': type,
      'help': help,
      'series': <String, Object?>{'': ((stats[key] ?? 0) as num).toDouble()},
    };
    Map<String, Object?> seconds(String help, String key) => <String, Object?>{
      'type': 'gauge',
      'help': help,
      'series': <String, Object?>{'': ((stats[key] ?? 0) as num) / 1000},
    };
    return <String, Object?>{
      'coordinator_messages_total': metric(
        'counter',
        'Messages the coordinator received from the workers.',
        'messages',
      ),
      'coordinator_rejected_total': metric(
        'counter',
        'Messages refused because the coordinator queue was full.',
        'rejected',
      ),
      'coordinator_in_flight': metric(
        'gauge',
        'Asynchronous coordinator calls not answered yet.',
        'in_flight',
      ),
      'coordinator_in_flight_peak': metric(
        'gauge',
        'The most asynchronous coordinator calls pending at once.',
        'in_flight_peak',
      ),
      'coordinator_max_queue': metric(
        'gauge',
        'Pending calls above which the coordinator refuses new ones.',
        'max_queue',
      ),
      'coordinator_expired_total': metric(
        'counter',
        'Requests dropped unanswered because their caller had stopped '
            'waiting.',
        'expired',
      ),
      'coordinator_queue_lag_seconds': seconds(
        'How long a message last waited in the coordinator event loop.',
        'queue_lag_ms',
      ),
      'coordinator_queue_lag_peak_seconds': seconds(
        'The longest a message waited in the coordinator event loop.',
        'queue_lag_peak_ms',
      ),
      // Blueprint #141 §6.6: a wait that was no queue (a busy host, a GC
      // pause, a late timer), never a reason to refuse work.
      'coordinator_starved_seconds': seconds(
        'How long the coordinator last waited for CPU with no queue behind.',
        'starved_ms',
      ),
      'coordinator_starved_peak_seconds': seconds(
        'The longest the coordinator waited for CPU with no queue behind.',
        'starved_peak_ms',
      ),
      // Blueprint #141 K1.
      'coordinator_health': <String, Object?>{
        'type': 'gauge',
        'help':
            'The coordinator state (1 for the current one: healthy, '
            'lagging, saturated).',
        'series': <String, Object?>{
          for (final s in CoordinatorState.values)
            'state="${s.name}"': s.name == stats['state'] ? 1.0 : 0.0,
        },
      },
      'coordinator_deferred': metric(
        'gauge',
        'Calls put off by the coordinator while lagging or saturated.',
        'deferred',
      ),
      'coordinator_deferred_peak': metric(
        'gauge',
        'The most calls put off at once.',
        'deferred_peak',
      ),
      'coordinator_shed_total': <String, Object?>{
        'type': 'counter',
        'help':
            'Calls refused while the coordinator was saturated, by service.',
        'series': <String, Object?>{
          for (final MapEntry(:key, :value)
              in ((stats['shed'] as Map<String, Object?>?) ?? const {}).entries)
            'service="$key"': (value! as num).toDouble(),
        },
      },
      'coordinator_served_total': <String, Object?>{
        'type': 'counter',
        'help': 'Calls the coordinator answered, by priority.',
        'series': <String, Object?>{
          for (final MapEntry(:key, :value)
              in ((stats['served_by_priority'] as Map<String, Object?>?) ??
                      const {})
                  .entries)
            'priority="$key"': (value! as num).toDouble(),
        },
      },
    };
  }

  /// The latest snapshot of each worker as it arrived: JSON text from
  /// [_encodeSnapshot] (or a plain map), decoded only on `collect`.
  final Map<String, Object> _snapshots = {};

  /// When each of [_snapshots] was taken, on the [ProcessClock].
  final Map<String, int> _takenAt = {};

  @override
  String get name => serviceName;

  @override
  Object? handle(String op, Map<String, Object?> args) {
    switch (op) {
      case 'publish':
        return _keep(args) ? null : false;
      case 'snapshots':
        // A scrape: the snapshots as they arrived, merged and rendered by
        // the worker asking, off this event loop (#148). A JSON string is
        // shared with the other isolate, not copied (measured: 16 MB in
        // about 20 µs, against 9 ms for 16 MB of bytes); the list and map
        // around them, and a snapshot that went as a map (a NaN), are.
        if (args.containsKey('snapshot')) {
          _keep(args);
        }
        final stats = coordinatorStats;
        return <String, Object?>{
          'snapshots': _snapshots.values.toList(),
          'coordinator': stats == null
              ? const <String, Object?>{}
              : coordinatorSnapshot(stats()),
        };
      case 'collect':
        // The merged metrics, here: for a caller that asks the coordinator
        // directly. AppMetrics.render asks for 'snapshots'.
        final stats = coordinatorStats;
        return <String, Object?>{
          // Decoded on a scrape (rare), not on every publish (each second).
          ...MetricsRegistry.merge(_snapshots.values.map(_decodeSnapshot)),
          if (stats != null) ...coordinatorSnapshot(stats()),
        };
      default:
        throw CoordinatorException('Unknown metrics op [$op].');
    }
  }

  /// Keeps the snapshot a worker sent, unless it is too large. One that was
  /// taken before what is here (a publish put off while a scrape went first)
  /// is dropped: counters would go backwards.
  bool _keep(Map<String, Object?> args) {
    final snapshot = args['snapshot']!;
    if (snapshot is String && snapshot.length > maxSnapshotBytes) {
      _refused++;
      return false;
    }
    final worker = args['worker']! as String;
    if (args['at'] case final int at) {
      if (at < (_takenAt[worker] ?? at)) {
        return true;
      }
      _takenAt[worker] = at;
    }
    _snapshots[worker] = snapshot;
    return true;
  }

  @override
  void forgetWorker(String worker) {
    _snapshots.remove(worker);
    _takenAt.remove(worker);
  }

  @override
  Map<String, Object?> stats() => <String, Object?>{
    'workers': _snapshots.length,
    'refused': _refused,
  };
}

/// `METRICS_*` configuration.
final class MetricsConfig implements ConfigSection {
  /// Metrics settings; usually from `.env` (`METRICS_*`).
  const MetricsConfig({
    this.enabled = false,
    this.path = '/metrics',
    this.token,
    this.maxSeries = MetricsRegistry.defaultMaxSeries,
  });

  /// The settings in `METRICS_*`. A `METRICS_TOKEN` that is set but empty
  /// (or only spaces) stops the boot: it reads as "protected" while a bare
  /// `Authorization: Bearer ` would match it.
  factory MetricsConfig.fromEnv(Env env) {
    final token = env.maybeString('METRICS_TOKEN');
    if (token != null && token.trim().isEmpty) {
      throw const ConfigException(
        'METRICS_TOKEN is set but empty: give it a value, or remove it to '
        'serve /metrics without a token.',
      );
    }
    return MetricsConfig(
      enabled: env.boolean('METRICS_ENABLED', false),
      path: env.filled('METRICS_PATH') ?? '/metrics',
      token: token,
      maxSeries: env.integer(
        'METRICS_MAX_SERIES',
        MetricsRegistry.defaultMaxSeries,
      ),
    );
  }

  /// Series per metric and worker before new label sets are counted in
  /// [overflowSeries] (`METRICS_MAX_SERIES`, `0`: no limit).
  final int maxSeries;

  /// Whether `/metrics` is served.
  final bool enabled;

  /// The path it is served at.
  final String path;

  /// When set, `/metrics` requires `Authorization: Bearer <token>`.
  final String? token;

  @override
  String get key => 'metrics';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'enabled': enabled,
    'path': path,
    'protected': token != null,
    'max_series': maxSeries,
  };
}

/// Framework metrics: HTTP, queue and process (BLUEPRINT_V2 §7.10.4).
final class AppMetrics {
  /// Nothing while it cannot be read: that takes a file, and a server that has
  /// none left still has to say so in its other metrics.
  static MetricSeries _residentMemory() {
    try {
      return [(const {}, ProcessInfo.currentRss.toDouble())];
    } on Object {
      return const [];
    }
  }

  /// The framework's metrics in [registry].
  AppMetrics(this.registry, {this.channel}) {
    requests = registry.counter(
      'http_requests_total',
      'HTTP requests by method, route and status.',
    );
    duration = registry.histogram(
      'http_request_duration_seconds',
      'HTTP request latency by method and route.',
    );
    timeouts = registry.counter(
      'http_request_timeouts_total',
      'Requests that ran past their timeout, by mode '
          '(HTTP_CANCEL_ON_TIMEOUT) and by what their work waited on '
          '(query, transaction, http, lock, after_commit, sync_job, '
          'handler).',
    );
    overrun = registry.histogram(
      'http_request_overrun_seconds',
      'How long the work of a request ran on past its timeout, by mode.',
    );
    inFlight = registry.gauge(
      'http_requests_in_flight',
      'Requests currently being handled, by worker isolate.',
    );
    jobs = registry.counter('queue_jobs_total', 'Queue jobs by status.');
    afterCommitPushFailures = registry.counter(
      'queue_after_commit_push_failures_total',
      'Jobs dispatched inside a transaction that could not be pushed after '
          'the commit, by connection (their locks were given back).',
    );
    shed = registry.counter(
      'http_requests_shed_total',
      'Requests refused with 503 by load shedding '
          '(HTTP_MAX_IN_FLIGHT, HTTP_MAX_QUEUE_DELAY), by worker isolate.',
    );
    handlerLimit = registry.gauge(
      'http_handler_limit',
      'The limit on the handlers a worker runs at once '
          '(HTTP_MAX_CONCURRENCY), by worker isolate. With auto, handlers '
          'that were given 100 database connections are not counted. No '
          'series without a limit.',
    );
    waiting = registry.gauge(
      'http_requests_waiting',
      'Requests waiting for a handler turn (HTTP_MAX_CONCURRENCY), by '
          'worker isolate. No series without a limit.',
    );
    writeFailures = registry.counter(
      'http_response_write_failures_total',
      'Responses that could not be written whole (a body that did not '
          'match its declared length, a source that failed), by worker '
          'isolate.',
    );
    uncompressed = registry.counter(
      'http_responses_uncompressed_total',
      'Large responses CompressResponseMiddleware left uncompressed because '
          'no worker isolate was free, by reason (wait: none came free '
          'within HTTP_COMPRESS_OFFLOAD_WAIT, queue_full: '
          'Concurrency.maxQueue refused it).',
    );
    uncaughtErrors = registry.counter(
      'http_server_uncaught_errors_total',
      'Errors nothing in the server caught, each logged at error level, '
          'by worker isolate.',
    );
    slowClients = registry.counter(
      'realtime_slow_clients_total',
      'WebSockets and server-sent event streams closed because the client '
          'read too slowly, by transport and worker isolate.',
    );
    reverbRejected = registry.counter(
      'reverb_rejected_total',
      'Pusher connections, messages and subscriptions refused, by reason '
          '(connection_quota, rate_limit, client_event_rate, channel_limit).',
    );
    reverbRateLimited = registry.counter(
      'reverb_rate_limited_total',
      'Pusher messages refused with 4301 Rate limit exceeded, by app.',
    );
    broadcastShed = registry.counter(
      'broadcast_shed_total',
      'Broadcasts dropped because the coordinator could not take them, by '
          'reason (overloaded, timeout).',
    );
    reverbConnections = registry.gauge(
      'reverb_connections',
      'Open Pusher connections, by app and worker isolate.',
    );
    reverbChannels = registry.gauge(
      'reverb_channels',
      'Pusher channel subscriptions, by app and channel type (public, '
          'private, presence, encrypted).',
    );
    reverbMessages = registry.counter(
      'reverb_messages_total',
      'Pusher messages, by app and direction (in: from clients, out: frames '
          'sent to clients).',
    );
    reverbFanout = registry.histogram(
      'reverb_fanout_seconds',
      'Time to hand one frame to every isolate (and the other servers) '
          'subscribed to its channel, by app.',
      buckets: coordinatorBuckets,
    );
    registry.counter(
      'log_lines_dropped_total',
      'Log lines dropped because the output (stdout, stderr, the log file) '
          'fell behind or failed.',
      collect: () => LogLineQueue.droppedTotal.toDouble(),
    );
    registry.gauge(
      'process_resident_memory_bytes',
      'Resident set size of the process.',
      collectSeries: _residentMemory,
    );
    final remote = channel;
    if (remote is RemoteCoordinatorChannel) {
      // Under a supervisor every rate limit, process cache read and lock
      // is a round trip to the coordinator; its p99 says when to move
      // that state elsewhere (`dartisan coordinator:stats --url`).
      final calls = registry.histogram(
        'coordinator_call_duration_seconds',
        'Round trips from this worker to the coordinator, by service.',
        buckets: coordinatorBuckets,
      );
      final timeouts = registry.counter(
        'coordinator_call_timeouts_total',
        'Coordinator calls from this worker that timed out, by service.',
      );
      remote.onCallDuration = (String service, Duration roundTrip) =>
          calls.observe(roundTrip.inMicroseconds / 1e6, {'service': service});
      remote.onCallTimeout = (String service) =>
          timeouts.inc({'service': service});
      // Blueprint #141 K1: what the coordinator last said of its health,
      // and the calls this worker failed at once instead of waiting.
      final state = registry.gauge(
        'coordinator_state',
        'The coordinator state this worker last heard (1 for the current '
            'one: healthy, lagging, saturated).',
      );
      final shortCircuits = registry.counter(
        'coordinator_short_circuit_total',
        'Coordinator calls this worker failed at once because the '
            'coordinator was saturated, by service.',
      );
      void showState(CoordinatorState current) {
        for (final s in CoordinatorState.values) {
          state.set(s == current ? 1 : 0, {'state': s.name});
        }
      }

      showState(remote.coordinatorState);
      // Blueprint #141 K1b: bulk calls a full buffer dropped or refused
      // (worker reports, metrics snapshots and Horizon records are dropped
      // without telling their callers, so this is their only trace;
      // Review #153), and the window and buffer as they are now.
      final dropped = registry.counter(
        'coordinator_bulk_dropped_total',
        'Bulk calls this worker dropped or refused because its bulk buffer '
            'was full, by service and overflow policy.',
      );
      registry
        ..gauge(
          'coordinator_bulk_waiting',
          'Bulk calls of this worker waiting for credit.',
          collect: () => remote.bulkWaiting.toDouble(),
        )
        ..gauge(
          'coordinator_bulk_in_flight',
          'Bulk calls of this worker sent and not answered yet.',
          collect: () => remote.bulkInFlight.toDouble(),
        );
      remote
        ..onStateChange = showState
        ..onShortCircuit = (String service) {
          shortCircuits.inc({'service': service});
        }
        ..onBulkOverflow = (String service, BulkOverflow overflow) {
          dropped.inc({'service': service, 'overflow': overflow.name});
        };
    }
  }

  /// Buckets of `coordinator_call_duration_seconds`: a call answered in
  /// place takes tens of microseconds, a queued one milliseconds.
  static const List<double> coordinatorBuckets = <double>[
    0.0001,
    0.00025,
    0.0005,
    0.001,
    0.0025,
    0.005,
    0.01,
    0.025,
    0.05,
    0.1,
    0.25,
    1,
  ];

  /// The registry holding the metrics.
  final MetricsRegistry registry;

  /// Coordinator channel for cross-isolate aggregation (remote only).
  final CoordinatorChannel? channel;

  /// Requests by method, route and status.
  late final Counter requests;

  /// Request durations.
  late final Histogram duration;

  /// Requests that ran past their timeout.
  late final Counter timeouts;

  /// How long the work of such a request ran on.
  late final Histogram overrun;

  /// Requests in progress.
  late final Gauge inFlight;

  /// Jobs by outcome.
  late final Counter jobs;

  /// Jobs a transaction dispatched that could not be pushed after commit.
  late final Counter afterCommitPushFailures;

  /// Requests shed under load.
  late final Counter shed;

  /// The handler limit of each worker that has one.
  late final Gauge handlerLimit;

  /// Requests waiting for a handler turn, by worker.
  late final Gauge waiting;

  /// Responses that could not be written whole.
  late final Counter writeFailures;

  /// Large responses left uncompressed because no worker was free.
  late final Counter uncompressed;

  /// Counts one response left uncompressed for [reason] (`wait`,
  /// `queue_full`).
  void recordUncompressed(String reason) =>
      uncompressed.inc({'reason': reason});

  /// Errors nothing in the server caught.
  late final Counter uncaughtErrors;

  /// Realtime clients closed for reading too slowly.
  late final Counter slowClients;

  /// Pusher connections, messages and subscriptions refused.
  late final Counter reverbRejected;

  /// Pusher messages refused for a rate limit.
  late final Counter reverbRateLimited;

  /// Broadcasts dropped because the coordinator could not take them.
  late final Counter broadcastShed;

  /// Counts one broadcast dropped for [reason] (`overloaded`, `timeout`).
  void recordBroadcastShed(String reason) =>
      broadcastShed.inc({'reason': reason});

  /// Open Pusher connections (`reverb_connections{app,worker}`).
  late final Gauge reverbConnections;

  /// Channel subscriptions (`reverb_channels{app,type}`).
  late final Gauge reverbChannels;

  /// Messages in and out (`reverb_messages_total{app,direction}`).
  late final Counter reverbMessages;

  /// Fan-out time of one frame (`reverb_fanout_seconds{app}`).
  late final Histogram reverbFanout;

  /// Counts [delta] (1 or -1) open connections of [app] on this worker.
  void recordReverbConnection(String app, int delta) =>
      reverbConnections.inc({'app': app, 'worker': _worker}, delta.toDouble());

  /// Counts [delta] (1 or -1) subscriptions of [app] to a channel of
  /// [type].
  void recordReverbSubscription(String app, String type, int delta) =>
      reverbChannels.inc({'app': app, 'type': type}, delta.toDouble());

  /// Counts one message of [app] in [direction] (`in`, `out`).
  void recordReverbMessage(String app, String direction) =>
      reverbMessages.inc({'app': app, 'direction': direction});

  /// Records the fan-out of one frame of [app].
  void recordReverbFanout(String app, Duration took) =>
      reverbFanout.observe(took.inMicroseconds / 1e6, {'app': app});

  /// The `worker` label of [inFlight] and [shed]: the isolate's name
  /// (`daravel-worker-N` under a supervisor, the same after a respawn, so
  /// there is one value per worker). Workers share the port, which spreads
  /// connections rather than requests, and this shows when one is busier.
  late final String _worker =
      Isolate.current.debugName ?? '${Isolate.current.hashCode}';

  /// Where a scrape says that it left something out.
  @internal
  void Function(String message)? onWarning;

  final Set<String> _warnedOf = <String>{};

  void _warnOfTypes(String name) {
    if (_warnedOf.add(name)) {
      onWarning?.call(
        'The metric [$name] is of one type in one isolate and of another type '
        'in another. /metrics shows the first and leaves the other out: give '
        'one of them another name.',
      );
    }
  }

  /// The label key of `{'worker': _worker}`, built once.
  late final String _workerKey = _labelKey({'worker': _worker});

  /// The escaped `route` label of each route pattern (bounded by the route
  /// table, plus `unmatched`), so a request does not escape it again.
  final Map<String, String> _routeLabels = <String, String>{};

  /// HTTP methods recorded under their own name; any other token (which
  /// `dart:io` accepts and the kernel answers with 404/405) is `other`, so
  /// the `method` label stays bounded.
  static const Set<String> knownMethods = <String>{
    'GET',
    'HEAD',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
    'OPTIONS',
  };

  /// The `method` label of [method]: itself when in [knownMethods],
  /// `other` otherwise.
  static String methodLabel(String method) =>
      knownMethods.contains(method) ? method : 'other';

  /// Counts one request refused by load shedding on this worker.
  void recordShed() => shed._incKey(_workerKey);

  /// Shows [limit] as the handler limit this worker applies.
  void recordHandlerLimit(int limit) =>
      handlerLimit.set(limit.toDouble(), {'worker': _worker});

  /// Adds [change] to the requests of this worker that wait for a
  /// handler turn (0 shows the series before the first one waits).
  void recordWaiting(int change) =>
      waiting._incKey(_workerKey, change.toDouble());

  /// Counts one request that ran past its timeout while its work waited
  /// on [waitingOn], under the [mode] of `HTTP_CANCEL_ON_TIMEOUT`.
  void recordTimeout(String mode, String waitingOn) =>
      timeouts.inc({'mode': mode, 'waiting_on': waitingOn});

  /// Records that the work of such a request ended [past] its timeout.
  void recordOverrun(String mode, Duration past) =>
      overrun.observe(past.inMicroseconds / 1e6, {'mode': mode});

  /// Counts one response this worker could not write whole.
  void recordWriteFailure() => writeFailures._incKey(_workerKey);

  /// Counts one error nothing in this worker's server caught.
  void recordUncaughtError() => uncaughtErrors._incKey(_workerKey);

  /// Records one finished request (what [MetricsMiddleware] does).
  void recordRequest(String method, String route, int status, double seconds) {
    final routeLabel = _routeLabels[route] ??= _escapeLabel(route);
    final methodAndRoute =
        'method="${methodLabel(method)}",route="$routeLabel"';
    requests._incKey('$methodAndRoute,status="$status"');
    duration._observeKey(seconds, methodAndRoute);
  }

  /// Counts one realtime client of [transport] (`websocket`, `sse`) closed
  /// on this worker for reading too slowly.
  void recordSlowClient(String transport) =>
      slowClients.inc({'transport': transport, 'worker': _worker});

  /// Counts one refusal of the Pusher server of [app], for [reason]
  /// (`PusherServer.onRejected`); both rate limits also count in
  /// `reverb_rate_limited_total`.
  void recordReverbRejected(String reason, {String app = ''}) {
    reverbRejected.inc({'app': app, 'reason': reason});
    if (reason == 'rate_limit' || reason == 'client_event_rate') {
      reverbRateLimited.inc({'app': app});
    }
  }

  /// The buckets of `db_pool_wait_seconds`, in seconds: most waits are
  /// none at all, so they start well under the query latencies'.
  static const List<double> poolWaitBuckets = <double>[
    0.0005,
    0.001,
    0.0025,
    0.005,
    0.01,
    0.025,
    0.05,
    0.1,
    0.25,
    0.5,
    1,
    2.5,
    5,
    10,
  ];

  /// The series of `db_pool_wait_seconds` that a pooled driver of
  /// [connection] observes each wait for a connection in (#689), as the
  /// application's `PoolWaitMetrics` does.
  static LabelledHistogram poolWait(
    MetricsRegistry registry,
    String connection,
  ) => registry
      .histogram(
        'db_pool_wait_seconds',
        'Time a query or a transaction waited for a pooled connection, '
            'opening a new one included, by connection.',
        buckets: poolWaitBuckets,
      )
      .labelled({'connection': connection});

  /// Shows that this isolate's `Http.breaker` of [service] is in [state].
  @internal
  void recordBreaker(String service, BreakerState state) {
    final gauge = registry.gauge(
      'http_client_breaker_state',
      'Worker isolates whose Http.breaker of a service is open or '
          'half_open (one call tries it again), by service and state. No '
          'series before the first change.',
    );
    for (final shown in const [BreakerState.open, BreakerState.halfOpen]) {
      gauge.set(shown == state ? 1 : 0, {
        'service': service,
        'state': shown.label,
      });
    }
  }

  /// Counts a call that `Http.breaker` refused.
  @internal
  void recordBreakerRefusal(HttpBreakerException refusal) => registry
      .counter(
        'http_client_breaker_refused_total',
        'Outgoing calls that Http.breaker did not make, by service and '
            'reason (open, full).',
      )
      .inc({
        'service': refusal.service,
        'reason': refusal.isFull ? 'full' : 'open',
      });

  /// Shows the database pools and the cache stores on /metrics, read at
  /// render time from [pools] and [caches] (#689):
  /// `db_pool_connections{connection,state,worker}` (`in_use`, and `idle`
  /// when the driver sees it), `db_pool_waiting{connection,worker}`,
  /// `db_pool_reads_sent_again_total{connection}` (with shared reads) and
  /// `cache_operations_total{store,result}` (`hit`, `miss`, `write`,
  /// `forget`). The pool gauges carry the worker isolate, since each one
  /// has its own pool; the cache counts are summed over the isolates.
  /// `health_check_up{check,critical,worker}` is what each readiness check
  /// answered last ([health]), with no series before the first probe.
  @internal
  void watchResources({
    required Map<String, PoolUsage> Function() pools,
    required Map<String, CacheStats> Function() caches,
    required Map<String, ({bool ok, bool critical})> Function() health,
  }) {
    registry
      ..gauge(
        'health_check_up',
        'Whether a readiness check passed (1) or failed (0) when /up/ready '
            'last ran it, by check, whether it is critical, and worker '
            'isolate.',
        collectSeries: () => [
          for (final MapEntry(key: check, value: result) in health().entries)
            (
              {
                'check': check,
                'critical': '${result.critical}',
                'worker': _worker,
              },
              result.ok ? 1 : 0,
            ),
        ],
      )
      ..gauge(
        'db_pool_connections',
        'Pooled database connections by connection, state (in_use, idle) '
            'and worker isolate.',
        collectSeries: () => [
          for (final MapEntry(key: connection, value: usage)
              in pools().entries) ...[
            (
              {'connection': connection, 'state': 'in_use', 'worker': _worker},
              usage.inUse.toDouble(),
            ),
            if (usage.idle case final idle?)
              (
                {'connection': connection, 'state': 'idle', 'worker': _worker},
                idle.toDouble(),
              ),
          ],
        ],
      )
      ..gauge(
        'db_pool_waiting',
        'Queries and transactions waiting for a pooled connection, by '
            'connection and worker isolate.',
        collectSeries: () => [
          for (final MapEntry(key: connection, value: usage) in pools().entries)
            (
              {'connection': connection, 'worker': _worker},
              usage.waiting.toDouble(),
            ),
        ],
      )
      ..counter(
        'db_pool_reads_sent_again_total',
        'Reads sharing a connection (DB_PGSQL_SHARED_READS, '
            'DB_MYSQL_SHARED_READS) that were sent once more, by connection: '
            'stopped because others waited behind them, or left over when '
            'PostgreSQL ended the connection.',
        collectSeries: () => [
          for (final MapEntry(key: connection, value: usage) in pools().entries)
            if (usage.readsSentAgain case final count?)
              ({'connection': connection}, count.toDouble()),
        ],
      )
      ..counter(
        'cache_operations_total',
        'Cache reads (hit, miss), keys written (write) and keys forgotten '
            '(forget), by store.',
        collectSeries: () => [
          for (final MapEntry(key: store, value: stats) in caches().entries)
            for (final (result, count) in [
              ('hit', stats.hits),
              ('miss', stats.misses),
              ('write', stats.writes),
              ('forget', stats.forgets),
            ])
              ({'store': store, 'result': result}, count.toDouble()),
        ],
      );
  }

  /// Exposition text: merged across workers under a supervisor.
  Future<String> render() async {
    final remote = channel;
    if (remote is LocalCoordinatorChannel) {
      // One isolate: the coordinator is in this one; add its counters, and
      // what the embedded workers published to it.
      final coordinator = remote.coordinator;
      final service = coordinator.service(MetricsService.serviceName);
      final own = registry.snapshot();
      return MetricsRegistry.renderSnapshot(<String, Object?>{
        if (service is MetricsService && service._snapshots.isNotEmpty)
          ...MetricsRegistry._merge([
            own,
            ...service._snapshots.values.map(_decodeSnapshot),
          ], onConflict: _warnOfTypes)
        else
          ...own,
        // Of the process, not a sum.
        'process_resident_memory_bytes': ?own['process_resident_memory_bytes'],
        ...MetricsService.coordinatorSnapshot(coordinator.stats()),
      });
    }
    if (remote == null || !remote.isRemote) {
      return registry.render();
    }
    // RSS is per process: report it once, not once per worker.
    final at = ProcessClock.now;
    final own = registry.snapshot();
    // With the scrape, not published before it: a publish is a bulk call,
    // which a saturated coordinator refuses, and then nobody could scrape.
    final answer =
        (await remote.call(MetricsService.serviceName, 'snapshots', {
              'worker': _worker,
              'at': at,
              'snapshot': _encodeSnapshot(own),
            }))!
            as Map<String, Object?>;
    // Merged here, on the worker being scraped, not on the coordinator,
    // whose event loop answers every worker's rate limits and locks.
    final result = <String, Object?>{
      ...MetricsRegistry._merge(
        (answer['snapshots']! as List<Object?>).map((s) => _decodeSnapshot(s!)),
        onConflict: _warnOfTypes,
      ),
      ...answer['coordinator']! as Map<String, Object?>,
    };
    if (own.containsKey('process_resident_memory_bytes')) {
      result['process_resident_memory_bytes'] =
          own['process_resident_memory_bytes'];
    }
    return MetricsRegistry.renderSnapshot(result);
  }

  /// Publishes this worker's snapshot periodically (supervisor mode): on
  /// a tick after a change, and on every [heartbeat]th tick regardless
  /// (gauges computed at render time change without an update). An idle
  /// worker therefore sends one snapshot per [heartbeat] ticks, not one
  /// per tick. A publish that fails (a timeout on a busy machine, a full
  /// bulk buffer, a refusal) is sent again on the next tick: only a
  /// snapshot the coordinator took counts as published, or the merged
  /// `/metrics` would lack this worker until the next heartbeat. While a
  /// publish waits for its answer no other is sent: a coordinator slower
  /// than a tick would otherwise get the same snapshot once per tick,
  /// more load exactly when it is slow.
  Timer? startPublishing({
    Duration every = const Duration(seconds: 1),
    int heartbeat = 15,
  }) {
    final remote = channel;
    if (remote == null || !remote.isRemote) {
      return null;
    }
    int? published;
    var idleTicks = 0;
    var inFlight = false;
    return Timer.periodic(every, (_) {
      if (inFlight) {
        return;
      }
      final changes = registry._changes;
      if (changes == published && ++idleTicks < heartbeat) {
        return;
      }
      idleTicks = 0;
      inFlight = true;
      remote
          .callBulk(
            MetricsService.serviceName,
            'publish',
            {
              'worker': _worker,
              'at': ProcessClock.now,
              'snapshot': _encodeSnapshot(registry.snapshot()),
            },
            // The next snapshot supersedes it.
            overflow: BulkOverflow.dropOldest,
          )
          .then(
            (_) {
              // Taken. The publish's own round trip is one update of
              // `coordinator_call_*`: alone, it is not worth a publish.
              published = registry._changes == changes + 1
                  ? changes + 1
                  : changes;
            },
            // Not taken: `published` stays, so the next tick sends again.
            onError: (Object _) {},
          )
          .whenComplete(() => inFlight = false)
          .ignore();
    });
  }
}

/// Records request count, latency and in-flight gauge. The `route` label is
/// the route pattern (`/users/{id}`), never the raw path, to bound
/// cardinality; unmatched requests use `unmatched`. The `method` label is
/// one of [AppMetrics.knownMethods] or `other`.
final class MetricsMiddleware implements Middleware {
  /// Counts every request in [metrics].
  const MetricsMiddleware(this.metrics);

  /// The metrics updated.
  final AppMetrics metrics;

  @override
  Future<Response> handle(Request request, Next next) async {
    final stopwatch = Stopwatch()..start();
    final inFlight = metrics.inFlight;
    final worker = metrics._workerKey;
    inFlight._incKey(worker, 1);
    var status = 500;
    try {
      final response = await next(request);
      status = response.status;
      return response;
    } finally {
      inFlight._incKey(worker, -1);
      metrics.recordRequest(
        request.method,
        request.route?.path ?? 'unmatched',
        status,
        stopwatch.elapsedMicroseconds / 1e6,
      );
    }
  }
}
