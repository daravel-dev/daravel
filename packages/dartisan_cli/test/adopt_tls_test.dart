// `dartisan adopt`: the connection it writes is encrypted and checked as the
// Laravel application's.
import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Standard output as a string, for [IOOverrides].
final class _Out implements Stdout {
  final StringBuffer text = StringBuffer();
  @override
  void writeln([Object? object = '']) => text.writeln(object);
  @override
  void write(Object? object) => text.write(object);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  late Directory laravel;
  late Directory daravel;
  late String ca;
  final key = Encrypter.generateKey();

  setUp(() {
    laravel = Directory.systemTemp.createTempSync('adopt_tls_laravel');
    daravel = Directory.systemTemp.createTempSync('adopt_tls_daravel');
    ca = p.join(laravel.path, 'storage', 'ca.pem');
    File(ca)
      ..createSync(recursive: true)
      ..writeAsStringSync('a CA');
    File(p.join(laravel.path, 'artisan')).writeAsStringSync('<?php');
    File(p.join(laravel.path, 'composer.lock')).writeAsStringSync(
      '{"packages": [{"name": "laravel/framework", "version": "v12.70.1"}]}',
    );
  });
  tearDown(() {
    laravel.deleteSync(recursive: true);
    daravel.deleteSync(recursive: true);
  });

  /// `config/database.php` with [lines] in the block of [connection].
  void config(String connection, String lines) {
    File(p.join(laravel.path, 'config', 'database.php'))
      ..createSync(recursive: true)
      ..writeAsStringSync('''
<?php

return [
    'default' => env('DB_CONNECTION', 'sqlite'),
    'connections' => [
        'other' => [
            'driver' => 'x',
            'sslmode' => 'disable', // it's not this one ]
            'url' => env('OTHER_URL'),
        ],
        '$connection' => [
            'driver' => '$connection',
            'search_path' => 'public',
            $lines
        ],
        'last' => ['sslmode' => 'disable'],
    ],
];
''');
  }

  /// Runs adopt; what it printed, its code and the connection of the
  /// application that reads the `.env` it wrote.
  Future<({int code, String out, Map<String, String> env, ConnectionConfig db})>
  adopt(String laravelEnv, {String own = '', bool skipDatabase = true}) async {
    File(p.join(laravel.path, '.env'))
        .writeAsStringSync('APP_KEY=$key\n$laravelEnv');
    final target = File(p.join(daravel.path, '.env'))..writeAsStringSync(own);
    // ignore: close_sinks
    final out = _Out();
    final code = await IOOverrides.runZoned(
      () =>
          (CommandRunner<int>(
            'dartisan',
            'test',
          )..addCommand(AdoptCommand(root: daravel.path))).run([
            'adopt',
            laravel.path,
            if (skipDatabase) '--skip-database',
          ]),
      stdout: () => out,
    );
    final env = Env.parse(target.readAsStringSync());
    final config = DatabaseConfig.fromEnv(
      Env.fromMap(env),
      basePath: daravel.path,
    );
    return (
      code: code!,
      out: '${out.text}',
      env: env,
      db: config.connections[config.defaultConnection]!,
    );
  }

  /// What the MySQL driver does with [db]: `none`, `encrypted` or
  /// `verified against <ca>`.
  String mysqlTls(ConnectionConfig db) {
    final driver = MySqlDriver.fromConfig('mysql', db);
    return !driver.secure
        ? 'none'
        : driver.verifyServerCertificate
        ? 'verified against ${driver.sslCa}'
        : 'encrypted';
  }

  const mysql = 'DB_CONNECTION=mysql\nDB_HOST=db.internal\nDB_DATABASE=shop\n';
  const pgsql = 'DB_CONNECTION=pgsql\nDB_HOST=db.internal\nDB_DATABASE=shop\n';

