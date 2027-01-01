import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  redactionTests();
  group('ConnectionConfig.fromUrl', () {
    test('PostgreSQL with credentials, port and options', () {
      final c = ConnectionConfig.fromUrl(
        'postgresql://shop:s%40cret%3A1@db.internal:6432/shop?sslmode=require&pool=4',
      );
      expect(c.driver, 'pgsql');
      expect((c.host, c.port, c.database), ('db.internal', 6432, 'shop'));
      expect((c.username, c.password), ('shop', 's@cret:1'));
      expect(c.options['sslmode'], 'require');
      expect(c.options['pool'], 4);
    });

    test('MySQL and MariaDB defaults', () {
      final my = ConnectionConfig.fromUrl('mysql://root@localhost/app');
      expect((my.driver, my.port, my.password), ('mysql', 3306, null));
      expect(my.options['charset'], 'utf8mb4');
      expect(ConnectionConfig.fromUrl('mariadb://h/app').driver, 'mariadb');
    });

    test('the database name is decoded once, as by withUrl', () {
      for (final (url, name) in [
        ('pgsql://db/sales%2541', 'sales%41'),
        ('pgsql://db/sales%25', 'sales%'),
        ('pgsql://db/my%20shop', 'my shop'),
        ('pgsql://db/a%2Fb', 'a/b'),
      ]) {
        expect(ConnectionConfig.fromUrl(url).database, name, reason: url);
        expect(
          const ConnectionConfig(
            driver: 'pgsql',
            database: 'other',
          ).withUrl(url).database,
          name,
          reason: url,
        );
      }
      expect(
        () => ConnectionConfig.fromUrl('pgsql://u:secret@db/sales%FF'),
        throwsA(
          isA<FormatException>().having(
            (e) => '$e',
            'text',
            isNot(contains('secret')),
          ),
        ),
      );
    });

    test('SQLite paths', () {
      expect(
        ConnectionConfig.fromUrl(
          'sqlite:db/app.sqlite',
          basePath: '/srv',
        ).database,
        p.join('/srv', 'db/app.sqlite'),
      );
      expect(ConnectionConfig.fromUrl('sqlite::memory:').database, ':memory:');
      expect(
        ConnectionConfig.fromUrl('sqlite:///var/app.sqlite').database,
        '/var/app.sqlite',
      );
      // The one way to write a whole path of Windows as a URL.
      expect(
        ConnectionConfig.fromUrl('sqlite:///D:/data/app.sqlite').database,
        Platform.isWindows ? 'D:/data/app.sqlite' : '/D:/data/app.sqlite',
      );
    });

    test('rejects what is not a database URL', () {
      for (final bad in ['oracle://h/db', 'pgsql://h', 'sqlite:', 'nope']) {
        expect(
          () => ConnectionConfig.fromUrl(bad),
          throwsFormatException,
          reason: bad,
        );
      }
    });
  });

  group('withUrl merges like Laravel 12 ConfigurationUrlParser', () {
    // The base and the expected results come from running Laravel's
    // ConfigurationUrlParser::parseConfiguration on the same input.
    const base = ConnectionConfig(
      driver: 'sqlite',
      database: 'laravel',
      host: '127.0.0.1',
      port: 5432,
      username: 'root',
      password: '',
      options: {'sslmode': 'prefer'},
    );

    Map<String, Object?> parsed(String url) {
      final c = base.withUrl(url);
      return {
        'driver': c.driver,
        'host': c.host,
        'port': c.port,
        'database': c.database,
        'username': c.username,
        'password': c.password,
        ...c.options,
      };
    }

    test('every part given', () {
      expect(
        parsed(
          'postgres://shop:s%40cret@db.internal:6432/shop?sslmode=require',
        ),
        {
          'driver': 'pgsql',
          'host': 'db.internal',
          'port': 6432,
          'database': 'shop',
          'username': 'shop',
          'password': 's@cret',
          'sslmode': 'require',
        },
      );
    });

    test('parts left out keep the base values', () {
      expect(parsed('postgresql://db.internal/shop'), {
        'driver': 'pgsql',
        'host': 'db.internal',
        'port': 5432,
        'database': 'shop',
        'username': 'root',
        'password': '',
        'sslmode': 'prefer',
      });
      expect(parsed('pgsql://user:pass@host'), {
        'driver': 'pgsql',
        'host': 'host',
        'port': 5432,
        'database': 'laravel',
        'username': 'user',
        'password': 'pass',
        'sslmode': 'prefer',
      });
    });

    test('driver aliases and typed query options', () {
      expect(
        parsed('mysql2://user@10.0.0.5/legacy?charset=utf8mb4&strict=true'),
        {
          'driver': 'mysql',
          'host': '10.0.0.5',
          'port': 5432,
          'database': 'legacy',
          'username': 'user',
          'password': '',
          'sslmode': 'prefer',
          'charset': 'utf8mb4',
          'strict': true,
        },
      );
      expect(parsed('mariadb://h:3307/app')['driver'], 'mariadb');
      expect(parsed('mariadb://h:3307/app')['port'], 3307);
    });
  });

  test('DB_URL applies to the connections, as in Laravel 12', () {
    final config = DatabaseConfig.fromEnv(
      Env.fromMap(const {
        'DB_CONNECTION': 'pgsql',
        'DB_URL': 'postgres://app:secret@db.internal:6432/shop?sslmode=require',
        'DB_POOL_SIZE': '4',
      }),
      basePath: '/srv',
    );
    final pgsql = config.connections['pgsql']!;
    expect(
      (pgsql.host, pgsql.port, pgsql.database),
      ('db.internal', 6432, 'shop'),
    );
    expect((pgsql.username, pgsql.password), ('app', 'secret'));
    expect(pgsql.options['sslmode'], 'require');
    // DB_* values the URL does not give stay.
    expect(pgsql.options['pool'], 4);
    // Without DB_URL nothing changes.
    final plain = DatabaseConfig.fromEnv(
      Env.fromMap(const {'DB_CONNECTION': 'pgsql', 'DB_HOST': 'h'}),
      basePath: '/srv',
    );
    expect(plain.connections['pgsql']!.host, 'h');
  });

  test('DB_MIGRATION_LOCK_TIMEOUT reaches every connection, and is absent '
      'when unset', () {
    DatabaseConfig from(Map<String, String> env) =>
        DatabaseConfig.fromEnv(Env.fromMap(env), basePath: '/srv/app');

    for (final connection in from(const {
      'DB_MIGRATION_LOCK_TIMEOUT': '300',
    }).connections.values) {
      expect(connection.options['migration_lock_timeout'], '300');
    }
    for (final connection in from(const {}).connections.values) {
      expect(connection.options, isNot(contains('migration_lock_timeout')));
    }
  });

  group('DB_STATEMENT_CACHE_SIZE (#781)', () {
    DatabaseConfig config(Map<String, String> env) =>
        DatabaseConfig.fromEnv(Env.fromMap(env), basePath: '/srv');

    test('reaches the connections; unset stays null', () {
      final set = config(const {'DB_STATEMENT_CACHE_SIZE': '128'});
      for (final name in ['mysql', 'mariadb', 'pgsql']) {
        expect(
          set.connections[name]!.options['statement_cache_size'],
          '128',
          reason: name,
        );
      }
      expect(
        config(const {}).connections['mysql']!.options['statement_cache_size'],
        isNull,
        reason: "the driver's default applies",
      );
      expect(
        ConnectionConfig.fromUrl('mysql://u@h/db?statement_cache_size=64')
            .options['statement_cache_size'],
        64,
      );
      expect(
        ConnectionConfig.fromUrl('pgsql://u@h/db?statement_cache_size=0')
            .options['statement_cache_size'],
        0,
      );
      expect(
        config(const {'DB_URL': 'pgsql://u@h/db?statement_cache_size=0'})
            .connections['pgsql']!
            .options['statement_cache_size'],
        0,
      );
      expect(
        config(const {'DB_URL': 'mysql://u@h/db?statement_cache_size=64'})
            .connections['mysql']!
            .options['statement_cache_size'],
        64,
      );
    });

    test('DB_REQUIRE_AUTH reaches the pgsql connection, and DB_URL can say '
        'it', () {
      Object? of(Map<String, String> env) =>
          config(env).connections['pgsql']!.options['require_auth'];
      expect(of(const {}), isNull);
      expect(of(const {'DB_REQUIRE_AUTH': 'scram-sha-256'}), 'scram-sha-256');
      expect(
        of(const {
          'DB_REQUIRE_AUTH': 'scram-sha-256',
          'DB_URL': 'pgsql://u@h/db',
        }),
        'scram-sha-256',
      );
      expect(
        of(const {
          'DB_REQUIRE_AUTH': 'md5',
          'DB_URL': 'pgsql://u@h/db?require_auth=scram-sha-256',
        }),
        'scram-sha-256',
      );
      // Not the way to turn off what the environment asks for.
      expect(
        () => of(const {'DB_URL': 'pgsql://u@h/db?require_auth='}),
        throwsA(isA<ConfigException>()),
      );
    });

    test('statementCacheSizeOption: a whole number of at least 1', () {
      int? of(Object? value) =>
          DatabaseConfig.statementCacheSizeOption(value, connection: 'mysql');
      expect(of(null), isNull);
      expect(of(''), isNull);
      expect(of('  '), isNull);
      expect(of(1), 1);
      expect(of(128), 128);
      expect(of(' 256 '), 256);
      for (final bad in <Object>[0, -1, '0', '-5', 'abc', '1.5', 2.5, true]) {
        expect(
          () => of(bad),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('DB_STATEMENT_CACHE_SIZE'),
                contains('[mysql]'),
                contains('"$bad"'),
                contains('at least 1'),
              ),
            ),
          ),
          reason: '$bad',
        );
      }
    });

    test('the boot check refuses 0 or less on a MySQL or MariaDB default '
        'connection', () {
      Iterable<ConfigIssue> check(Map<String, String> env) {
        final repository = ConfigRepository()
          ..register<DatabaseConfig>(config(env));
        return DatabaseConfig.check(Env.fromMap(env), repository);
      }

      for (final driver in ['mysql', 'mariadb']) {
        for (final bad in ['0', '-1', 'many']) {
          expect(
            check({'DB_CONNECTION': driver, 'DB_STATEMENT_CACHE_SIZE': bad})
                .single,
            isA<ConfigIssue>()
                .having((i) => i.level, 'level', ConfigIssueLevel.error)
                .having(
                  (i) => i.message,
                  'message',
                  contains('DB_STATEMENT_CACHE_SIZE'),
                ),
            reason: '$driver $bad',
          );
        }
        expect(
          check({'DB_CONNECTION': driver, 'DB_STATEMENT_CACHE_SIZE': '128'}),
          isEmpty,
        );
        expect(check({'DB_CONNECTION': driver}), isEmpty);
      }
      expect(
        check({'DB_CONNECTION': 'pgsql', 'DB_STATEMENT_CACHE_SIZE': '0'}),
        isEmpty,
        reason: 'only MySQL and MariaDB read it',
      );
    });
  });

  test('the boot check refuses a timeout that is no number of seconds', () {
    Iterable<ConfigIssue> check(Map<String, String> env) {
      final repository = ConfigRepository()
        ..register<DatabaseConfig>(
          DatabaseConfig.fromEnv(Env.fromMap(env), basePath: '/srv'),
        );
      return DatabaseConfig.check(Env.fromMap(env), repository);
    }

    for (final driver in ['pgsql', 'mysql', 'mariadb']) {
      for (final name in [
        'DB_CONNECT_TIMEOUT',
        'DB_QUERY_TIMEOUT',
        'DB_IDLE_TRANSACTION_TIMEOUT',
      ]) {
        for (final bad in ['30s', '1.5', 'abc', '99999999999999999']) {
          expect(
            check({'DB_CONNECTION': driver, name: bad}).single,
            isA<ConfigIssue>()
                .having((i) => i.level, 'level', ConfigIssueLevel.error)
                .having(
                  (i) => i.message,
                  'message',
                  allOf(contains(name), contains('"$bad"')),
                ),
            reason: '$driver $name=$bad',
          );
        }
        for (final good in ['', '0', '15']) {
          expect(
            check({'DB_CONNECTION': driver, name: good}),
            isEmpty,
            reason: '$driver $name=$good',
          );
        }
      }
    }
    expect(
      check({'DB_CONNECTION': 'sqlite', 'DB_QUERY_TIMEOUT': '30s'}),
      isEmpty,
      reason: 'SQLite does not read it',
    );
  });

  group('DB_INIT_COMMANDS (#709)', () {
    DatabaseConfig config(Map<String, String> env) =>
        DatabaseConfig.fromEnv(Env.fromMap(env), basePath: '/srv');
    const commands =
        'SET SESSION group_concat_max_len = 1000000; '
        'SET SESSION sql_safe_updates = 1';

    test('reaches the mysql and mariadb connections as init_commands; unset '
        'stays null', () {
      final set = config(const {'DB_INIT_COMMANDS': commands});
      for (final name in ['mysql', 'mariadb']) {
        expect(
          set.connections[name]!.options['init_commands'],
          commands,
          reason: name,
        );
      }
      expect(
        set.connections['pgsql']!.options.containsKey('init_commands'),
        isFalse,
        reason: 'only MySQL and MariaDB read it',
      );
      expect(
        config(const {}).connections['mysql']!.options['init_commands'],
        isNull,
      );
    });

    test('init_commands in DB_URL reaches the connection', () {
      const url =
          'mysql://u@h/db?init_commands='
          'SET%20SESSION%20group_concat_max_len%20%3D%201000000%3B'
          'SET+SESSION+sql_safe_updates+%3D+1';
      const decoded =
          'SET SESSION group_concat_max_len = 1000000;'
          'SET SESSION sql_safe_updates = 1';
      expect(ConnectionConfig.fromUrl(url).options['init_commands'], decoded);
      expect(
        ConnectionConfig.fromUrl('mysql://u@h/db').options,
        isNot(contains('init_commands')),
      );
      expect(
        config(const {'DB_URL': url})
            .connections['mysql']!
            .options['init_commands'],
        decoded,
      );
      // DB_URL's query adds to what DB_INIT_COMMANDS gave, and wins.
      expect(
        config(const {'DB_URL': url, 'DB_INIT_COMMANDS': 'SET @a = 1'})
            .connections['mariadb']!
            .options['init_commands'],
        decoded,
      );
    });
  });

  test('sharesSqliteFile: a SQLite file under several isolates only', () {
    DatabaseConfig config(Map<String, String> env) =>
        DatabaseConfig.fromEnv(Env.fromMap(env), basePath: '/srv');
    final file = config(const {'DB_DATABASE': 'database/app.sqlite'});
    expect(file.sharesSqliteFile(1), isFalse);
    expect(file.sharesSqliteFile(4), isTrue);
    expect(
      config(const {'DB_DATABASE': ':memory:'}).sharesSqliteFile(4),
      isFalse,
      reason: 'refused outright by serve, not a sharing risk',
    );
    expect(
      config(const {'DB_CONNECTION': 'pgsql'}).sharesSqliteFile(4),
      isFalse,
    );
  });

  test(
    'withDatabaseConnection adds a connection with its own settings',
    () async {
      final dir = await Directory.systemTemp.createTemp('extra_conn_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          // Windows may still hold the file.
        }
      });
      final legacy = p.join(dir.path, 'legacy.sqlite');
      final app = Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'LEGACY_DB_URL': 'sqlite:$legacy',
          })
          .withDatabaseConnection(
            'legacy',
            (env) => ConnectionConfig.fromUrl(env.string('LEGACY_DB_URL')),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final config = app.config.section<DatabaseConfig>();
      expect(config.connections['legacy']!.database, legacy);
      // The built-in connections are still there, and the default unchanged.
      expect(
        config.connections.keys,
        containsAll(['sqlite', 'pgsql', 'legacy']),
      );
      expect(config.defaultConnection, 'sqlite');

      final legacyDb = await DB.manager.executor('legacy');
      await legacyDb.execute('CREATE TABLE orders (id INTEGER PRIMARY KEY)');
      await DB.table('orders', connection: 'legacy').insert({'id': 1});
      expect(await DB.table('orders', connection: 'legacy').count(), 1);
      expect(File(legacy).existsSync(), isTrue);
    },
  );
}

