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
      CoordinatorChannel? coordinator,
      DatabaseDriverFactory? sqlite,
    }) async {
      var builder = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
          .withLogLevel(LogLevel.error)
          .withHealthChecks(checks);
      if (sqlite != null) {
        builder = builder.withDatabaseDriver('sqlite', sqlite);
      }
      app = builder
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router.get('/boom', (_) => throw StateError('kaboom'));
            },
          )
          .create();
      if (coordinator != null) {
        app.coordinator = coordinator;
      }
      await app.boot();
    }

    tearDown(() => app.shutdown());

    Future<Response> ask({
      Map<String, String> headers = const {'authorization': 'Bearer $token'},
      String ip = '127.0.0.1',
      String query = '',
      String method = 'GET',
      String? host = 'localhost:8000',
    }) => app.handle(
      Request.fake(
        method: method,
        path: '$path$query',
        headers: {'host': ?host, ...headers},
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
      expect(isolates['expected'], 1);
      expect(isolates['collected'], isTrue);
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
      // One isolate: its numbers are the process's.
      expect(body['metrics_scope'], 'process');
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

    test('a coordinator that does not answer makes an answer that says it '
        'is not complete', () async {
      await boot({'DOCTOR_LIVE_TOKEN': token}, coordinator: _SilentChannel());
      final response = await ask();
      expect(response.status, 200);
      final body = jsonDecode(await response.bodyText()) as Map;
      final isolates = body['isolates'] as Map;
      expect(isolates['collected'], isFalse);
      expect((isolates['workers'] as Map).keys, [body['answered_by']]);
    });

    for (final separator in ['', ':']) {
      test(
        'readiness masks a password-only Redis DSN (redis://$separator…@)',
        () async {
          await boot(
            {'DOCTOR_LIVE_TOKEN': token},
            checks: [
              _Failing('redis://${separator}s3cret@cache.internal:6379/0'),
            ],
          );
          final body = jsonDecode(await (await ask()).bodyText()) as Map;
          final check =
              ((body['readiness'] as Map)['checks'] as Map)['upstream'] as Map;
          expect(
            check['error'],
            contains('redis://$separator***@cache.internal:6379/0'),
          );
          expect(check['error'], isNot(contains('s3cret')));
        },
      );
    }

    test('readiness, pool and queue errors are one line of 300 characters '
        'at most, redacted before the cut', () async {
      // `Bad state: cannot reach ` and 255 characters leave the password
      // across the cut at 300, and a second line after it.
      final long =
          '${'x' * 255} redis://app:${'p' * 40}@cache.internal:6379\n'
          'second line';
      void expectCut(Object? error, String where) {
        expect(error, isA<String>(), reason: where);
        final text = error! as String;
        expect(text, isNot(contains('\n')), reason: where);
        expect(text, isNot(contains('second line')), reason: where);
        expect(text, contains('redis://app:***@'), reason: where);
        expect(text, isNot(contains('pppp')), reason: where);
        expect(text, endsWith('…'), reason: where);
        expect(text.length, 300, reason: where);
      }

      await boot(
        {'DOCTOR_LIVE_TOKEN': token},
        checks: [_Failing(long)],
        sqlite: (_, _) => throw StateError('cannot reach $long'),
      );
      final queues = app.container.make<QueueManager>();
      queues.extend(
        app.config.section<QueueConfig>().defaultConnection,
        () => _BrokenQueue('cannot reach $long'),
      );
      var body = jsonDecode(await (await ask()).bodyText()) as Map;
      final readiness = (body['readiness'] as Map)['checks'] as Map;
      expectCut((readiness['upstream'] as Map)['error'], 'readiness');
      expectCut((body['database'] as Map)['error'], 'pool');
      final sizes = (body['queues'] as Map)['sizes'] as Map;
      expectCut((sizes['default'] as Map)['error'], 'queue size');
      await app.shutdown();

      // A queue connection that cannot be made at all.
      await boot({'DOCTOR_LIVE_TOKEN': token});
      app.container.make<QueueManager>().extend(
        app.config.section<QueueConfig>().defaultConnection,
        () => throw StateError('cannot reach $long'),
      );
      body = jsonDecode(await (await ask()).bodyText()) as Map;
      expectCut((body['queues'] as Map)['error'], 'queue connection');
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
      // No Host, or an empty one: not this machine's either.
      expect((await ask(host: null)).status, 404);
      expect((await ask(host: '')).status, 404);
      expect((await ask(host: '  ')).status, 404);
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
            headers: {
              'host': '127.0.0.1:8000',
              'authorization': 'Bearer $token',
              ...?headers,
            },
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
    // A line cut at 300 characters inside a DSN's password: redacted
    // first, so not even the start of the password shows.
    final long = RecentErrors();
    // `Bad state: ` (11), the prefix, a space and `redis://app:` (12)
    // leave 6 characters of the password before the cut.
    final prefix = 'x' * 270;
    final password = 'p' * 40;
    Logger(handlers: [long]).error(
      'failed',
      error: StateError('$prefix redis://app:$password@cache.internal:6379'),
    );
    final cut = long.records.single['detail']! as String;
    expect(cut, isNot(contains('pppp')));
    expect(cut, contains('redis://app:***@'));
    expect(cut.length, 300);
    // A password alone in the user info is masked too.
    final alone = RecentErrors();
    Logger(handlers: [alone]).error(
      'failed',
      error: StateError('cannot reach redis://:s3cret@cache.internal:6379'),
    );
    expect(alone.records.single['detail'], isNot(contains('s3cret')));
  });

  String recentMessage(String message) {
    final errors = RecentErrors();
    Logger(handlers: [errors]).error(message);
    return errors.records.single['message']! as String;
  }

  test('a password-only Redis DSN across the cut is masked first', () {
    final prefix = '${'x' * 280} redis://';
    final line = recentMessage('$prefix${'p' * 40}@cache:6379');
    expect(line, isNot(contains('pppp')));
    expect(line, startsWith('$prefix***@cache'));
    expect(line.length, 300);
  });

  test('a query token across the cut is masked before truncation', () {
    final prefix = '${'x' * 270} https://h/?token=';
    final line = recentMessage('$prefix${'q' * 40}&page=2');
    expect(line, isNot(contains('qqqq')));
    expect(line, '$prefix***&page=2');
  });

  test('LF, CRLF and CR end a diagnosis line', () {
    for (final end in ['\n', '\r\n', '\r']) {
      expect(recentMessage('failure${end}private'), 'failure');
    }
  });

  test('the 300-character limit includes the ellipsis', () {
    expect(recentMessage('x' * 300), 'x' * 300);
    expect(recentMessage('x' * 301), '${'x' * 299}…');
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

  test('a coordinator that does not answer leaves only this isolate, and '
      'says so', () async {
    final doctor = LiveDoctor(channel: _SilentChannel(), name: 'w0');
    final reports = await doctor.reports();
    expect(reports.collected, isFalse);
    expect(reports.workers.keys, ['w0']);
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
    final (:workers, :collected) = await two.reports();
    expect(collected, isTrue);
    final all = workers;
    expect(all.keys, unorderedEquals(['daravel-worker-0', 'daravel-worker-1']));
    expect((all['daravel-worker-0']! as Map)['errors_total'], 1);
    expect((all['daravel-worker-1']! as Map)['measuring'], isFalse);
  });
}

/// A coordinator channel in another isolate that never answers.
final class _SilentChannel implements CoordinatorChannel {
  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String operation,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 5),
  }) => Future<Object?>.error(StateError('the coordinator is gone'));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Failing implements HealthCheck {
  const _Failing(this.dsn);

  final String dsn;

  @override
  String get name => 'upstream';

  @override
  Future<HealthResult> check() async => throw StateError('cannot reach $dsn');
}

/// A queue whose size cannot be read.
final class _BrokenQueue implements QueueDriver {
  _BrokenQueue(this.message);

  final String message;

  @override
  String get name => 'broken';

  @override
  Future<int> size(String queue) async => throw StateError(message);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

bool expected404((int, String, String) answer) => answer.$1 == 404;