  group('MySQL and MariaDB', () {
    test('the CA of MYSQL_ATTR_SSL_CA checks the server here too', () async {
      final result = await adopt('${mysql}MYSQL_ATTR_SSL_CA=$ca\n');
      expect(result.code, 0);
      expect(mysqlTls(result.db), 'verified against $ca');
    });

    test('also when this .env had TLS off and another CA', () async {
      final result = await adopt(
        '${mysql}MYSQL_ATTR_SSL_CA=$ca\n',
        own: 'DB_SSLMODE=disable\nDB_SSLROOTCERT=/old/ca.pem\n',
      );
      expect(mysqlTls(result.db), 'verified against $ca');
    });

    test('a relative path is one of the Laravel project', () async {
      final result = await adopt('${mysql}MYSQL_ATTR_SSL_CA=storage/ca.pem\n');
      expect(mysqlTls(result.db), 'verified against $ca');
    });

    for (final (name, line) in [
      ('another variable', "Mysql::ATTR_SSL_CA => env('SHOP_CA'),"),
      ('a path', "PDO::MYSQL_ATTR_SSL_CA => 'storage/ca.pem',"),
      (
        'the option of two PHP versions',
        '(PHP_VERSION_ID >= 80500 ? Mysql::ATTR_SSL_CA : '
            "PDO::MYSQL_ATTR_SSL_CA) => env('NONE', 'storage/ca.pem'),",
      ),
    ]) {
      test('config/database.php names it by $name', () async {
        config('mysql', "'options' => array_filter([\n$line\n]),");
        final result = await adopt('${mysql}SHOP_CA=$ca\n');
        expect(mysqlTls(result.db), 'verified against $ca');
      });
    }

    test('a commented option is none', () async {
      config(
        'mysql',
        "'options' => [ // PDO::MYSQL_ATTR_SSL_CA => '/a/ca.pem',\n],",
      );
      expect(mysqlTls((await adopt(mysql)).db), 'none');
    });

    test('no CA: no TLS, as in Laravel, and nothing is said', () async {
      config(
        'mysql',
        "'options' => [Mysql::ATTR_SSL_CA => env('MYSQL_ATTR_SSL_CA')],",
      );
      final result = await adopt(mysql);
      expect(mysqlTls(result.db), 'none');
      expect(result.out, isNot(contains('TLS')));
    });

    test('a CA that adopt cannot read out is asked for, and the server is '
        'checked anyway', () async {
      config(
        'mysql',
        r"'options' => [PDO::MYSQL_ATTR_SSL_CA => Tls::ca($region)],",
      );
      final result = await adopt(mysql);
      expect(mysqlTls(result.db), 'verified against null');
      expect(result.out, contains('Set DB_SSLROOTCERT'));
    });

    test('a CA file that is not on this machine is named', () async {
      // Of a folder that is there: Windows gives a path without a drive one.
      final missing = p.join(laravel.path, 'none', 'ca.pem');
      final result = await adopt('${mysql}MYSQL_ATTR_SSL_CA=$missing\n');
      expect(mysqlTls(result.db), 'verified against $missing');
      expect(result.out, contains(missing));
      expect(result.out, contains('not on this machine'));
    });

    test('a certificate Laravel does not check: encrypted, and said', () async {
      config(
        'mysql',
        "'options' => [PDO::MYSQL_ATTR_SSL_CA => env('MYSQL_ATTR_SSL_CA'),\n"
            'PDO::MYSQL_ATTR_SSL_VERIFY_SERVER_CERT => false],',
      );
      final result = await adopt('${mysql}MYSQL_ATTR_SSL_CA=$ca\n');
      expect(mysqlTls(result.db), 'encrypted');
      expect(result.out, contains('DB_SSLMODE=verify-full'));
    });

    test('array_filter drops that false, and PDO checks', () async {
      config(
        'mysql',
        "'options' => array_filter([PDO::MYSQL_ATTR_SSL_CA => '$ca',\n"
            'PDO::MYSQL_ATTR_SSL_VERIFY_SERVER_CERT => false]),',
      );
      expect(mysqlTls((await adopt(mysql)).db), 'verified against $ca');
    });

    test('a client certificate is not supported, and said', () async {
      config('mysql', "'options' => [PDO::MYSQL_ATTR_SSL_CERT => '/c.pem'],");
      final result = await adopt(mysql);
      expect(result.out, contains('client certificate'));
      expect(mysqlTls(result.db), 'verified against null');
    });
  });

