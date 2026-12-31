import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:daravel_pulse/src/worker_share.dart';
import 'package:test/test.dart';

/// Without a storage: what the workers of one server send each other over
/// the coordinator, how much of it, and that nothing is lost or counted
/// twice on the way.
void main() {
  final noon = DateTime.utc(2026, 12, 29, 12, 5);
  late Directory dir;
  late Coordinator coordinator;
  late _Wire wire;
  final apps = <Application>[];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_pulse_share_');
    coordinator = createStandardCoordinator();
    wire = _Wire(coordinator);
    Clock.fake(noon);
  });
  tearDown(() async {
    Clock.restore();
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    Container.setRoot(null);
    coordinator.close();
    dir.deleteSync(recursive: true);
  });

  /// A worker of the server, with its own recorder.
  Future<Application> worker() async {
    final app =
        Application.configure(basePath: dir.path)
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'LOG_LEVEL': 'emergency',
              'PULSE_PUBLISH_SECONDS': '1',
            })
            .withPulse()
            .create()
          ..coordinator = wire;
    apps.add(app);
    await app.boot();
    return app;
  }

  void fill(PulseRecorder recorder, {int tens = 144, int groups = 10}) {
    for (var ten = tens - 1; ten >= 0; ten--) {
      Clock.fake(noon.subtract(Duration(minutes: 10 * ten)));
      for (var i = 0; i < groups; i++) {
        recorder
          ..recordQuery('select $i ${'x' * 500}', 'pgsql', Duration(seconds: 2))
          ..recordRequest(
            method: 'GET',
            route: '/orders/$i',
            status: 200,
            duration: const Duration(seconds: 1),
            slow: true,
          );
      }
    }
  }

  test('a worker sends the ten minutes it recorded in, not its whole '
      'day', () async {
    final app = await worker();
    final recorder = app.container.make<PulseRecorder>();
    fill(recorder);
    await Pulse.reports(app.container);
    final whole = jsonEncode(recorder.report()).length;
    wire.sent = 0;

    recorder.recordPoolWait('pgsql', const Duration(milliseconds: 5));
    await Pulse.reports(app.container);
    expect(wire.sent, greaterThan(0));
    // One ten minutes of 144, and the numbers of the worker itself.
    expect(wire.sent, lessThan(whole ~/ 100), reason: 'whole: $whole');
  });

  test('so does the timer after a recording; what could not be sent is sent '
      'again without another one', () async {
    final app = await worker();
    final recorder = app.container.make<PulseRecorder>();
    wire.failing = true;
    recorder.recordPoolWait('pgsql', const Duration(milliseconds: 5));
    await _until(() => wire.refused > 0);
    wire.failing = false;
    await _until(() => wire.sent > 0);
    expect(wire.sent, lessThan(2000));
  });

  group('what the others read', () {
    late PulseWorkerShare share;
    setUp(() => share = PulseWorkerShare(wire, Pulse.topic));

    /// What was recorded, without the memory of this process. A part that
    /// was sent whole may begin some minutes before the day, which the page
    /// passes over.
    Map<String, Object?> data(Map<String, Object?> report) {
      final day = Clock.now().subtract(PulseRecorder.retention);
      return {
        'requests_total': report['requests_total'],
        'minutes': [
          for (final row in report['minutes']! as List<Object?>)
            if ((row! as List<Object?>).first! as int >=
                day.millisecondsSinceEpoch ~/ 60000)
              row,
        ],
        'buckets': report['buckets'],
      };
    }

    Future<Map<String, Object?>?> read(PulseRecorder recorder) async =>
        switch ((await share.collect(
          PulseRecorder.retention,
        ))[recorder.worker]) {
          final report? => data(report),
          null => null,
        };

    test('is the whole report, however often parts of it were sent', () async {
      final one = PulseRecorder(worker: 'w0');
      final two = PulseRecorder(worker: 'w1');
      fill(one, groups: 2);
      fill(two, tens: 3);
      for (var minute = 0; minute < 25; minute++) {
        Clock.fake(noon.add(Duration(minutes: minute)));
        for (final recorder in [one, two]) {
          recorder.recordQuery('select $minute', 'pgsql', Duration(seconds: 1));
          expect(await share.publish(recorder), isTrue);
          expect(await share.publish(recorder), isTrue);
        }
      }
      expect(await read(one), data(one.report()));
      expect(await read(two), data(two.report()));
    });

    test('has what did not arrive at first', () async {
      final recorder = PulseRecorder(worker: 'w0');
      fill(recorder, tens: 3);
      wire.failing = true;
      expect(await share.publish(recorder), isFalse);
      wire.failing = false;
      expect(await share.publish(recorder), isTrue);
      expect(await read(recorder), data(recorder.report()));
      expect(recorder.pendingChanges, 0);
    });

    test('has nothing of an isolate that had the name before', () async {
      final before = PulseRecorder(worker: 'w0');
      fill(before, tens: 5);
      await share.publish(before);
      coordinator.forgetWorker('w0');
      expect(await read(before), isNull);
      // Nor when some of it arrives late, after the supervisor's word.
      final after = PulseRecorder(worker: 'w0')
        ..recordQuery('select 1', 'pgsql', const Duration(seconds: 1));
      await share.publish(after);
      fill(before, tens: 5);
      final (own: _, :parts) = before.takeParts();
      for (final part in parts.take(4)) {
        final start = part['at']! as int;
        await WorkerReports(wire, worker: 'w0').publish(
          'pulse:${start ~/ PulseRecorder.bucket.inMilliseconds % 146}',
          {'instance': before.instance, ...part},
        );
      }
      expect(await read(after), data(after.report()));
    });

    test('has nothing older than a day once the topics are used '
        'again', () async {
      final idle = PulseRecorder(worker: 'w0');
      final busy = PulseRecorder(worker: 'w1');
      for (final recorder in [idle, busy]) {
        fill(recorder, tens: 2, groups: 2);
        await share.publish(recorder);
      }
      for (var ten = 1; ten <= 150; ten++) {
        Clock.fake(noon.add(Duration(minutes: 10 * ten)));
        busy.recordQuery('select 1', 'pgsql', const Duration(seconds: 1));
        await share.publish(busy);
      }
      expect(await read(busy), data(busy.report()));
      expect((await read(idle))!['buckets'], isEmpty);
      expect((await read(idle))!['minutes'], isEmpty);
      final topics =
          ((coordinator.stats()['services']! as Map)['worker_reports']! as Map)
              .length;
      expect(topics, lessThanOrEqualTo(147), reason: 'the ring and one');
    });

    test('is asked for once when no isolate sent any', () async {
      expect(await share.collect(PulseRecorder.retention), isEmpty);
      expect(wire.asked, 1);
    });

    test('of an hour is asked for by the ten minutes it touches', () async {
      final recorder = PulseRecorder(worker: 'w0');
      fill(recorder, tens: 30, groups: 1);
      await share.publish(recorder);
      wire.asked = 0;
      const hour = Duration(hours: 1);
      final report = (await share.collect(hour))['w0']!;
      expect(wire.asked, 8, reason: '11:00 to 12:00, and the numbers');
      Map<String, Object?> page(Map<String, Object?> of) =>
          PulseSnapshot.build([data(of)], window: hour, now: Clock.now());
      expect(page(report), page(recorder.report()));
    });
  });
}

/// Real time: the timer is not the application's clock.
Future<void> _until(bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done()) {
    if (watch.elapsed > const Duration(seconds: 15)) {
      fail('not within 15 seconds');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// The coordinator as a worker isolate reaches it, with what crosses it.
final class _Wire implements CoordinatorChannel {
  _Wire(this.coordinator);

  final Coordinator coordinator;

  /// The size of what the workers published.
  int sent = 0;
  int refused = 0;
  bool failing = false;

  /// How often the reports of a topic were asked for.
  int asked = 0;

  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    if (service == WorkerReportService.serviceName && op == 'publish') {
      if (failing) {
        refused++;
        throw CoordinatorOverloaded(service);
      }
      sent += '${args['report']}'.length;
    }
    if (service == WorkerReportService.serviceName && op == 'collect') {
      asked++;
    }
    return coordinator.handle(service, op, args);
  }
}
