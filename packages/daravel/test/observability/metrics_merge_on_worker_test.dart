import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A scrape under a supervisor merges the workers' metrics on the worker
/// being scraped: the coordinator hands over the snapshots as they were
/// published, so merging and rendering every worker's series no longer
/// runs on its event loop, in front of rate limits and locks (#148).
void main() {
  test('snapshots answers the published snapshots as they arrived, and the '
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
    expect(identical(snapshots.first, first), isTrue, reason: 'not decoded');
    expect(snapshots.last, const {'up': 1});
    final coordinator = answer['coordinator']! as Map<String, Object?>;
    expect(
      ((coordinator['coordinator_messages_total']! as Map)['series']!
          as Map)[''],
      7.0,
    );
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
}

final class _OpsSpy implements CoordinatorService {
  _OpsSpy(this.inner, this.ops);

  final CoordinatorService inner;
  final List<String> ops;

  @override
  String get name => inner.name;

  @override
  FutureOr<Object?> handle(String op, Map<String, Object?> args) {
    ops.add(op);
    return inner.handle(op, args);
  }

  @override
  Map<String, Object?> stats() => inner.stats();
}
