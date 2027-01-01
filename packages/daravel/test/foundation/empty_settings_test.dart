import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a setting that is there and says nothing may be written as.
const _blank = ['', '  ', 'null', '(null)'];

void _defaults(Map<String, (Object?, Object? Function(Env))> settings) {
  for (final MapEntry(key: name, value: (expected, read)) in settings.entries) {
    test(name, () {
      for (final blank in _blank) {
        expect(
          read(Env.fromMap({name: blank})),
          expected,
          reason: '$name="$blank"',
        );
      }
    });
  }
}

void main() {
  group('an empty path is the default one, not the root:', () {
    _defaults({
      'FILESYSTEM_LOCAL_ROOT': (
        'storage/app/private',
        (env) => StorageConfig.fromEnv(env).localRoot,
      ),
      'FILESYSTEM_PUBLIC_ROOT': (
        'storage/app/public',
        (env) => StorageConfig.fromEnv(env).publicRoot,
      ),
      'CACHE_PATH': (
        'storage/framework/cache',
        (env) => CacheConfig.fromEnv(env).path,
      ),
      'METRICS_PATH': ('/metrics', (env) => MetricsConfig.fromEnv(env).path),
      'LOG_PATH': ('storage/logs', (env) => LoggingConfig.fromEnv(env).path),
    });
  });

  group('an empty address is the default one:', () {
    DatabaseConfig database(Env env) =>
        DatabaseConfig.fromEnv(env, basePath: '/app');
    _defaults({
      'APP_HOST': ('127.0.0.1', (env) => ServeOptions.fromEnv(env).host),
      'DB_HOST': (
        ['127.0.0.1', '127.0.0.1'],
        (env) => [
          for (final name in ['pgsql', 'mysql'])
            database(env).connections[name]!.host,
        ],
      ),
      'DB_DATABASE': (
        [
          'daravel',
          'daravel',
          database(Env.fromMap({})).connections['sqlite']!.database,
        ],
        (env) => [
          for (final name in ['pgsql', 'mysql', 'sqlite'])
            database(env).connections[name]!.database,
        ],
      ),
      'MAIL_HOST': ('127.0.0.1', (env) => MailConfig.fromEnv(env).host),
      'MAIL_FROM_ADDRESS': (
        'hello@example.com',
        (env) => MailConfig.fromEnv(env).from.email,
      ),
    });

    test('an empty APP_PORT leaves the PORT of the platform', () {
      final options = ServeOptions.fromEnv(
        Env.fromMap({'APP_PORT': '', 'PORT': '3000'}),
      );
      expect((options.host, options.port), ('0.0.0.0', 3000));
    });
  });

  test('an empty option of the connection is not set', () {
    for (final blank in _blank) {
      final connections = DatabaseConfig.fromEnv(
        Env.fromMap({
          'DB_CHARSET': blank,
          'DB_COLLATION': blank,
          'DB_ISOLATION_LEVEL': blank,
          'DB_SEARCH_PATH': blank,
          'DB_SCHEMA': 'tenant',
        }),
        basePath: '/app',
      ).connections;
      final mysql = connections['mysql']!.options;
      expect(
        (mysql['charset'], mysql['collation'], mysql['isolation_level']),
        ('utf8mb4', 'utf8mb4_unicode_ci', null),
        reason: '"$blank"',
      );
      expect(connections['pgsql']!.options['search_path'], 'tenant');
    }
  });

  group('an empty name is the default one:', () {
    _defaults({
      'AUTH_GUARD': ('token', (env) => AuthConfig.fromEnv(env).defaultGuard),
      'AUTH_TOKEN_TABLE': (
        'personal_access_tokens',
        (env) => AuthConfig.fromEnv(env).tokenTable,
      ),
      'JWT_SECRET': (null, (env) => AuthConfig.fromEnv(env).jwtSecret),
      'CACHE_TABLE': ('cache', (env) => CacheConfig.fromEnv(env).table),
      'CACHE_LOCK_TABLE': (
        'cache_locks',
        (env) => CacheConfig.fromEnv(env).lockTable,
      ),
      'FILESYSTEM_DISK': (
        'local',
        (env) => StorageConfig.fromEnv(env).defaultDisk,
      ),
      'QUEUE_DEFAULT': (
        'default',
        (env) => QueueConfig.fromEnv(env).defaultQueue,
      ),
      'QUEUE_TABLE': ('jobs', (env) => QueueConfig.fromEnv(env).table),
      'QUEUE_FAILED_TABLE': (
        'failed_jobs',
        (env) => QueueConfig.fromEnv(env).failedTable,
      ),
      'QUEUE_UNIQUE_LOCK_STORE': (
        'process',
        (env) => QueueConfig.fromEnv(env).uniqueLockStore,
      ),
    });
  });
}