  group('PostgreSQL', () {
    test('sslmode and the files of config/database.php', () async {
      config(
        'pgsql',
        "'sslmode' => 'verify-full',\n"
            "'sslrootcert' => 'storage/ca.pem',\n"
            "'sslcert' => env('NONE', '../storage/ca.pem'),\n"
            "'sslkey' => env('PG_KEY'),",
      );
      final result = await adopt('${pgsql}PG_KEY=storage/ca.pem\n');
      expect(result.db.options, containsPair('sslmode', 'verify-full'));
      expect(result.db.options, containsPair('sslrootcert', ca));
      expect(result.db.options, containsPair('sslcert', ca));
      expect(result.db.options, containsPair('sslkey', ca));
    });

    test('the stricter of the .env and config/database.php', () async {
      config('pgsql', "'sslmode' => 'require',");
      for (final (env, mode) in [
        ('', 'require'),
        ('DB_SSLMODE=prefer\n', 'require'),
        ('DB_SSLMODE=verify-full\n', 'verify-full'),
      ]) {
        final result = await adopt('$pgsql$env');
        expect(result.db.options['sslmode'], mode, reason: env);
      }
    });

    test('require with a CA checks it, as libpq does', () async {
      final result = await adopt(
        '${pgsql}DB_SSLMODE=require\nDB_SSLROOTCERT=$ca\n',
      );
      expect(result.db.options, containsPair('sslmode', 'verify-full'));
      expect(result.db.options, containsPair('sslrootcert', ca));
    });

    test("Laravel's default (prefer) is not dropped without a word", () async {
      final result = await adopt(pgsql);
      expect(result.out, contains('DB_SSLMODE=require'));
      expect(
        PostgresDriver.sslModeFor(result.db).mode,
        PostgresSslMode.disable,
      );
    });

    test('a stricter mode of this .env stays', () async {
      final result = await adopt(
        '${pgsql}DB_SSLMODE=require\n',
        own: 'DB_SSLMODE=verify-full\nDB_SSLROOTCERT=/own/ca.pem\n',
      );
      expect(result.db.options, containsPair('sslmode', 'verify-full'));
      expect(result.db.options, containsPair('sslrootcert', '/own/ca.pem'));
    });

    test(
      'a CA file set here, as adopt asks, outlives the next adopt',
      () async {
        final own = p.join(daravel.path, 'own-ca.pem');
        File(own).writeAsStringSync('the CA, here');
        for (final laravelEnv in [
          // Not on this machine.
          '${pgsql}DB_SSLMODE=verify-full\nDB_SSLROOTCERT=/none/ca.pem\n',
          // libpq's own ~/.postgresql/root.crt.
          '${pgsql}DB_SSLMODE=verify-full\n',
          '${mysql}MYSQL_ATTR_SSL_CA=/none/ca.pem\n',
        ]) {
          final result = await adopt(
            laravelEnv,
            own: 'DB_SSLMODE=verify-full\nDB_SSLROOTCERT=$own\n',
          );
          expect(
            result.db.options,
            allOf(
              containsPair('sslmode', 'verify-full'),
              containsPair('sslrootcert', own),
            ),
            reason: laravelEnv,
          );
          expect(result.out, isNot(contains('DB_SSLROOTCERT')));
        }
      },
    );

    test('a CA alone in this .env is a stricter mode too', () async {
      final result = await adopt(pgsql, own: 'DB_SSLROOTCERT=/own/ca.pem\n');
      expect(
        PostgresDriver.sslModeFor(result.db).mode,
        PostgresSslMode.verifyFull,
      );
    });
  });

