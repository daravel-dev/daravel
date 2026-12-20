import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The endpoint `dartisan doctor --live` reads (#448): off unless
/// DOCTOR_LIVE_TOKEN is set, and then only for a request straight from
/// this machine with the token.
void main() {
  const token = 'a-live-doctor-token-of-forty-characters!';
  const path = LiveDoctorConfig.path;

  group('the endpoint', () {
    late Application app;

    Future<void> boot(
      Map<String, String> env, {
      List<HealthCheck> checks = const [],
    }) async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
          .withLogLevel(LogLevel.error)
          .withHealthChecks(checks)
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router.get('/boom', (_) => throw StateError('kaboom'));
            },
          )
          .create();
      await app.boot();
    }

    tearDown(() => app.shutdown());

    Future<Response> ask({
      Map<String, String> headers = const {'authorization': 'Bearer $token'},
      String ip = '127.0.0.1',
      String query = '',
      String method = 'GET',
    }) => app.handle(
      Request.fake(
        method: method,
        path: '$path$query',
        headers: headers,
        ip: ip,
      ),
    );

    /// What a request answers that sees nothing there: status, body and
    /// header names (values such as a request id differ every time).
    Future<(int, String, String)> seen(Response response) async => (
      response.status,
      await response.bodyText(),
      (response.headers.names.map((name) => name.toLowerCase()).toList()
            ..sort())
          .join(','),
    );

    test('another method, or one from elsewhere, gets what a path nothing '
        'serves gets: no 405, no Allow', () async {
      // The answers of an application without the endpoint.
      await boot({});
      final unknown = <String, (int, String, String)>{};
      for (final method in ['GET', 'POST', 'PUT', 'DELETE', 'OPTIONS']) {
        unknown[method] = await seen(
          await ask(method: method, ip: '203.0.113.9'),
        );
      }
      await app.shutdown();
      await boot({'DOCTOR_LIVE_TOKEN': token});
      for (final MapEntry(key: method, value: expected) in unknown.entries) {
        for (final ip in ['203.0.113.9', '127.0.0.1']) {
          if (ip == '127.0.0.1' && method == 'GET') {
            continue; // answered
          }
          final response = await ask(method: method, ip: ip);
          expect(response.headers['allow'], isNull, reason: '$method $ip');
          expect(await seen(response), expected, reason: '$method $ip');
        }
      }
      expect(expected404(unknown['GET']!), isTrue);
    });

    test('?queues= sizes 20 queues at most', () async {
      await boot({'DOCTOR_LIVE_TOKEN': token});
      final names = [for (var i = 0; i < 50; i++) 'q$i'].join(',');
      final body = jsonDecode(
        await (await ask(query: '?queues=$names')).bodyText(),
      ) as Map;
      final sizes = (body['queues'] as Map)['sizes'] as Map;
      expect(sizes.keys, hasLength(21), reason: 'default and 20 named');
      expect(sizes.keys, isNot(contains('q20')));
    });

    test('is not there without DOCTOR_LIVE_TOKEN', () async {
      await boot({});
      expect((await ask()).status, 404);
      expect(app.config.get<bool>('doctor_live.enabled'), isFalse);
    });

    test('a token shorter than 32 characters stops the boot', () async {
      expect(
        () => boot({'DOCTOR_LIVE_TOKEN': 'short'}),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('DOCTOR_LIVE_TOKEN must be at least 32 characters'),
          ),
        ),
      );
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .create();
    });

    test('answers this machine with the token: the process, its isolates, '
        'the pool, the queues, the readiness and the recent errors', () async {
      await boot({'DOCTOR_LIVE_TOKEN': token, 'QUEUE_CONNECTION': 'sync'});
      expect((await app.handle(Request.fake(path: '/boom'))).status, 500);
      final response = await ask(query: '?queues=emails,%20reports');
      expect(response.status, 200);
      expect(response.headers['cache-control'], 'no-store');
      final body =
          jsonDecode(await response.bodyText()) as Map<String, Object?>;
      expect(body['doctor'], 1);
      expect(body['environment'], 'testing');
      final process = body['process']! as Map<String, Object?>;
      expect(process['pid'], pid);
      expect(process['rss_bytes'], greaterThan(0));
      final isolates = body['isolates']! as Map<String, Object?>;
      final workers = isolates['workers']! as Map<String, Object?>;
      final own = workers[body['answered_by']]! as Map<String, Object?>;
      expect(own['errors_total'], 1);
      final error = (own['errors']! as List<Object?>).single! as Map;
      expect(error['level'], 'error');
      expect(error['error'], 'StateError');
      expect(error['detail'], contains('kaboom'));
      final database = body['database']! as Map<String, Object?>;
      expect(database['connection'], 'sqlite');
      expect(database['select_ms'], isA<num>());
      expect(database, isNot(contains('error')));
      expect((body['queues']! as Map)['sizes'], {
        'default': 0,
        'emails': 0,
        'reports': 0,
      });
      expect((body['readiness']! as Map)['status'], 'ok');
      expect(body['metrics_enabled'], isFalse);
      expect(body['metrics'], isA<String>());
    });

    test('a failing readiness check is reported, the DSN its error quotes '
        'redacted', () async {
      await boot(
        {'DOCTOR_LIVE_TOKEN': token},
        checks: [const _Failing('postgres://app:hunter2@db.internal/app')],
      );
      final response = await ask();
      final body = jsonDecode(await response.bodyText()) as Map;
      final readiness = body['readiness'] as Map;
      expect(readiness['status'], 'failing');
      final check = (readiness['checks'] as Map)['upstream'] as Map;
      expect(check['ok'], isFalse);
      expect(check['error'], contains('db.internal'));
      expect(check['error'], isNot(contains('hunter2')));
    });

    test('a wrong or missing token gets a 401 from this machine', () async {
      await boot({'DOCTOR_LIVE_TOKEN': token});
      expect((await ask(headers: const {})).status, 401);
      expect(
        (await ask(headers: const {'authorization': 'Bearer nope'})).status,
        401,
      );
      expect(
        (await ask(headers: const {'authorization': token})).status,
        401,
        reason: 'not as a bearer token',
      );
    });

    test('from another address, through a proxy or for another host it is '
        'not there, token or not', () async {
      await boot({'DOCTOR_LIVE_TOKEN': token});
      const bearer = {'authorization': 'Bearer $token'};
      expect((await ask(ip: '10.0.0.5')).status, 404);
      expect((await ask(ip: '203.0.113.9')).status, 404);
      for (final header in [
        'x-forwarded-for',
        'X-Forwarded-Host',
        'x-forwarded-proto',
        'forwarded',
        'x-real-ip',
        'cf-connecting-ip',
        'true-client-ip',
      ]) {
        expect(
          (await ask(headers: {...bearer, header: '127.0.0.1'})).status,
          404,
          reason: header,
        );
      }
      expect(
        (await ask(headers: {...bearer, 'host': 'app.example.com'})).status,
        404,
      );
      for (final host in ['localhost:8000', '127.0.0.1', '[::1]:8000']) {
        expect(
          (await ask(headers: {...bearer, 'host': host})).status,
          200,
          reason: host,
        );
      }
    });
  });

  group('liveDoctorAccess', () {
    LiveDoctorAccess access(String ip, [Map<String, String>? headers]) =>
        liveDoctorAccess(
          Request.fake(
            path: LiveDoctorConfig.path,
            ip: ip,
            headers: {'authorization': 'Bearer $token', ...?headers},
          ),
          token,
        );

    test('reads the socket address, IPv6 and IPv4 on IPv6 included', () {
      expect(access('127.0.0.1'), LiveDoctorAccess.granted);
      expect(access('127.0.0.2'), LiveDoctorAccess.granted);
      expect(access('::1'), LiveDoctorAccess.granted);
      expect(access('::ffff:127.0.0.1'), LiveDoctorAccess.granted);
      expect(access('::ffff:10.0.0.1'), LiveDoctorAccess.hidden);
      expect(access('fe80::1'), LiveDoctorAccess.hidden);
      expect(access(''), LiveDoctorAccess.hidden);
      expect(access('not an address'), LiveDoctorAccess.hidden);
    });
  });

  test('RecentErrors keeps the last records at error and above, one line '
      'each, a DSN redacted', () {
    final errors = RecentErrors(capacity: 2);
    final logger = Logger(handlers: [errors]);
    logger.warning('not kept');
    logger.error(
      'first',
      error: StateError('postgres://app:hunter2@db.internal/app\nsecond line'),
    );
    logger.critical('second\nmore');
    logger.error('third');
    expect(errors.total, 3);
    expect(errors.records.map((r) => r['message']), ['second', 'third']);
    final redacted = RecentErrors();
    Logger(handlers: [redacted]).error(
      'failed',
      error: StateError('postgres://app:hunter2@db.internal/app\nsecond line'),
    );
    final detail = redacted.records.single['detail']! as String;
    expect(detail, isNot(contains('hunter2')));
    expect(detail, isNot(contains('second line')));
  });

  test('EventLoopLag sees a handler that holds the event loop', () async {
    final lag = EventLoopLag(tick: const Duration(milliseconds: 20));
    addTearDown(lag.stop);
    lag.start();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    final clock = Stopwatch()..start();
    while (clock.elapsedMilliseconds < 200) {
      // Computing, as a handler that blocks would.
    }
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(lag.peak.inMilliseconds, greaterThanOrEqualTo(150));
    expect(lag.last.inMilliseconds, lessThan(150), reason: 'recovered');
  });

  test('each isolate publishes its report and any of them collects all '
      'of them', () async {
    final coordinator = Coordinator()..register(WorkerReportService());
    addTearDown(coordinator.close);
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    final one = LiveDoctor(
      channel: channel,
      name: 'daravel-worker-0',
      every: const Duration(milliseconds: 20),
    );
    final two = LiveDoctor(channel: channel, name: 'daravel-worker-1');
    addTearDown(one.stop);
    addTearDown(two.stop);
    one.errors.handle(
      LogRecord(
        time: DateTime.now(),
        level: LogLevel.error,
        message: 'in worker 0',
        channel: 'default',
      ),
    );
    one.start();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final all = await two.reports();
    expect(all.keys, unorderedEquals(['daravel-worker-0', 'daravel-worker-1']));
    expect((all['daravel-worker-0']! as Map)['errors_total'], 1);
    expect((all['daravel-worker-1']! as Map)['measuring'], isFalse);
  });
}

final class _Failing implements HealthCheck {
  const _Failing(this.dsn);

  final String dsn;

  @override
  String get name => 'upstream';

  @override
  Future<HealthResult> check() async => throw StateError('cannot reach $dsn');
}

bool expected404((int, String, String) answer) => answer.$1 == 404;
