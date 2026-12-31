import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/processors.dart';
import 'package:daravel/src/server/memory_watch.dart';
import 'package:test/test.dart';

import 'support/memory_probe.dart';

/// When the watch warns, fails readiness and restarts, reading by reading:
/// the test holds its timer.
void main() {
  late FakeMemory memory;
  late MemoryHandler log;
  late List<bool> ready;
  late int restarts;
  late Future<void> Function() onRestart;
  void Function()? tick;
  String? cannot;

  setUp(() {
    memory = FakeMemory()..install();
    addTearDown(() => MemoryProbe.current = const MemoryProbe());
    log = MemoryHandler();
    ready = [];
    restarts = 0;
    onRestart = () async {};
    tick = null;
    cannot = null;
  });

  MemoryWatch watch({
    int? warn = 80,
    int? restart = 90,
    bool failReadiness = false,
    bool offersReadiness = true,
    List<int> children = const [],
  }) {
    final watch = MemoryWatch(
      thresholds: MemoryThresholds(
        warnPercent: warn,
        restartPercent: restart,
        failReadiness: failReadiness,
      ),
      logger: Logger(handlers: [log]),
      restart: () {
        restarts++;
        return onRestart();
      },
      setReady: offersReadiness ? ready.add : null,
      cannotRestart: () => cannot,
      children: () => children,
    );
    runZoned(
      watch.start,
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, every, callback) {
          final timer = parent.createPeriodicTimer(
            zone,
            const Duration(days: 1),
            callback,
          );
          tick = () {
            if (timer.isActive) {
              callback(timer);
            }
          };
          return timer;
        },
      ),
    );
    addTearDown(watch.stop);
    return watch;
  }

  /// [count] readings of [percent].
  void read(int? percent, {int count = 1}) {
    memory.percent = percent;
    for (var i = 0; i < count; i++) {
      tick!();
    }
  }

  List<String> messages() => [
    for (final record in log.records) '${record.level.name} ${record.message}',
  ];

  group('it reads nothing', () {
    test('before a server has had time for its first answers', () {
      watch();
      expect(memory.reads, 0);
      read(95, count: 5);
      expect(memory.reads, 5);
    });

    test('more than once without a limit', () {
      watch();
      read(null, count: 3);
      expect(memory.reads, 1);
      // Not begun again by a limit that comes later.
      read(95, count: 20);
      expect(memory.reads, 1);
      expect(restarts, 0);
    });

    test('with both thresholds off', () {
      watch(warn: null, restart: null);
      expect(tick, isNull);
      expect(memory.reads, 0);
    });

    test('after it was stopped', () {
      final stopped = watch()..stop();
      read(95, count: 20);
      expect(restarts, 0);
      stopped.stop();
    });
  });

  group('the warning', () {
    test('comes once, after five readings, and names the numbers', () {
      watch(restart: null);
      read(82, count: 4);
      expect(messages(), isEmpty);
      read(82, count: 30);
      expect(messages(), [
        allOf(
          startsWith(
            'warning Memory: 82% of the 100 MiB limit in use (82 MiB without '
            "the page cache, 82 MiB of it the server's).",
          ),
          contains('SERVER_MEMORY_RESTART_PERCENT'),
        ),
      ]);
      expect(restarts, 0);
      expect(ready, isEmpty);
    });

    test('not for peaks, however many', () {
      watch();
      for (var i = 0; i < 20; i++) {
        read(99, count: 4);
        read(50);
      }
      expect(messages(), isEmpty);
      expect(restarts, 0);
    });

    test('alone never asks for a collection, which stops the isolates', () {
      watch(restart: null);
      read(99, count: 30);
      expect(memory.collections, 0);
    });

    test('comes again only once the memory was well below', () {
      watch(restart: null);
      read(80, count: 5);
      read(78, count: 10);
      read(81, count: 10);
      expect(messages(), hasLength(1));
      read(74);
      expect(messages().last, 'info Memory: back under 75%.');
      read(81, count: 5);
      expect(messages(), hasLength(3));
    });

    test('off: the restart still says why', () async {
      watch(warn: null);
      read(95, count: 5);
      expect(messages(), [
        startsWith('warning Memory: 95% of the 100 MiB limit in use'),
      ]);
      expect(messages().single, contains('draining for a restart'));
      expect(restarts, 1);
    });

    test('is not in the way of a limit that can no longer be read', () {
      watch();
      read(95, count: 4);
      read(null);
      read(95, count: 4);
      expect(restarts, 0);
    });
  });

  group('the restart', () {
    test('comes after five readings over its threshold, with a collection '
        'on the way', () {
      watch();
      read(85, count: 50);
      expect(restarts, 0);
      read(91, count: 4);
      expect(restarts, 0);
      expect(memory.collections, 1);
      read(91);
      expect(restarts, 1);
      expect(ready, isEmpty, reason: 'readiness was not asked for');
    });

    test('not for garbage: what the collection frees is no reason', () {
      watch();
      memory.onCollect = () => memory.percent = 30;
      read(95, count: 3);
      expect(memory.collections, 1);
      for (var i = 0; i < 10; i++) {
        tick!();
      }
      expect(restarts, 0);
      // At most one a minute, for a memory that goes up and down.
      read(95, count: 3);
      read(30);
      expect(memory.collections, 1);
    });

    test('nothing is read while it runs, and it needs five readings '
        'again', () async {
      final running = Completer<void>();
      onRestart = () => running.future;
      watch();
      read(95, count: 5);
      final reads = memory.reads;
      read(95, count: 20);
      expect((memory.reads, restarts), (reads, 1));
      running.complete();
      await pumpEventQueue();
      read(95, count: 4);
      expect(restarts, 1);
      read(95);
      expect(restarts, 2);
    });

    test('that fails is logged, and tried again', () async {
      onRestart = () => throw StateError('no');
      watch();
      read(95, count: 5);
      await pumpEventQueue();
      expect(messages().last, 'error The restart for memory failed');
      read(95, count: 5);
      expect(restarts, 2);
    });

    test('does not come to a server that has just started: it would restart '
        'for ever', () {
      memory = FakeMemory(minUptime: const Duration(minutes: 5))..install();
      watch(failReadiness: true);
      read(95, count: 40);
      expect(restarts, 0);
      expect(ready, isEmpty);
      expect(messages(), hasLength(2));
      expect(
        messages().last,
        contains(
          'no restart: the server started less than 5 minutes ago, so the '
          'limit looks too small for it',
        ),
      );
    });

    test('does not come when others hold the memory', () {
      memory.held = {pid: 40};
      watch(failReadiness: true);
      read(95, count: 40);
      expect(restarts, 0);
      expect(ready, isEmpty);
      expect(
        messages().last,
        contains('no restart: the server itself holds less than half of it'),
      );
    });

    test('counts what the processes of the server hold', () {
      memory.held = {pid: 5, 7001: 30, 7002: 30};
      watch(children: [7001, 7002]);
      read(95, count: 5);
      expect(restarts, 1);
    });

    test('waits for what its owner says is in the way, told once', () {
      cannot = 'a swap is running';
      watch();
      read(95, count: 20);
      expect(restarts, 0);
      expect(
        messages().where((m) => m.contains('no restart: a swap is running')),
        hasLength(1),
      );
      expect(memory.collections, 0, reason: 'nothing could follow it');
      cannot = null;
      read(95, count: 4);
      expect((restarts, memory.collections), (0, 1));
      read(95);
      expect(restarts, 1);
    });
  });

  test('what its owner says is in the way comes before what the server '
      'holds, which changes while a process comes and goes', () {
    cannot = 'process 1 does not listen';
    watch(children: [7001]);
    for (var i = 0; i < 3; i++) {
      memory.held = {pid: 40, 7001: 50};
      read(95, count: 5);
      memory.held = {pid: 40};
      read(95, count: 5);
    }
    expect(messages().where((m) => m.contains('no restart')), [
      contains('no restart: process 1 does not listen'),
    ]);
    // Once that is out of the way, the memory held counts.
    cannot = null;
    read(95);
    expect(messages().last, contains('holds less than half of it'));
    expect(restarts, 0);
  });

  group('readiness, when asked for', () {
    test('fails with the warning and passes again when the memory is '
        'down', () {
      watch(failReadiness: true);
      read(85, count: 4);
      expect(ready, isEmpty);
      expect(memory.collections, 1);
      read(85, count: 3);
      expect(ready, [false]);
      read(60);
      expect(ready, [false, true]);
      expect(restarts, 0);
    });

    test('is left alone, without a collection, where it is not offered', () {
      watch(failReadiness: true, offersReadiness: false);
      read(85, count: 40);
      expect((memory.collections, restarts), (0, 0));
    });

    test('that goes on failing ends in the restart, also below its '
        'threshold: without requests the memory stays where it is', () {
      watch(failReadiness: true);
      read(85, count: 15);
      expect(restarts, 0);
      read(85);
      expect(restarts, 1);
    });
  });

  test('collectGarbage() collects old garbage at once, however busy the '
      'isolate is, and leaves the VM collecting', () async {
    int held() => readHeldMemory(pid);
    for (var round = 0; round < 3; round++) {
      // Large enough to skip new space, whose collections are frequent.
      final garbage = WeakReference(List<int>.filled(1 << 20, 1));
      for (var i = 0; i < 100; i++) {
        List<String>.generate(1000, (i) => '$i');
      }
      await Future<void>.delayed(Duration.zero);
      collectGarbage();
      await Future<void>.delayed(Duration.zero);
      expect(garbage.target, isNull);
    }
    // A hint that misleads the VM about its heap lets it grow instead: this
    // makes 800 MiB of garbage.
    final before = held();
    for (var i = 0; i < 100; i++) {
      List<int>.filled(1 << 20, i);
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(held() - before, lessThan(400 << 20));
  }, testOn: 'linux');
}