  group('DB_URL', () {
    test('is taken over, with its TLS settings', () async {
      final result = await adopt(
        'DB_CONNECTION=pgsql\n'
        'DB_URL=postgres://app:p%40ss@db.internal:5433/shop'
        '?sslmode=verify-ca&sslrootcert=storage/ca.pem&connect_timeout=5\n',
      );
      expect(result.db.driver, 'pgsql');
      expect(result.db.host, 'db.internal');
      expect(result.db.port, 5433);
      expect(result.db.password, 'p@ss');
      expect(result.db.options, containsPair('sslmode', 'verify-full'));
      expect(result.db.options, containsPair('sslrootcert', ca));
      expect(result.db.options, containsPair('connect_timeout', 5));
    });

    test('under the name config/database.php reads', () async {
      config(
        'mysql',
        "'url' => env('DATABASE_URL'),\n"
            "'options' => extension_loaded('pdo_mysql') ? array_filter([\n"
            "PDO::MYSQL_ATTR_SSL_CA => env('MYSQL_ATTR_SSL_CA'),\n]) : [],",
      );
      final result = await adopt(
        'DB_CONNECTION=mysql\nDATABASE_URL=mysql://app@db.internal/shop\n'
        'MYSQL_ATTR_SSL_CA=$ca\n',
      );
      expect(result.db.host, 'db.internal');
      expect(mysqlTls(result.db), 'verified against $ca');
    });

    test('one this .env had does not win over Laravel', () async {
      final result = await adopt(
        mysql,
        own: 'DB_URL=mysql://app@elsewhere/other\n',
      );
      expect(result.db.host, 'db.internal');
    });
  });

  test("the options as Laravel's own files write them", () async {
    const value = r'fn ($value) => $value !== null';
    for (final (version, options) in [
      (
        '12',
        '(PHP_VERSION_ID >= 80500 ? Mysql::ATTR_SSL_CA : '
            'PDO::MYSQL_ATTR_SSL_CA) => '
            "env('MYSQL_ATTR_SSL_CA'),\n], $value",
      ),
      (
        '13',
        "Mysql::ATTR_SSL_CA => env('MYSQL_ATTR_SSL_CA'),\n"
            "] + (defined(Mysql::class.'::ATTR_SSL_VERIFY_SERVER_CERT') ? [\n"
            'Mysql::ATTR_SSL_VERIFY_SERVER_CERT => '
            "env('MYSQL_ATTR_SSL_VERIFY_SERVER_CERT'),\n] : []), $value",
      ),
    ]) {
      config(
        'mysql',
        "'options' => extension_loaded('pdo_mysql') ? array_filter([\n"
            '$options) : [],',
      );
      const verify = 'MYSQL_ATTR_SSL_VERIFY_SERVER_CERT';
      for (final (env, tls) in [
        ('', 'none'),
        ('MYSQL_ATTR_SSL_CA=$ca\n', 'verified against $ca'),
        ('MYSQL_ATTR_SSL_CA=$ca\n$verify=null\n', 'verified against $ca'),
        ('MYSQL_ATTR_SSL_CA=$ca\n$verify=true\n', 'verified against $ca'),
        // The filter drops null alone, so false reaches PDO.
        (
          'MYSQL_ATTR_SSL_CA=$ca\n$verify=false\n',
          version == '13' ? 'encrypted' : 'verified against $ca',
        ),
      ]) {
        final result = await adopt('$mysql$env');
        expect(mysqlTls(result.db), tls, reason: '$version $env');
        expect(result.out, isNot(contains('does not read')));
      }
    }
  });

  test('a config/database.php that is not UTF-8 is not read', () async {
    config('pgsql', '// x');
    final file = File(p.join(laravel.path, 'config', 'database.php'));
    file.writeAsBytesSync([...file.readAsBytesSync(), 0x2f, 0x2f, 0xfc]);
    final result = await adopt(pgsql);
    expect(result.db.options['sslmode'], 'verify-full');
    expect(result.out, contains('does not read'));
  });

  test(
    'how the DB_URL of this project treats the key of a MySQL server stays',
    () async {
      for (final laravelEnv in [
        mysql,
        'DB_CONNECTION=mysql\nDB_URL=mysql://app@db.internal/shop\n',
      ]) {
        final result = await adopt(
          laravelEnv,
          own:
              'DB_URL=mysql://app@x/y?public_key_retrieval=false'
              '&server_public_key=/pin.pem\n',
        );
        expect(result.db.host, 'db.internal');
        expect(result.db.options['server_public_key'], '/pin.pem');
        expect('${result.db.options['public_key_retrieval']}', 'false');
        expect(result.out, contains('DB_MYSQL_SERVER_PUBLIC_KEY'));
      }
    },
  );

