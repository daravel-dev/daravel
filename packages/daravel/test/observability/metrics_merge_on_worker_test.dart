import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Bounds that count how often one of them is read.
final class _Read extends ListBase<int> {
  _Read(this._bounds);

  final List<int> _bounds;
  static int times = 0;

  @override
  int get length => _bounds.length;
  @override
  set length(int _) => throw UnsupportedError('');
  @override
  int operator [](int index) {
    times++;
    return _bounds[index];
  }

  @override
  void operator []=(int index, int value) => throw UnsupportedError('');
}

/// A scrape under a supervisor merges the workers' metrics on the worker
/// being scraped: the coordinator hands over the snapshots as they were
/// published, so merging and rendering every worker's series no longer
/// runs on its event loop, in front of rate limits and locks (#148).
void main() {
  test('snapshots answers the published snapshots as they arrived (a '
      'string is shared with the asking isolate, not decoded here), and the '
      "coordinator's own numbers", () {
    final service = MetricsService(
      coordinatorStats: () => const {'messages': 7},
    );
    const first =
        '{"queue_jobs_total":{"type":"counter","help":"Jobs.",'
        '"series":{"status=\\"processed\\"":2.0}}}';
    service.handle('publish', {
      'worker': 'daravel-worker-0',
      'snapshot': first,
    });
    service.handle('publish', {
      'worker': 'daravel-worker-1',
      'snapshot': const {'up': 1},
    });
    final answer = service.handle('snapshots', const {})! as Map;
    final snapshots = answer['snapshots']! as List<Object?>;
    expect(snapshots, hasLength(2));
    expect(
      identical(snapshots.first, first),
      isTrue,
      reason: 'the string as published: not decoded on the coordinator',
    );
    expect(snapshots.last, const {'up': 1});
    final coordinator = answer['coordinator']! as Map<String, Object?>;
    expect(
      ((coordinator['coordinator_messages_total']! as Map)['series']!
          as Map)[''],
      7.0,
    );
  });

  test('a scrape is answered while the coordinator is saturated, with what '
      'this worker counted since it last published', () async {
    final service = MetricsService(
      coordinatorStats: () => const {'messages': 7},
    );
    final coordinator = Coordinator()..register(service);
    addTearDown(coordinator.close);
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    final metrics = AppMetrics(MetricsRegistry(), channel: channel);
    metrics.jobs.inc({'status': 'processed'}, 2);
    final publishing = metrics.startPublishing(
      every: const Duration(milliseconds: 1),
    )!;
    while (service.stats()['workers'] == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    publishing.cancel();

    coordinator.observeLag(const Duration(seconds: 1));
    while (channel.coordinatorState != CoordinatorState.saturated) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    metrics.jobs.inc({'status': 'processed'}, 3);
    final text = await metrics.render();
    // Once, not beside the snapshot it had published.
    expect(text, contains('queue_jobs_total{status="processed"} 5'));
    expect(text, contains('coordinator_messages_total'));
  });

  test(
    'render asks for the snapshots, not the merged collect, and shows '
    'what it did: every worker summed, with the coordinator numbers',
    () async {
      final ops = <String>[];
      final service = _OpsSpy(
        MetricsService(coordinatorStats: () => const {'messages': 7}),
        ops,
      );
      final coordinator = Coordinator()..register(service);
      addTearDown(coordinator.close);
      final channel = RemoteCoordinatorChannel(coordinator.listen());
      addTearDown(channel.close);

      final other = MetricsRegistry()
        ..counter('queue_jobs_total', 'Jobs.').inc({'status': 'processed'}, 3);
      await channel.call(MetricsService.serviceName, 'publish', {
        'worker': 'daravel-worker-9',
        'snapshot': jsonEncode(other.snapshot()),
      });
      final metrics = AppMetrics(MetricsRegistry(), channel: channel);
      metrics.jobs.inc({'status': 'processed'}, 2);

      final text = await metrics.render();
      expect(text, contains('queue_jobs_total{status="processed"} 5'));
      expect(text, contains('coordinator_messages_total 7'));
      expect(ops, isNot(contains('collect')));
    },
  );

  test('a publish put off until after a scrape does not take the count '
      'back', () {
    Map<String, Object?> snapshot(double n) => {
      'n': {
        'type': 'counter',
        'help': 'N.',
        'series': {'': n},
      },
    };
    double count(MetricsService service) =>
        ((((service.handle('collect', const {})! as Map)['n']!
                    as Map)['series']!
                as Map)['']!
            as double);
    final service = MetricsService()
      ..handle('snapshots', {
        'worker': 'a',
        'snapshot': snapshot(100),
        'at': 2000,
      })
      ..handle('publish', {
        'worker': 'a',
        'snapshot': snapshot(90),
        'at': 1000,
      });
    expect(count(service), 100);
    service.handle('publish', {
      'worker': 'a',
      'snapshot': snapshot(110),
      'at': 3000,
    });
    expect(count(service), 110);
  });

  test('a scrape and a publish say when the snapshot was taken', () async {
    final at = <Object?>[];
    final coordinator = Coordinator()..register(_AtSpy(at));
    addTearDown(coordinator.close);
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    final metrics = AppMetrics(MetricsRegistry(), channel: channel);
    await metrics.render();
    final timer = metrics.startPublishing(
      every: const Duration(milliseconds: 5),
    );
    addTearDown(() => timer?.cancel());
    metrics.jobs.inc({'status': 'processed'});
    final waited = Stopwatch()..start();
    while (at.length < 2 && waited.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(at.length, greaterThanOrEqualTo(2));
    expect(at[1]! as int, greaterThan(at[0]! as int));
  });

  test('two bucket lists are compared once, not for every series', () {
    Map<String, Object?> snapshot(int from) => {
      'h': {
        'type': 'histogram',
        'help': 'H.',
        'buckets': _Read([for (var i = 0; i < 50; i++) from + i]),
        'series': {
          for (var i = 0; i < 100; i++)
            'id="$i"': {'counts': List.filled(50, 1), 'sum': 1, 'count': 1},
        },
      },
    };
    _Read.times = 0;
    final merged = MetricsRegistry.merge([snapshot(1), snapshot(51)]);
    expect(_Read.times, lessThan(1000));
    expect(((merged['h']! as Map)['series']! as Map)['id="7"'], {
      'counts': List.filled(50, 1),
      'sum': 2,
      'count': 2,
    });
  });

  test('collect still answers the merged metrics, for a caller that asks '
      'the coordinator directly', () {
    final service = MetricsService();
    service.handle('publish', {
      'worker': 'a',
      'snapshot': const {
        'n': {
          'type': 'counter',
          'help': 'N.',
          'series': {'': 1.0},
        },
      },
    });
    service.handle('publish', {
      'worker': 'b',
      'snapshot': const {
        'n': {
          'type': 'counter',
          'help': 'N.',
          'series': {'': 2.0},
        },
      },
    });
    final merged = service.handle('collect', const {})! as Map;
    expect(((merged['n']! as Map)['series']! as Map)[''], 3.0);
  });

  test('render gives byte for byte what collect gave: two workers, a '
      "histogram, a gauge, this worker's RSS and the coordinator's "
      'numbers', () async {
    final ops = <String>[];
    final published = <String, Object?>{};
    const stats = <String, Object?>{
      'messages': 41,
      'rejected': 2,
      'in_flight': 1,
      'in_flight_peak': 3,
      'max_queue': 10000,
      'expired': 5,
    };
    final inner = MetricsService(coordinatorStats: () => stats);
    final service = _OpsSpy(inner, ops, published);
    final coordinator = Coordinator()..register(service);
    addTearDown(coordinator.close);
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);

    final other = MetricsRegistry();
    other.counter('queue_jobs_total', 'Jobs.').inc({'status': 'processed'}, 3);
    other.histogram('lat', 'Latency.').observe(0.3);
    other.gauge('workers_busy', 'Busy.').set(4, {'pool': 'a'});
    // Another worker's RSS too: summed it would count the process twice,
    // so the scraped worker's own replaces the sum.
    other.gauge('process_resident_memory_bytes', 'Resident memory.').set(1e9);
    await channel.call(MetricsService.serviceName, 'publish', {
      'worker': 'daravel-worker-9',
      'snapshot': jsonEncode(other.snapshot()),
    });
    final metrics = AppMetrics(MetricsRegistry(), channel: channel);
    metrics.jobs.inc({'status': 'processed'}, 2);
    metrics.registry.histogram('lat', 'Latency.')
      ..observe(0.2)
      ..observe(1.5);
    metrics.registry.gauge('workers_busy', 'Busy.').set(1, {'pool': 'b'});

    final text = await metrics.render();
    expect(ops, contains('snapshots'));

    final own = published.entries
        .singleWhere((e) => e.key != 'daravel-worker-9')
        .value!;
    final ownSnapshot =
        (own is String ? jsonDecode(own) : own) as Map<String, Object?>;
    expect(ownSnapshot, contains('process_resident_memory_bytes'));
    final merged =
        Map<String, Object?>.of(
            inner.handle('collect', const {})! as Map<String, Object?>,
          )
          ..['process_resident_memory_bytes'] =
              ownSnapshot['process_resident_memory_bytes'];
    expect(text, MetricsRegistry.renderSnapshot(merged));
    expect(text, contains('queue_jobs_total{status="processed"} 5'));
    expect(text, contains('lat_count 3'));
    expect(text, contains('coordinator_expired_total 5'));
  });
}

final class _OpsSpy implements CoordinatorService {
  _OpsSpy(this.inner, this.ops, [Map<String, Object?>? published])
    : published = published ?? <String, Object?>{};

  final CoordinatorService inner;
  final List<String> ops;

  /// The latest snapshot each worker sent, as it arrived.
  final Map<String, Object?> published;

  @override
  String get name => inner.name;

  @override
  FutureOr<Object?> handle(String op, Map<String, Object?> args) {
    ops.add(op);
    if (args.containsKey('snapshot')) {
      published[args['worker']! as String] = args['snapshot'];
    }
    return inner.handle(op, args);
  }

  @override
  Map<String, Object?> stats() => inner.stats();
}

/// Notes when each snapshot says that it was taken.
final class _AtSpy implements CoordinatorService {
  _AtSpy(this.at);
  final List<Object?> at;
  final _inner = MetricsService();

  @override
  String get name => _inner.name;

  @override
  FutureOr<Object?> handle(String op, Map<String, Object?> args) {
    if (args.containsKey('snapshot')) {
      at.add(args['at']);
    }
    return _inner.handle(op, args);
  }

  @override
  Map<String, Object?> stats() => _inner.stats();
}
