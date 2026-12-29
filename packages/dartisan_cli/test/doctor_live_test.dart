import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/swap_report.dart' show SwapReport;
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/live_report.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';
import 'fixtures/doctor_tls.dart';

/// `dartisan doctor --live` (#448): the checks read from a server's
/// `/_daravel/doctor`, and the command against a real server.
void main() {
  const token = 'a-live-doctor-token-of-forty-characters!';
  final now = DateTime.utc(2026, 12, 21, 12);

  Map<String, Object?> worker({
    double lagPeak = 2,
    int errors = 0,
    DateTime? at,
    List<Map<String, Object?>> records = const [],
  }) => {
    'lag_ms': 0.4,
    'lag_peak_ms': lagPeak,
    'measuring': true,
    'uptime_s': 600,
    'errors_total': errors,
    'errors': records,
    'reported_at': (at ?? now).toIso8601String(),
  };

  Map<String, Object?> answer({
    Map<String, Object?>? process,
    Map<String, Object?>? readiness,
    Map<String, Object?>? database,
    Map<String, Object?>? queues,
    Map<String, Object?>? workers,
    String metrics = '',
    bool draining = false,
  }) => {
    'doctor': 1,
    'answered_by': 'daravel-worker-0',
    'environment': 'production',
    'draining': draining,
    'process':
        process ??
        {'pid': 42, 'rss_bytes': 300 << 20, 'memory_limit_bytes': 1 << 30},
    'isolates': {
      'configured': '2',
      'workers':
          workers ??
          {'daravel-worker-0': worker(), 'daravel-worker-1': worker()},
    },
    'readiness':
        readiness ??
        {
          'status': 'ok',
          'checks': {
            'database': {'ok': true, 'ms': 1},
            'cache': {'ok': true, 'ms': 0},
          },
        },
    'database':
        database ??
        {
          'connection': 'pgsql',
          'driver': 'pgsql',
          'pool_size': 10,
          'select_ms': 0.8,
          'pool_wait_ms': 0.1,
        },
    'queues':
        queues ??
        {
          'connection': 'database',
          'sizes': {'default': 3},
        },
    'metrics_enabled': metrics.isNotEmpty,
    'metrics': metrics,
  };

  List<DoctorCheck> checks(Map<String, Object?> body) =>
      LiveReport(body, now: now).checks();

  List<String> titles(List<DoctorCheck> list, CheckStatus status) => [
    for (final check in list)
      if (check.status == status) check.title,
  ];

  group('LiveReport', () {
    test('a healthy server: only passing checks', () {
      final list = checks(answer());
      expect(titles(list, CheckStatus.warning), isEmpty);
      expect(titles(list, CheckStatus.error), isEmpty);
      expect(
        titles(list, CheckStatus.ok),
        containsAll([
          'Memory: 300 MB of a 1024 MB limit (pid 42, production, answered '
              'by daravel-worker-0)',
          'Readiness: database, cache pass',
          'Database [pgsql]: SELECT 1 in 0.8 ms, 0.1 ms waiting for a '
              'connection, pool of 10 per isolate',
          'Queues on [database]: default 3 waiting',
          'Isolates: 2 reporting (APP_ISOLATES=2)',
        ]),
      );
    });

    test('an answer without every isolate is incomplete, and says so', () {
      expect(LiveReport(answer(), now: now).complete, isTrue);
      final silent = answer(workers: {'daravel-worker-0': worker()});
      (silent['isolates']! as Map)['collected'] = false;
      expect(LiveReport(silent, now: now).complete, isFalse);
      expect(titles(checks(silent), CheckStatus.warning), [
        'Isolates: only daravel-worker-0 is in this answer',
      ]);
      final missing = answer();
      (missing['isolates']! as Map)
        ..['expected'] = 4
        ..['collected'] = true;
      expect(LiveReport(missing, now: now).complete, isFalse);
      expect(titles(checks(missing), CheckStatus.warning), [
        'Isolates: 2 of 4 reporting',
      ]);
      final all = answer();
      (all['isolates']! as Map)
        ..['expected'] = 2
        ..['collected'] = true;
      expect(LiveReport(all, now: now).complete, isTrue);
      expect(titles(checks(all), CheckStatus.warning), isEmpty);
    });

    test("metrics of the answering worker only are labelled so", () {
      final body = answer(metrics: 'http_requests_total 3\n')
        ..['metrics_scope'] = 'worker';
      expect(titles(checks(body), CheckStatus.warning), [
        "Metrics: daravel-worker-0's numbers only",
      ]);
      body['metrics_scope'] = 'process';
      expect(titles(checks(body), CheckStatus.warning), isEmpty);
    });

    test('a failing readiness check and a database that does not answer '
        'are errors', () {
      final list = checks(
        answer(
          readiness: {
            'status': 'failing',
            'checks': {
              'database': {'ok': false, 'error': 'connection refused'},
              'cache': {'ok': true},
            },
          },
          database: {'connection': 'pgsql', 'error': 'connection refused'},
        ),
      );
      expect(titles(list, CheckStatus.error), [
        'Readiness check [database] fails',
        'Database [pgsql]: SELECT 1 failed',
      ]);
    });

    test('a failing check that is not critical is a warning', () {
      final list = checks(
        answer(
          readiness: {
            'status': 'degraded',
            'checks': {
              'database': {'ok': true},
              'redis': {'ok': false, 'critical': false, 'error': 'refused'},
            },
          },
        ),
      );
      expect(titles(list, CheckStatus.error), isEmpty);
      expect(titles(list, CheckStatus.warning), [
        'Readiness check [redis] fails',
      ]);
    });

    test('memory near its limit, a pool wait, a backlog, a held event loop, '
        'a silent worker and logged errors are warnings', () {
      final list = checks(
        answer(
          draining: true,
          process: {
            'pid': 42,
            'rss_bytes': 900 << 20,
            'memory_limit_bytes': 1 << 30,
          },
          database: {
            'connection': 'pgsql',
            'pool_size': 5,
            'select_ms': 250.0,
            'pool_wait_ms': 240.0,
          },
          queues: {
            'connection': 'redis',
            'sizes': {
              'default': 4200,
              'emails': {'error': 'NOAUTH'},
            },
          },
          workers: {
            'daravel-worker-0': worker(lagPeak: 340),
            'daravel-worker-1': worker(
              at: now.subtract(const Duration(seconds: 95)),
            ),
            'daravel-worker-2': worker(
              errors: 7,
              records: [
                for (var i = 0; i < 5; i++)
                  {
                    'time': '2026-12-21T11:59:0${i}Z',
                    'message': 'Request failed $i',
                    'error': 'StateError',
                    'detail': 'Bad state: $i',
                  },
              ],
            ),
          },
        ),
      );
      expect(titles(list, CheckStatus.error), isEmpty);
      final warnings = [
        for (final check in list)
          if (check.status == CheckStatus.warning) check,
      ];
      expect(warnings.map((c) => c.title), [
        'The server is draining (pid 42, production, answered by '
            'daravel-worker-0)',
        'Memory: 900 MB of a 1024 MB limit (pid 42, production, answered '
            'by daravel-worker-0)',
        'Database [pgsql]: a query waited 240 ms for a pooled connection, '
            'pool of 5 per isolate',
        'Queue [default] on [redis]: 4200 jobs waiting',
        'Queue [emails] on [redis]: its size could not be read',
        'daravel-worker-0: its event loop was held up to 340 ms in the last '
            'minutes',
        'daravel-worker-1 has not reported for 95 s',
        'daravel-worker-2: 7 error(s) logged since it started',
      ]);
      final errors = warnings.last.detail!;
      expect(errors, contains('Request failed 4 (StateError: Bad state: 4)'));
      expect(errors, contains('Request failed 2'));
      expect(errors, isNot(contains('Request failed 1')), reason: 'last 3');
      expect(warnings[2].detail, contains('DB_POOL_SIZE'));
      expect(warnings[5].detail, contains('Concurrency.run'));
    });

    test('from /metrics: shed requests, dropped log lines and label sets, '
        'an uneven worker and the coordinator advice', () {
      const metrics = '''
# TYPE http_requests_shed_total counter
http_requests_shed_total{worker="daravel-worker-0"} 12
http_requests_shed_total{worker="daravel-worker-1"} 3
log_lines_dropped_total{output="stdout"} 40
metrics_series_dropped_total{metric="http_requests_total"} 9
metrics_series_dropped_total{metric="queue_jobs_total"} 0
http_requests_in_flight{worker="daravel-worker-0"} 30
http_requests_in_flight{worker="daravel-worker-1"} 2
http_requests_in_flight{worker="daravel-worker-2"} 3
coordinator_rejected_total 5
coordinator_in_flight 1
coordinator_max_queue 1024
''';
      final list = checks(answer(metrics: metrics));
      final warnings = titles(list, CheckStatus.warning);
      expect(
        warnings,
        containsAll([
          'Coordinator',
          '15 request(s) refused with 503 by load shedding',
          '40 log line(s) dropped',
          'Metrics: 9 label set(s) dropped ({metric="http_requests_total"})',
          'Uneven load: {worker="daravel-worker-0"} has 30 requests in '
              'flight, the median worker 3',
        ]),
      );
      expect(warnings, hasLength(5));
    });

    test('an even spread, or a busy worker with few requests, is not '
        'uneven', () {
      const even = '''
http_requests_in_flight{worker="a"} 9
http_requests_in_flight{worker="b"} 8
http_requests_in_flight{worker="c"} 10
''';
      const few = '''
http_requests_in_flight{worker="a"} 3
http_requests_in_flight{worker="b"} 0
http_requests_in_flight{worker="c"} 0
''';
      expect(
        titles(checks(answer(metrics: even)), CheckStatus.warning),
        isEmpty,
      );
      expect(
        titles(checks(answer(metrics: few)), CheckStatus.warning),
        isEmpty,
      );
    });
  });

  group('the command against a server', () {
    late Directory root;
    late Application server;
    late ServerEngine engine;

    setUp(() async {
      root = Directory.systemTemp.createTempSync('dartisan_doctor_live');
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: x\n');
      File(p.join(root.path, '.env')).writeAsStringSync('');
      server = Application.configure(basePath: root.path)
          .withEnv({
            'APP_ENV': 'production',
            'APP_KEY':
                'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
            'DB_DATABASE': ':memory:',
            'DOCTOR_LIVE_TOKEN': token,
          })
          .withLogLevel(LogLevel.critical)
          .withRouting(api: (_) {})
          .create();
      await server.boot();
      engine = ServerEngine(
        server,
        const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
        kernel: server.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await engine.start();
    });

    tearDown(() async {
      await engine.stop();
      await server.shutdown();
      await deleteTempDirectory(root);
    });

    /// `dartisan doctor [args]` in the project, with [env] as its
    /// environment: the exit code, stdout and stderr.
    Future<(int, String, String)> run(
      List<String> args, {
      Map<String, String> env = const {},
    }) async {
      final out = StringBuffer();
      final err = StringBuffer();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(
          DoctorCommand(
            () => Application.configure(basePath: root.path).withEnv({
              'APP_ENV': 'production',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'DB_DATABASE': ':memory:',
              ...env,
            }).create(),
          ),
        );
      final code = await IOOverrides.runZoned(
        () => runner.run(['doctor', ...args]),
        getCurrentDirectory: () => root,
        stdout: () => _Captured(out),
        stderr: () => _Captured(err),
      );
      return (code ?? 0, '$out', '$err');
    }

    test('finds the server on APP_PORT with DOCTOR_LIVE_TOKEN and prints '
        'its checks', () async {
      final (code, out, err) = await run(
        ['--live', '--queues=emails'],
        env: {'APP_PORT': '${engine.port}', 'DOCTOR_LIVE_TOKEN': token},
      );
      expect(err, isEmpty);
      expect(code, 0, reason: out);
      expect(out, contains('[ok]   Memory: '));
      expect(out, contains('[ok]   Database [sqlite]: SELECT 1 in '));
      expect(out, contains('[ok]   Queues on [sync]: default 0, emails 0'));
      expect(out, contains('[ok]   Isolates: 1 reporting (APP_ISOLATES=1)'));
      expect(out, contains('All checks passed.'));
    });

    test('finds a server that has swapped to the next port: as it tells, and '
        'with SERVER_SWAP when it could not', () async {
      Directory(p.join(root.path, 'storage')).createSync();
      final report = await SwapReport.open(
        root.path,
        port: 47001,
        limit: Duration.zero,
        logger: Logger(minimumLevel: .critical),
      );
      addTearDown(report!.close);
      report.serving(hangupSwaps: true, ports: [engine.port!]);

      for (final env in [
        {'APP_PORT': '47001', 'APP_PROCESSES': '2'},
        {'APP_PORT': '${engine.port! - 1}', 'SERVER_SWAP': 'true'},
      ]) {
        final (code, out, err) = await run(
          ['--live'],
          env: {...env, 'DOCTOR_LIVE_TOKEN': token},
        );
        expect(err, isEmpty);
        expect(code, 0, reason: out);
      }
    });

    test('--json prints the answer; --url and --token reach it too', () async {
      final (code, out, _) = await run([
        '--live',
        '--json',
        '--url=http://localhost:${engine.port}',
        '--token=$token',
      ]);
      expect(code, 0);
      final body = jsonDecode(out) as Map<String, Object?>;
      expect(body['doctor'], 1);
      expect((body['process']! as Map)['pid'], pid);
    });

    test('a redirect is a failure, followed nowhere: the token is sent '
        'once', () async {
      // Where a redirect would lead: it must never be asked.
      final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var asked = 0;
      elsewhere.listen((request) {
        asked++;
        request.response.close();
      });
      addTearDown(elsewhere.close);
      final redirecting = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      redirecting.listen((request) {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(
            'location',
            'http://127.0.0.1:${elsewhere.port}/_daravel/doctor',
          )
          ..close();
      });
      addTearDown(redirecting.close);
      final (code, _, err) = await run([
        '--live',
        '--url=http://127.0.0.1:${redirecting.port}',
        '--token=$token',
      ]);
      expect(code, 1);
      expect(err, contains('answered 302'));
      expect(err, contains('redirect'));
      expect(asked, 0);
    });

    /// A server on this machine that answers [body] to everything.
    Future<HttpServer> answering(Map<String, Object?> body) async {
      final fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      fake.listen((request) {
        request.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(body))
          ..close();
      });
      addTearDown(fake.close);
      return fake;
    }

    test('--json exits 1 when a check fails, as the text does', () async {
      final fake = await answering(
        answer(database: {'connection': 'pgsql', 'error': 'refused'}),
      );
      for (final json in [true, false]) {
        final (code, out, _) = await run([
          '--live',
          if (json) '--json',
          '--url=http://127.0.0.1:${fake.port}',
          '--token=$token',
        ]);
        expect(code, 1, reason: 'json: $json');
        if (json) {
          expect((jsonDecode(out) as Map)['doctor'], 1);
        }
      }
    });

    test('an incomplete answer does not say that all checks passed', () async {
      final body = answer(workers: {'daravel-worker-0': worker()});
      (body['isolates']! as Map)['collected'] = false;
      final fake = await answering(body);
      final (code, out, _) = await run([
        '--live',
        '--url=http://127.0.0.1:${fake.port}',
        '--token=$token',
      ]);
      expect(code, 0);
      expect(out, isNot(contains('All checks passed.')));
      expect(out, contains('the answer is incomplete'));
    });

    test('a token a header cannot carry is refused, and never shown', () async {
      for (final bad in ['line\nbreak-$token', 'tökén-$token', 'a\tb$token']) {
        final (code, out, err) = await run([
          '--live',
          '--url=http://127.0.0.1:${engine.port}',
          // Apart: `--token=` does not take a line break.
          '--token',
          bad,
        ]);
        expect(code, 1, reason: bad);
        expect(err, contains('an HTTP header cannot carry'));
        expect('$out$err', isNot(contains(token)), reason: bad);
      }
    });

    test('an answer that is not a diagnosis is said so, its text not '
        'quoted', () async {
      final fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      fake.listen((request) {
        request.response
          ..write('<html>not json</html>')
          ..close();
      });
      addTearDown(fake.close);
      final (code, _, err) = await run([
        '--live',
        '--url=http://127.0.0.1:${fake.port}',
        '--token=$token',
      ]);
      expect(code, 1);
      expect(err, contains('the answer is not a live diagnosis'));
      expect(err, isNot(contains('html')));
    });

    test('localhost that resolves off this machine is refused', () async {
      addTearDown(() => DoctorCommand.lookup = InternetAddress.lookup);
      DoctorCommand.lookup = (_) async => [
        InternetAddress.loopbackIPv4,
        InternetAddress('203.0.113.9'),
      ];
      final (code, _, err) = await run([
        '--live',
        '--url=http://localhost:${engine.port}',
        '--token=$token',
      ]);
      expect(code, 1);
      expect(err, contains('localhost does not resolve to loopback'));
    });

    /// A socket bound to 127.0.0.2, a loopback address `localhost` does
    /// not resolve to here, or null where it cannot be bound.
    Future<ServerSocket?> elsewhereOnLoopback() async {
      try {
        final socket = await ServerSocket.bind(InternetAddress('127.0.0.2'), 0);
        addTearDown(socket.close);
        return socket;
      } on SocketException {
        return null;
      }
    }

    test('localhost is asked at the address that was checked, not looked '
        'up again', () async {
      final socket = await elsewhereOnLoopback();
      if (socket == null) {
        markTestSkipped('127.0.0.2 cannot be bound here');
        return;
      }
      final server = HttpServer.listenOn(socket);
      var asked = 0;
      server.listen((request) {
        asked++;
        request.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(answer()))
          ..close();
      });
      addTearDown(() => DoctorCommand.lookup = InternetAddress.lookup);
      DoctorCommand.lookup = (_) async => [InternetAddress('127.0.0.2')];
      final (code, out, err) = await run([
        '--live',
        '--url=http://localhost:${socket.port}',
        '--token=$token',
      ]);
      expect(err, isEmpty);
      expect(code, 0, reason: out);
      expect(asked, 1);
    });

    for (final (host, address) in [
      ('localhost', InternetAddress.loopbackIPv4),
      ('127.0.0.1', InternetAddress.loopbackIPv4),
      ('[::1]', InternetAddress.loopbackIPv6),
    ]) {
      test(
        'a stalled TLS handshake closes the connection at the deadline for $host',
        () async {
          if (address == InternetAddress.loopbackIPv6) {
            final interfaces = await NetworkInterface.list(
              includeLoopback: true,
              type: InternetAddressType.IPv6,
            );
            if (!interfaces.any((i) => i.addresses.contains(address))) {
              markTestSkipped('No IPv6 loopback address on this host');
              return;
            }
          }
          final listener = await ServerSocket.bind(address, 0);
          addTearDown(listener.close);
          final closed = Completer<void>();
          int? firstByte;
          listener.listen((socket) {
            addTearDown(socket.destroy);
            socket.listen(
              (bytes) => firstByte ??= bytes.first,
              onDone: closed.complete,
            );
          });
          if (host == 'localhost') {
            addTearDown(() => DoctorCommand.lookup = InternetAddress.lookup);
            DoctorCommand.lookup = (_) async => [address];
          }
          final (code, _, err) = await run([
            '--live',
            '--url=https://$host:${listener.port}',
            '--token=$token',
          ]).timeout(const Duration(seconds: 7));
          expect(firstByte, 0x16, reason: 'a TLS handshake record');
          expect(code, 1, reason: err);
          await closed.future.timeout(const Duration(seconds: 2));
        },
      );
    }

    test('https to localhost is pinned too, and the TLS handshake names '
        'localhost', () async {
      final socket = await elsewhereOnLoopback();
      if (socket == null) {
        markTestSkipped('127.0.0.2 cannot be bound here');
        return;
      }
      // The first bytes the client sends, then the connection is closed:
      // no certificate is needed to see a TLS ClientHello.
      final first = <int>[];
      socket.listen((client) {
        client.listen((bytes) {
          if (first.isEmpty) {
            first.addAll(bytes);
            client.destroy();
          }
        }, onError: (Object _) {});
      });
      addTearDown(() => DoctorCommand.lookup = InternetAddress.lookup);
      DoctorCommand.lookup = (_) async => [InternetAddress('127.0.0.2')];
      final (code, _, err) = await run([
        '--live',
        '--url=https://localhost:${socket.port}',
        '--token=$token',
      ]);
      expect(code, 1);
      expect(first, isNotEmpty, reason: err);
      expect(first.first, 0x16, reason: 'a TLS handshake record');
      expect(latin1.decode(first), contains('localhost'));
      expect(latin1.decode(first), isNot(contains(token)));
      expect(err, contains('the TLS handshake failed'));
    });

    group('https certificate verification for localhost', () {
      late Directory certificates;

      setUpAll(() async {
        certificates = Directory.systemTemp.createTempSync('doctor_tls_');
        addTearDown(() => deleteTempDirectory(certificates));
        await makeDoctorCertificates(certificates);
      });

      for (final (name, description) in [
        ('matching', 'accepts a trusted certificate for localhost'),
        ('mismatch', 'rejects a trusted certificate for another host'),
        ('untrusted', 'rejects an untrusted certificate for localhost'),
      ]) {
        test(description, () async {
          final context = SecurityContext()
            ..useCertificateChain(p.join(certificates.path, '$name.crt'))
            ..usePrivateKey(p.join(certificates.path, '$name.key'));
          final https = await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            context,
          );
          addTearDown(() => https.close(force: true));
          final requests = <String?>[];
          https.listen((request) {
            requests.add(request.headers.value('authorization'));
            request.response
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(answer()))
              ..close();
          });
          addTearDown(() => DoctorCommand.lookup = InternetAddress.lookup);
          DoctorCommand.lookup = (_) async => [InternetAddress.loopbackIPv4];
          final (code, out, err) = await run([
            '--live',
            '--url=https://localhost:${https.port}',
            '--token=$token',
          ]);
          if (name == 'matching') {
            expect(code, 0, reason: '$out$err');
            expect(requests, ['Bearer $token']);
          } else {
            expect(code, 1);
            expect(err, contains('the TLS handshake failed'));
            expect(requests, isEmpty);
          }
        });
      }
    });

    test('the URL is shown without its user info and query', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closed = probe.port;
      await probe.close();
      final (code, out, err) = await run([
        '--live',
        '--queues=emails',
        '--url=http://admin:s3cret@127.0.0.1:$closed',
        '--token=$token',
      ]);
      expect(code, 1);
      expect(
        err,
        contains('Cannot ask http://127.0.0.1:$closed/_daravel/doctor: '),
      );
      expect('$out$err', isNot(contains('s3cret')));
      expect('$out$err', isNot(contains('admin')));
    });

    test('a wrong token, no token, a server without the endpoint and a '
        'URL elsewhere are refused with what to do', () async {
      var (code, _, err) = await run([
        '--live',
        '--url=http://127.0.0.1:${engine.port}',
        '--token=${'x' * 40}',
      ]);
      expect(code, 1);
      expect(err, contains("the token is not the server's DOCTOR_LIVE_TOKEN"));

      (code, _, err) = await run(
        ['--live'],
        env: {'APP_PORT': '${engine.port}'},
      );
      expect(code, 1);
      expect(err, contains('DOCTOR_LIVE_TOKEN is not set'));

      // A port nothing listens on.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closed = probe.port;
      await probe.close();
      (code, _, err) = await run([
        '--live',
        '--url=http://127.0.0.1:$closed',
        '--token=$token',
      ]);
      expect(code, 1);
      expect(err, contains('Cannot ask http://127.0.0.1:$closed'));

      expect(
        () => run([
          '--live',
          '--url=http://app.example.com:${engine.port}',
          '--token=$token',
        ]),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            contains(
              '--url must be an http:// or https:// URL on this machine',
            ),
          ),
        ),
      );
    });
  });
}

final class _Captured implements Stdout {
  _Captured(this._buffer);

  final StringBuffer _buffer;

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