  group('PHP that is not read is named, and never taken for none', () {
    /// Neither weaker than `verify-full` nor silent.
    void expectAsked(
      ({int code, String out, Map<String, String> env, ConnectionConfig db}) it,
      String reason,
    ) {
      expect(it.db.options['sslmode'], 'verify-full', reason: reason);
      expect(it.out, contains('does not read'), reason: reason);
      expect(it.out, isNot(contains('hunter2')), reason: reason);
    }

    for (final value in [
      "env('MYSQL_ATTR_SSL_CA') ?: '/etc/ssl/ca.pem'",
      "env('MYSQL_ATTR_SSL_CA') ?? '/etc/ssl/ca.pem'",
      "env('DIR', '/etc/ssl') . '/ca.pem'",
      "(string) env('MYSQL_ATTR_SSL_CA')",
      "env('A', env('B'))",
      r"env('A', $ca)",
      "base_path('ca.pem')",
      r'"$dir/ca.pem"',
      r'$ca',
    ]) {
      test('MYSQL_ATTR_SSL_CA => $value', () async {
        for (final set in ['', 'MYSQL_ATTR_SSL_CA=storage/ca.pem\n']) {
          config(
            'mysql',
            "'options' => extension_loaded('pdo_mysql') ? array_filter([\n"
                'PDO::MYSQL_ATTR_SSL_CA => $value,\n]) : [],',
          );
          final result = await adopt('$mysql$set');
          expectAsked(result, set);
          expect(result.db.options['sslrootcert'], isNull, reason: set);
          expect(result.out, contains('DB_SSLROOTCERT'));
        }
      });
    }

    for (final options in [
      r'$options',
      'Tls::options()',
      "array_merge([], ['a' => 1])",
      r'[...$options]',
      r'[PDO::ATTR_TIMEOUT => 5] + $options',
      "[1009 => '/ca.pem']",
      "[Shop::CA => '/ca.pem']",
      "array_filter([PDO::ATTR_TIMEOUT => 5]) ?: [Mysql::ATTR_SSL_CA => 'x']",
      r'array_filter([PDO::ATTR_TIMEOUT => 5], $keep)',
      "extension_loaded('pdo_mysql') ? [] : [Mysql::ATTR_SSL_CA => '/ca']",
      r'!$tls ? [] : [Mysql::ATTR_SSL_CA => "/ca"]',
    ]) {
      test("'options' => $options", () async {
        config('mysql', "'options' => $options,");
        expectAsked(await adopt(mysql), options);
      });
    }

    test('whether the certificate is checked', () async {
      for (final verify in [
        "filter_var(env('X', true), FILTER_VALIDATE_BOOLEAN)",
        "(bool) env('X', true)",
        "'false'",
        "env('X', 'false')",
      ]) {
        config(
          'mysql',
          "'options' => [PDO::MYSQL_ATTR_SSL_CA => '$ca',\n"
              'PDO::MYSQL_ATTR_SSL_VERIFY_SERVER_CERT => $verify],',
        );
        expect(
          mysqlTls((await adopt(mysql)).db),
          'verified against $ca',
          reason: verify,
        );
      }
    });

    test('sslmode', () async {
      for (final mode in [
        "env('DB_SSLMODE') ?: 'verify-full'",
        "env('DB_SSLMODE') ?? 'verify-full'",
        "env('A', 'verify') . '-full'",
        r'$mode',
        "'verfy-full'",
      ]) {
        for (final set in ['', 'DB_SSLMODE=require\n']) {
          config('pgsql', "'sslmode' => $mode,");
          final result = await adopt('$pgsql$set');
          expectAsked(result, '$mode $set');
          expect(result.out, contains('sslmode'));
        }
      }
    });

    test('a connection that is no plain array', () async {
      String file(String connections, [String before = '']) =>
          '<?php\n$before\nreturn [\n'
          "'connections' => $connections,\n];\n";
      for (final php in [
        file(r"['pgsql' => $pgsql]"),
        file("['pgsql' => array_merge(\$base, ['password' => 'hunter2'])]"),
        file("['pgsql' => ['driver' => 'pgsql', ...\$base]]"),
        file("['pgsql' => ['driver' => 'pgsql', KEY => 'verify-full']]"),
        file("['pgsql' => ['driver' => 'pgsql'] + \$base]"),
        file("['pgsql' => ['write' => ['sslmode' => 'verify-full']]]"),
        file("['pgsql' => ['read' => \$read]]"),
        file("[...\$all, 'pgsql' => ['driver' => 'pgsql']]"),
        file(r'$connections'),
        "<?php\nreturn array_merge(\$a, ['connections' => []]);\n",
        file('[]', "if (X) { return ['connections' => \$tls]; }"),
        file(
          "['pgsql' => ['sslmode' => 'disable']]",
          r'$x = <<<A'
              '\nx\nA;',
        ),
        '<?php\nreturn [\'connections\' => [',
      ]) {
        File(p.join(laravel.path, 'config', 'database.php'))
          ..createSync(recursive: true)
          ..writeAsStringSync(php);
        expectAsked(await adopt(pgsql), php);
      }
    });

    test('url, whose value may hold a password', () async {
      config(
        'pgsql',
        "'url' => env('DATABASE_URL') ?: 'pgsql://a:hunter2@h/db',",
      );
      final result = await adopt(
        '${pgsql}DATABASE_URL=pgsql://app@db/shop?sslmode=verify-full\n',
        own: 'DB_URL=pgsql://app@mine/shop\n',
      );
      expectAsked(result, 'url');
      expect(result.out, contains('DB_URL'));
      expect(result.db.host, 'mine', reason: 'Laravel may have one');
    });

    test('url on MySQL', () async {
      config(
        'mysql',
        "'url' => env('DATABASE_URL') ?: env('DB_URL'),\n"
            "'options' => [],",
      );
      expectAsked(await adopt(mysql), 'url');
    });

    test('the DB_URL in the .env of a connection that is not read brings '
        'no mode of its own', () async {
      config('pgsql', '...\$base,');
      expectAsked(
        await adopt(
          'DB_CONNECTION=pgsql\n'
          'DB_URL=pgsql://app@db.internal/shop?sslmode=disable\n',
        ),
        'DB_URL',
      );
    });

    test(
      'a check of the certificate alone turns no TLS on, as in PDO',
      () async {
        config(
          'mysql',
          "'options' => [PDO::MYSQL_ATTR_SSL_CA => env('MYSQL_ATTR_SSL_CA'),\n"
              'PDO::MYSQL_ATTR_SSL_VERIFY_SERVER_CERT => true],',
        );
        expect(mysqlTls((await adopt(mysql)).db), 'none');
      },
    );

    test('what this project says of it stays, and is named', () async {
      config('pgsql', r"'sslmode' => $mode,");
      final result = await adopt(pgsql, own: 'DB_SSLMODE=require\n');
      expect(result.db.options['sslmode'], 'require');
      expect(result.out, contains('does not read'));
      expect(result.out, contains('DB_SSLMODE=require'));

      final byCa = await adopt(pgsql, own: 'DB_SSLROOTCERT=$ca\n');
      expect(byCa.db.options, containsPair('sslrootcert', ca));
      expect(byCa.out, contains('DB_SSLROOTCERT=$ca of this .env'));
    });
  });