void redactionTests() {
  test('a malformed DB_URL is reported without its password', () {
    for (final url in [
      'pgsql://app:s3cr3t@db.example.test:5432',
      'ftp://app:s3cr3t@db.example.test/app',
    ]) {
      Object? error;
      try {
        ConnectionConfig.fromUrl(url);
      } on FormatException catch (e) {
        error = e;
      }
      expect(error, isNotNull, reason: url);
      expect('$error', isNot(contains('s3cr3t')), reason: url);
      expect('$error', contains('app:***@db.example.test'), reason: url);
    }
    expect(
      ConnectionConfig.redactUrl('mysql://u@h/d'),
      'mysql://u@h/d',
      reason: 'nothing to mask',
    );
    expect(
      ConnectionConfig.redactUrl('pgsql://u:p%40ss@h/d'),
      'pgsql://u:***@h/d',
    );
  });

  // DB-1 (Reviewer RSEQ 49): the regex only matched a lower-case scheme
  // without `+` and a password without `@` or `/`, and `withUrl` let
  // `Uri.parse`'s FormatException out, which quotes the whole URL.
  group('a password never reaches a message', () {
    const secret = 'S3cr3tPW';
    const urls = [
      'pgsql://u:$secret@ss@new/db', // `@` in the password
      'pgsql://u:$secret/ss@new/db', // `/`
      'pgsql://u:$secret?x@new/db', // `?`
      'pgsql://u:$secret#x@new/db', // `#`
      'PGSQL://u:$secret@h/db', // upper-case scheme
      'Postgres://u:$secret@h/db',
      'mysql+ssl://u:$secret@h/db', // `+` in the scheme
      'postgres://u:$secret@[::1/db', // malformed host
      'pgsql://:$secret@h/db', // no user
      'pgsql://u:$secret@h/db?application_name=a@b', // `@` in the query
      'pgsql:u:$secret@h/db', // no `//`
    ];

    test('redactUrl masks every shape', () {
      for (final url in urls) {
        final redacted = ConnectionConfig.redactUrl(url);
        expect(redacted, isNot(contains(secret)), reason: url);
        expect(redacted, contains('***'), reason: url);
      }
    });

    test('fromUrl, withUrl and DB_URL errors never quote the password', () {
      const base = ConnectionConfig(
        driver: 'pgsql',
        database: 'd',
        host: 'old',
        password: 'old',
      );
      final parsers = <String, Object? Function(String)>{
        'fromUrl': ConnectionConfig.fromUrl,
        'withUrl': base.withUrl,
        'DB_URL': (url) => DatabaseConfig.fromEnv(
          Env.fromMap({'DB_URL': url}),
          basePath: '/srv',
        ),
      };
      var failures = 0;
      for (final url in urls) {
        for (final MapEntry(key: name, value: parse) in parsers.entries) {
          try {
            parse(url);
          } on Object catch (error) {
            failures++;
            expect(error, isA<FormatException>(), reason: '$name $url');
            expect('$error', isNot(contains(secret)), reason: '$name $url');
          }
        }
      }
      expect(failures, greaterThan(10), reason: 'the malformed shapes fail');
    });
  });

  test(
    'a URL user without a password keeps the configured password, as '
    "Laravel 13's ConfigurationUrlParser (array_filter drops a null pass)",
    () {
      const base = ConnectionConfig(
        driver: 'pgsql',
        database: 'd',
        host: 'old',
        username: 'olduser',
        password: 'OLDPW',
      );
      expect(base.withUrl('pgsql://u@new/db').password, 'OLDPW');
      expect(base.withUrl('pgsql://u:@new/db').password, '');
      expect(base.withUrl('pgsql://new/db').username, 'olduser');
    },
  );
}
