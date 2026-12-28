import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// The channel names of Laravel's `config/logging.php`, which a `.env` that
/// comes from Laravel has in `LOG_CHANNEL` and `LOG_STACK`.
void main() {
  late Directory base;
  late List<String> out, err;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('daravel_channels_');
    out = [];
    err = [];
  });
  tearDown(() async {
    Container.setRoot(null);
    await deleteTempDirectory(base);
  });

  Future<void> captured(Future<void> Function() body) => IOOverrides.runZoned(
    body,
    stdout: () => _Lines(out),
    stderr: () => _Lines(err),
  );

  /// The messages in the file of `single`.
  List<Object?> inFile() => [
    for (final line in File(
      p.join(base.path, 'storage', 'logs', 'daravel.log'),
    ).readAsLinesSync())
      (jsonDecode(line) as Map<String, Object?>)['message'],
  ];

  Future<void> logged(
    LoggingConfig config,
    void Function(Logger logger) body,
  ) => captured(() async {
    final logger = Logger.fromConfig(config, basePath: base.path);
    body(logger);
    await logger.close();
  });

  test("Laravel's .env.example boots as it is", () async {
    await captured(() async {
      final app = Application.configure(basePath: base.path).withEnv({
        'APP_NAME': 'Laravel',
        'APP_ENV': 'local',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        'APP_DEBUG': 'true',
        'APP_URL': 'http://localhost',
        'APP_LOCALE': 'en',
        'APP_FALLBACK_LOCALE': 'en',
        'APP_FAKER_LOCALE': 'en_US',
        'APP_MAINTENANCE_DRIVER': 'file',
        'PHP_CLI_SERVER_WORKERS': '4',
        'BCRYPT_ROUNDS': '12',
        'LOG_CHANNEL': 'stack',
        'LOG_STACK': 'single',
        'LOG_DEPRECATIONS_CHANNEL': 'null',
        'LOG_LEVEL': 'debug',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': ':memory:',
        'SESSION_DRIVER': 'database',
        'SESSION_LIFETIME': '120',
        'SESSION_ENCRYPT': 'false',
        'SESSION_PATH': '/',
        'SESSION_DOMAIN': 'null',
        'BROADCAST_CONNECTION': 'log',
        'FILESYSTEM_DISK': 'local',
        'QUEUE_CONNECTION': 'database',
        'CACHE_STORE': 'database',
        'MEMCACHED_HOST': '127.0.0.1',
        'REDIS_CLIENT': 'phpredis',
        'REDIS_HOST': '127.0.0.1',
        'REDIS_PASSWORD': 'null',
        'REDIS_PORT': '6379',
        'MAIL_MAILER': 'log',
        'MAIL_SCHEME': 'null',
        'MAIL_HOST': '127.0.0.1',
        'MAIL_PORT': '2525',
        'MAIL_USERNAME': 'null',
        'MAIL_PASSWORD': 'null',
        'MAIL_FROM_ADDRESS': 'hello@example.com',
        'MAIL_FROM_NAME': 'Laravel',
        'AWS_ACCESS_KEY_ID': '',
        'AWS_SECRET_ACCESS_KEY': '',
        'AWS_DEFAULT_REGION': 'us-east-1',
        'AWS_BUCKET': '',
        'AWS_USE_PATH_STYLE_ENDPOINT': 'false',
        'VITE_APP_NAME': 'Laravel',
      }).create();
      await app.boot();
      app.logger.info('booted');
      await app.shutdown();
    });
    expect(inFile(), contains('booted'));
  });

  for (final name in ['single', 'emergency']) {
    test('$name writes one file that is not rotated', () async {
      await logged(LoggingConfig(stack: [name]), (logger) {
        logger.info('first');
        logger.error('second');
      });
      expect(inFile(), ['first', 'second']);
      expect([...out, ...err], isEmpty);
    });
  }

  for (final name in ['stderr', 'errorlog']) {
    test('$name writes every level to stderr', () async {
      await logged(LoggingConfig(channel: name), (logger) {
        logger.info('first');
        logger.error('second');
      });
      expect(out, isEmpty);
      expect(err, [contains('first'), contains('second')]);
    });
  }

  for (final name in ['slack', 'papertrail', 'syslog']) {
    test('$name falls back to stderr, with one warning', () async {
      await logged(LoggingConfig(channel: name), (logger) {
        logger.info('first');
        logger.info('second');
      });
      expect(out, isEmpty);
      expect(err, [
        allOf(contains('[WARNING]'), contains('[$name]'), contains('stderr')),
        contains('first'),
        contains('second'),
      ]);
    });
  }

  test('also where LOG_LEVEL leaves warnings out', () async {
    for (final level in [LogLevel.error, LogLevel.emergency]) {
      err.clear();
      await logged(LoggingConfig(channel: 'slack', level: level), (logger) {
        logger
          ..warning('first')
          ..log(LogLevel.emergency, 'second');
      });
      expect(err, [contains('[slack]'), contains('second')], reason: '$level');
    }
  });

  test('beside a channel that writes, those that Daravel does not have are '
      'left out, with one warning for all', () async {
    await logged(const LoggingConfig(stack: ['single', 'slack', 'syslog']), (
      logger,
    ) {
      logger.info('first');
    });
    expect(inFile(), [contains('[slack, syslog]'), 'first']);
    expect([...out, ...err], isEmpty);
  });

  test('`null` beside such a channel does not count as one that writes', () {
    return logged(const LoggingConfig(stack: ['null', 'slack']), (logger) {
      logger.info('first');
      expect(err.last, contains('first'));
    });
  });

  test('each name is a channel for Log.channel, warned of once', () async {
    await logged(const LoggingConfig(channel: 'null'), (logger) {
      for (final name in [
        ...['stack', 'single', 'daily', 'slack', 'papertrail', 'stderr'],
        ...['syslog', 'errorlog', 'null', 'emergency'],
      ]) {
        expect(logger.channelNamed(name).channel, name);
      }
      logger.channelNamed('slack')
        ..info('first')
        ..info('second');
    });
    expect(err.where((line) => line.contains('[slack]')), hasLength(1));
    expect(err.where((line) => line.contains('first')), hasLength(1));
  });

  test('a name that is in neither is refused still', () {
    expect(
      () => Logger.fromConfig(
        const LoggingConfig(stack: ['singel']),
        basePath: base.path,
      ),
      throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          allOf(contains('[singel]'), contains('single')),
        ),
      ),
    );
  });
}

final class _Lines implements Stdout {
  _Lines(this.lines);

  final List<String> lines;

  @override
  void writeln([Object? object = '']) => lines.add('$object');

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