  group('TLS in the DB_URL of this project', () {
    test('stays when it is stricter than Laravel, as settings', () async {
      for (final laravelEnv in [
        pgsql,
        'DB_CONNECTION=pgsql\nDB_URL=pgsql://app@db.internal/shop\n',
      ]) {
        final result = await adopt(
          laravelEnv,
          own:
              'DB_URL=pgsql://app@x/y?sslmode=verify-full&sslrootcert=/o.pem\n',
        );
        expect(result.db.host, 'db.internal');
        expect(result.db.options, containsPair('sslmode', 'verify-full'));
        expect(result.db.options, containsPair('sslrootcert', '/o.pem'));
        expect(
          result.out,
          allOf(contains('sslmode=verify-full'), contains('of its DB_URL')),
        );
      }
    });

    test(
      'gives way to one of Laravel that is no weaker, and it is said',
      () async {
        final result = await adopt(
          '${pgsql}DB_SSLMODE=verify-full\nDB_SSLROOTCERT=$ca\n',
          own: 'DB_URL=pgsql://app@x/y?sslmode=require\n',
        );
        expect(result.db.options, containsPair('sslmode', 'verify-full'));
        expect(result.db.options, containsPair('sslrootcert', ca));
        expect(result.out, contains('sslmode=require of its DB_URL'));
      },
    );
  });

