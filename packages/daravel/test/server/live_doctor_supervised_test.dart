import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

const String _token = 'a-live-doctor-token-of-forty-characters!';

/// Top-level factory: sendable to worker isolates.
Application liveDoctorApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'DOCTOR_LIVE_TOKEN': _token,
        })
        .withLogLevel(LogLevel.error)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/boom', (_) => throw StateError('kaboom'));
          },
        )
        .create();

/// Under a supervisor, the worker that answers `dartisan doctor --live`
/// (#448) reports every worker: each publishes its own report.
void main() {
  test('every worker of a supervisor shows up in the answer', () async {
    final port = await freePort();
    final supervisor = Supervisor(
      liveDoctorApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await supervisor.start().timeout(const Duration(seconds: 75));
    addTearDown(supervisor.stop);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    Future<(int, Map<String, Object?>?)> get(String path) async {
      final request = await client.get('127.0.0.1', port, path);
      request.headers
        ..set('authorization', 'Bearer $_token')
        ..set('connection', 'close');
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      return (
        response.statusCode,
        response.statusCode == 200
            ? jsonDecode(text) as Map<String, Object?>
            : null,
      );
    }

    // Errors in whichever workers take these.
    for (var i = 0; i < 4; i++) {
      expect((await get('/boom')).$1, 500);
    }
    Map<String, Object?> workers = const {};
    Map<String, Object?> last = const {};
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      final (status, body) = await get(LiveDoctorConfig.path);
      expect(status, 200);
      last = body!;
      workers = (body['isolates']! as Map)['workers']! as Map<String, Object?>;
      final errors = workers.values.fold<int>(
        0,
        (sum, report) => sum + ((report! as Map)['errors_total']! as int),
      );
      if (workers.length == 2 && errors == 4) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    expect(
      workers.keys,
      unorderedEquals(['daravel-worker-0', 'daravel-worker-1']),
    );
    for (final report in workers.values) {
      expect((report! as Map)['measuring'], isTrue);
    }
    final isolates = last['isolates']! as Map;
    expect(isolates['expected'], 2);
    expect(isolates['collected'], isTrue);
    // METRICS_ENABLED is off: the other worker never publishes its
    // numbers, so they are the answering worker's only.
    expect(last['metrics_scope'], 'worker');
    expect(
      workers.values.fold<int>(
        0,
        (sum, report) => sum + ((report! as Map)['errors_total']! as int),
      ),
      4,
    );
  });
}
