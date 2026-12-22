import 'dart:async';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// #993, third scenario: what a worker sent before it exited must not bring
/// it back once the coordinator has forgotten it, nor replace what the next
/// worker of its name reported.
void main() {
  const worker = 'daravel-worker-1';
  late Coordinator coordinator;
  late ReceivePort exits;

  setUp(() {
    coordinator = Coordinator(probeEvery: const Duration(hours: 1))
      ..register(MetricsService())
      ..register(WorkerReportService())
      ..register(ChannelMembershipService());
    // As the supervisor hears of an exit: a message behind all the worker's.
    exits = ReceivePort();
  });
  tearDown(() {
    exits.close();
    coordinator.close();
  });

  Map<String, Object?> snapshot(num requests) => {
    'http_requests_total': {
      'type': 'counter',
      'help': 'Requests.',
      'series': {'': requests},
    },
  };

  Future<Object?> metrics() => coordinator.handle('metrics', 'collect', {});
  Future<Object?> reports() =>
      coordinator.handle('worker_reports', 'collect', {'topic': 'pulse'});

  /// A worker that reports and exits at once.
  Future<void> reportAndExit() async {
    final remote = RemoteCoordinatorChannel(
      coordinator.listen(),
      worker: worker,
    );
    addTearDown(remote.close);
    // Nobody waits for the answers: the isolate is gone.
    remote.callBulk('metrics', 'publish', {
      'worker': worker,
      'snapshot': snapshot(1),
    }).ignore();
    WorkerReports(
      remote,
      worker: worker,
    ).publish('pulse', {'requests': 1}).ignore();
    exits.sendPort.send(null);
    await exits.first;
    coordinator.forgetWorker(worker);
  }

  for (final (state, lag) in [
    (CoordinatorState.healthy, Duration.zero),
    (CoordinatorState.lagging, const Duration(milliseconds: 10)),
    (CoordinatorState.saturated, const Duration(seconds: 1)),
  ]) {
    test('the last report of a worker that exited does not bring it back '
        '(coordinator ${state.name})', () async {
      for (var i = 0; i < 3; i++) {
        coordinator.observeLag(lag);
      }
      expect(coordinator.state, state);
      await reportAndExit();
      // The next worker of that name has not reported yet.
      await pumpEventQueue();
      expect(await metrics(), isEmpty);
      expect(await reports(), isEmpty);
    });
  }

  test('a user who joined a channel on a worker that exited is not left in it '
      '(coordinator saturated)', () async {
    coordinator.observeLag(const Duration(seconds: 1));
    final remote = RemoteCoordinatorChannel(
      coordinator.listen(),
      worker: worker,
    );
    addTearDown(remote.close);
    remote.call('channels', 'join', {
      'channel': 'presence-room',
      'socket': '1.1',
      'user_id': 'ana',
      'worker': worker,
    }).ignore();
    exits.sendPort.send(null);
    await exits.first;
    coordinator.forgetWorker(worker);
    await pumpEventQueue();
    expect(
      await coordinator.handle('channels', 'users', {
        'channel': 'presence-room',
      }),
      isEmpty,
    );
  });

  test('calls of the other workers that were put off are still served, in '
      'order', () async {
    for (var i = 0; i < 3; i++) {
      coordinator.observeLag(const Duration(milliseconds: 10));
    }
    final other = RemoteCoordinatorChannel(
      coordinator.listen(),
      worker: 'daravel-worker-0',
    );
    addTearDown(other.close);
    for (final requests in [1, 2]) {
      other.callBulk('metrics', 'publish', {
        'worker': 'daravel-worker-0',
        'snapshot': snapshot(requests),
      }).ignore();
    }
    await reportAndExit();
    await pumpEventQueue();
    expect(await metrics(), snapshot(2));
  });
}