  test('a DB_URL that cannot be decoded is reported, not thrown', () async {
    for (final url in [
      'postgres://app:hunter2%FF@h/db',
      'postgres://app@h/db?sslmode=%FF',
    ]) {
      for (final skipDatabase in [true, false]) {
        final result = await adopt(
          'DB_CONNECTION=pgsql\nDB_URL=$url\n',
          skipDatabase: skipDatabase,
        );
        expect(result.code, 1, reason: url);
        expect(result.out, contains('database settings cannot be used'));
        expect(result.out, isNot(contains('hunter2')));
        expect(result.env, isEmpty);
      }
    }
  });

  // DARAVEL_TEST_ADOPT_MYSQL and DARAVEL_TEST_ADOPT_PG: a MySQL or MariaDB
  // and a PostgreSQL server with TLS (user:password@host:port/database);
  // DARAVEL_TEST_ADOPT_CA: the CA of their certificates.
  final servers = {
    for (final driver in ['mysql', 'pgsql'])
      driver:
          Platform.environment[driver == 'mysql'
              ? 'DARAVEL_TEST_ADOPT_MYSQL'
              : 'DARAVEL_TEST_ADOPT_PG'] ??
          '',
  };
  final serverCa = Platform.environment['DARAVEL_TEST_ADOPT_CA'] ?? '';

  String envOf(String driver) {
    final uri = Uri.parse('x://${servers[driver]}');
    final user = uri.userInfo.split(':');
    return 'DB_CONNECTION=$driver\nDB_HOST=${uri.host}\nDB_PORT=${uri.port}\n'
        'DB_DATABASE=${uri.pathSegments.first}\nDB_USERNAME=${user.first}\n'
        'DB_PASSWORD=${user.last}\n';
  }

  test('the check connects as the application will (MySQL, MariaDB)', () async {
    final good = await adopt(
      '${envOf('mysql')}MYSQL_ATTR_SSL_CA=$serverCa\n',
      skipDatabase: false,
    );
    expect(good.out, contains('Database reachable'));
    expect(good.code, 0);

    // A CA that did not sign the certificate.
    final other = p.join(p.dirname(serverCa), 'other-ca.pem');
    final bad = await adopt(
      '${envOf('mysql')}MYSQL_ATTR_SSL_CA=$other\n',
      skipDatabase: false,
    );
    expect(bad.code, 1);
    expect(bad.out, contains('Database unreachable'));
    expect(bad.env, isEmpty);
  }, skip: servers['mysql']!.isEmpty || serverCa.isEmpty);

  test('prefer becomes require where the server has TLS', () async {
    final result = await adopt(envOf('pgsql'), skipDatabase: false);
    expect(result.out, contains('Database reachable'));
    expect(result.env['DB_SSLMODE'], 'require');
  }, skip: servers['pgsql']!.isEmpty);

  test('prefer becomes disable where TLS cannot be had, and a server that has '
      'it is named', () async {
    final uri = Uri.parse('x://${servers['pgsql']}');
    // A pooler without TLS in front of the server: it answers no.
    final pooler = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(pooler.close);
    pooler.listen((client) {
      Socket? server;
      Future<void> last = Future.value();
      client.done.ignore();
      client.listen(
        (bytes) => last = last.then((_) async {
          if (server == null && bytes.length == 8) {
            client.add([0x4e]);
            return;
          }
          if (server == null) {
            // ignore: close_sinks (destroyed with the client)
            final opened = server = await Socket.connect(uri.host, uri.port);
            opened.done.ignore();
            opened.listen(client.add, onError: (_) {}, onDone: client.destroy);
          }
          server!.add(bytes);
        }),
        onError: (_) {},
        onDone: () => last.whenComplete(() => server?.destroy()),
      );
    });
    final result = await adopt(
      envOf('pgsql')
          .replaceFirst('DB_HOST=${uri.host}', 'DB_HOST=127.0.0.1')
          .replaceFirst('DB_PORT=${uri.port}', 'DB_PORT=${pooler.port}'),
      skipDatabase: false,
    );
    expect(result.out, contains('Database reachable'));
    expect(result.env['DB_SSLMODE'], 'disable');
    expect(result.out, contains('The database server has TLS'));
  }, skip: servers['pgsql']!.isEmpty);
}
