import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Port and host resolution for local runs and container platforms
/// (Cloud Run, Railway, Render, Fly.io inject `PORT`).
void main() {
  ServeOptions resolve(Map<String, String> values) =>
      ServeOptions.fromEnv(Env.fromMap(values));

  test('defaults to 127.0.0.1:8000', () {
    final options = resolve(const {});
    expect(options.host, '127.0.0.1');
    expect(options.port, 8000);
  });

  test('APP_PORT and APP_HOST win', () {
    final options = resolve(const {
      'APP_PORT': '9000',
      'APP_HOST': '10.0.0.5',
      'PORT': '8080',
    });
    expect(options.port, 9000);
    expect(options.host, '10.0.0.5');
  });

  test('a platform PORT is used and binds every interface', () {
    final options = resolve(const {'PORT': '8080'});
    expect(options.port, 8080);
    expect(options.host, '0.0.0.0');
  });

  test('APP_HOST still overrides the platform default host', () {
    final options = resolve(const {'PORT': '8080', 'APP_HOST': '127.0.0.1'});
    expect(options.host, '127.0.0.1');
  });

  test('a non-numeric PORT is ignored', () {
    final options = resolve(const {'PORT': 'http'});
    expect(options.port, 8000);
    expect(options.host, '127.0.0.1');
  });

  group('SERVER_READY_TIMEOUT', () {
    test('is 30 seconds when unset or empty', () {
      for (final values in const [
        <String, String>{},
        {'SERVER_READY_TIMEOUT': ''},
      ]) {
        expect(resolve(values).readyTimeout, const Duration(seconds: 30));
      }
    });

    test('is a duration, a bare number being seconds', () {
      for (final (value, expected) in const [
        ('2m', Duration(minutes: 2)),
        ('90', Duration(seconds: 90)),
        ('500ms', Duration(milliseconds: 500)),
      ]) {
        expect(resolve({'SERVER_READY_TIMEOUT': value}).readyTimeout, expected);
      }
    });

    test('that is not a duration is refused as SHUTDOWN_TIMEOUT is', () {
      for (final value in const ['soon', '-5s']) {
        expect(
          () => resolve({'SERVER_READY_TIMEOUT': value}),
          throwsA(
            isA<EnvException>().having(
              (e) => e.message,
              'message',
              contains('[SERVER_READY_TIMEOUT] must be a duration'),
            ),
          ),
          reason: value,
        );
      }
    });

    test('of 0 is refused: no worker would ever be ready', () {
      expect(
        () => resolve(const {'SERVER_READY_TIMEOUT': '0'}),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.name,
            'name',
            'SERVER_READY_TIMEOUT',
          ),
        ),
      );
    });
  });

  group('SERVER_MEMORY_*', () {
    (int?, int?, bool) memory(Map<String, String> values) {
      final memory = resolve(values).memory;
      return (memory.warnPercent, memory.restartPercent, memory.failReadiness);
    }

    test('warns at 80% and does nothing else unless told', () {
      expect(memory(const {}), (80, null, false));
      expect(const ServeOptions().memory.restartPercent, isNull);
    });

    test('are percentages of the limit, 0 being off', () {
      expect(
        memory(const {
          'SERVER_MEMORY_WARN_PERCENT': '70',
          'SERVER_MEMORY_RESTART_PERCENT': '90',
          'SERVER_MEMORY_FAIL_READINESS': 'true',
        }),
        (70, 90, true),
      );
      expect(memory(const {'SERVER_MEMORY_WARN_PERCENT': '0'}), (
        null,
        null,
        false,
      ));
    });

    for (final (name, values) in const [
      ('SERVER_MEMORY_WARN_PERCENT', {'SERVER_MEMORY_WARN_PERCENT': '101'}),
      (
        'SERVER_MEMORY_RESTART_PERCENT',
        {'SERVER_MEMORY_RESTART_PERCENT': '-1'},
      ),
      // Not above the warning.
      (
        'SERVER_MEMORY_RESTART_PERCENT',
        {'SERVER_MEMORY_RESTART_PERCENT': '80'},
      ),
      // Nothing would bring the instance back.
      (
        'SERVER_MEMORY_FAIL_READINESS',
        {'SERVER_MEMORY_FAIL_READINESS': 'true'},
      ),
    ]) {
      test('$values is refused', () {
        expect(
          () => resolve(values),
          throwsA(isA<ArgumentError>().having((e) => e.name, 'name', name)),
        );
      });
    }

    test('a process of APP_PROCESSES leaves it to its supervisor', () {
      expect(
        memory(const {
          'DARAVEL_PROCESS_INDEX': '1',
          'SERVER_MEMORY_RESTART_PERCENT': '90',
        }),
        (null, null, false),
      );
    });
  });
}
