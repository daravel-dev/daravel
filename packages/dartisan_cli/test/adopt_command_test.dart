import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class _Said implements Stdout {
  _Said(this.text);

  final StringBuffer text;

  @override
  void writeln([Object? object = '']) => text.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  late Directory laravel;
  late Directory daravel;
  late CommandRunner<int> runner;
  final key = Encrypter.generateKey();

  void writeLaravel(String env, {String version = 'v12.70.1'}) {
    File(p.join(laravel.path, 'artisan')).writeAsStringSync('<?php');
    File(p.join(laravel.path, 'composer.lock')).writeAsStringSync(
      '{"packages": [{"name": "laravel/framework", "version": "$version"}]}',
    );
    File(p.join(laravel.path, '.env')).writeAsStringSync(env);
  }

  setUp(() {
    laravel = Directory.systemTemp.createTempSync('adopt_laravel');
    daravel = Directory.systemTemp.createTempSync('adopt_daravel');
    runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(AdoptCommand(root: daravel.path));
  });
  tearDown(() {
    laravel.deleteSync(recursive: true);
    daravel.deleteSync(recursive: true);
  });

  test('a second run keeps the .env from before the first', () async {
    File(p.join(laravel.path, 'database', 'database.sqlite'))
      ..parent.createSync()
      ..createSync();
    writeLaravel('APP_KEY=$key\nDB_CONNECTION=sqlite\n');
    final env = File(p.join(daravel.path, '.env'));
    Map<String, String> before() => {
      for (final file in daravel.listSync().whereType<File>())
        if (p.basename(file.path).startsWith('.env.before-adopt'))
          p.basename(file.path): file.readAsStringSync(),
    };
    const own = 'APP_KEY=base64:of-this-application\n';
    env.writeAsStringSync(own);
    await runner.run(['adopt', laravel.path]);
    expect(env.readAsStringSync(), isNot(own), reason: 'it was written');
    expect(before(), {'.env.before-adopt': own});
    // Nothing new to write, nothing to keep.
    final past = DateTime(2026);
    env.setLastModifiedSync(past);
    final said = StringBuffer();
    await IOOverrides.runZoned(
      () => runner.run(['adopt', laravel.path]),
      stdout: () => _Said(said),
    );
    expect(env.lastModifiedSync(), past, reason: 'it was not written');
    expect('$said', contains('.env not changed'));
    expect('$said', isNot(contains('Wrote')));
    expect(before(), {'.env.before-adopt': own});
    env.writeAsStringSync('APP_KEY=base64:by-hand\n');
    await runner.run(['adopt', laravel.path]);
    expect(before(), {
      '.env.before-adopt': own,
      '.env.before-adopt-2': 'APP_KEY=base64:by-hand\n',
    });
  });

  test('copies the shared settings and reports missing tables', () async {
    Directory(p.join(laravel.path, 'database')).createSync();
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(
            driver: 'sqlite',
            database: p.join(laravel.path, 'database', 'database.sqlite'),
          ),
        },
      ),
    );
    await db.statement('CREATE TABLE users (id INTEGER PRIMARY KEY)');
    await db.closeAll();
    writeLaravel(
      'APP_NAME="My Shop"\nAPP_KEY=$key\nDB_CONNECTION=sqlite\n'
      'DB_PASSWORD="p\$ss word#1"\nBCRYPT_ROUNDS=12\nMAIL_HOST=smtp\n',
    );
    File(p.join(daravel.path, '.env')).writeAsStringSync('APP_NAME=Mine\n');

    expect(await runner.run(['adopt', laravel.path]), 0);

    final env = Env.parse(
      File(p.join(daravel.path, '.env')).readAsStringSync(),
    );
    expect(env['APP_NAME'], 'Mine', reason: 'unrelated keys are kept');
    expect(env['APP_KEY'], key);
    expect(env['DB_PASSWORD'], r'p$ss word#1');
    expect(env['BCRYPT_ROUNDS'], '12');
    expect(env['CACHE_PREFIX'], 'daravel_cache_');
    expect(
      env['DB_DATABASE'],
      p.join(laravel.path, 'database', 'database.sqlite'),
    );
    expect(env.containsKey('MAIL_HOST'), isFalse);
    expect(
      File(p.join(daravel.path, '.env.before-adopt')).readAsStringSync(),
      'APP_NAME=Mine\n',
    );
  });

  test(
    '--check changes nothing; MySQL is adopted, SQL Server is not',
    () async {
      writeLaravel('APP_KEY=$key\nDB_CONNECTION=mysql\nDB_DATABASE=shop\n');
      final check = ['adopt', laravel.path, '--check', '--skip-database'];
      expect(await runner.run(check), 0);
      expect(File(p.join(daravel.path, '.env')).existsSync(), isFalse);
      expect(await runner.run(['adopt', laravel.path, '--skip-database']), 0);
      final env = File(p.join(daravel.path, '.env'));
      expect(Env.parse(env.readAsStringSync())['DB_CONNECTION'], 'mysql');

      env.deleteSync();
      writeLaravel('APP_KEY=$key\nDB_CONNECTION=sqlsrv\n');
      expect(await runner.run(['adopt', laravel.path, '--skip-database']), 1);
      expect(env.existsSync(), isFalse);
    },
  );

  test(
    'a password with a quote and a reference reads back unchanged',
    () async {
      File(p.join(laravel.path, 'database', 'database.sqlite'))
          .createSync(recursive: true);
      writeLaravel(
        'APP_KEY=$key\nDB_CONNECTION=sqlite\nDB_USERNAME=me\n'
        r'''DB_PASSWORD="it's \${DB_USERNAME}"''',
      );
      await runner.run(['adopt', laravel.path]);
      final env = Env.parse(
        File(p.join(daravel.path, '.env')).readAsStringSync(),
      );
      expect(env['DB_PASSWORD'], r"it's ${DB_USERNAME}");
    },
  );

  test('and so does one with a quote and a carriage return', () async {
    writeLaravel(
      'APP_KEY=$key\nDB_CONNECTION=mysql\n'
      r'''DB_PASSWORD="it's a\rb"''',
    );
    await runner.run(['adopt', laravel.path, '--skip-database']);
    final env = Env.parse(
      File(p.join(daravel.path, '.env')).readAsStringSync(),
    );
    expect(env['DB_PASSWORD'], "it's a\rb");
  });

  test('DB_SOCKET is taken over, and one of this project does not win over the '
      'host of Laravel', () async {
    final env = File(p.join(daravel.path, '.env'));
    Future<String?> socket(String settings) async {
      writeLaravel('APP_KEY=$key\nDB_CONNECTION=mysql\n$settings');
      expect(await runner.run(['adopt', laravel.path, '--skip-database']), 0);
      return Env.parse(env.readAsStringSync())['DB_SOCKET'];
    }

    expect(await socket('DB_HOST=db\n'), isNull);
    expect(await socket('DB_SOCKET=/run/mysqld.sock\n'), '/run/mysqld.sock');
    expect(await socket('DB_HOST=db\nDB_SOCKET=\n'), '');
  });

  test('refuses an APP_KEY that is one byte repeated', () async {
    for (final byte in [0, 7]) {
      final same = 'base64:${base64.encode(List<int>.filled(32, byte))}';
      writeLaravel('APP_KEY=$same\nDB_CONNECTION=mysql\nDB_DATABASE=shop\n');
      expect(await runner.run(['adopt', laravel.path, '--skip-database']), 1);
      expect(File(p.join(daravel.path, '.env')).existsSync(), isFalse);
    }
  });

  test('rejects a folder that is not a Laravel project', () async {
    expect(await runner.run(['adopt', laravel.path]), 1);
  });

  group('session format', () {
    void writeSessionConfig(String line) {
      Directory(p.join(laravel.path, 'config')).createSync();
      File(p.join(laravel.path, 'config', 'session.php')).writeAsStringSync(
        '<?php\n\nreturn [\n    // Supported: "json", "php"\n$line\n];\n',
      );
    }

    test('without the key Laravel uses php', () {
      expect(laravelSessionSerialization(laravel.path, const {}), 'php');
      writeSessionConfig("    'lifetime' => 120,");
      expect(laravelSessionSerialization(laravel.path, const {}), 'php');
      writeSessionConfig("    // 'serialization' => 'json',");
      expect(laravelSessionSerialization(laravel.path, const {}), 'php');
    });

    test('the laravel/laravel 13 skeleton uses json', () {
      writeSessionConfig("    'serialization' => 'json',");
      expect(laravelSessionSerialization(laravel.path, const {}), 'json');
    });

    test('env() is resolved from the .env', () {
      writeSessionConfig(
        "    'serialization' => env('SESSION_FORMAT', 'json'),",
      );
      expect(laravelSessionSerialization(laravel.path, const {}), 'json');
      expect(
        laravelSessionSerialization(laravel.path, const {
          'SESSION_FORMAT': 'php',
        }),
        'php',
      );
    });

    test('adopt writes it to the .env', () async {
      writeLaravel(
        'APP_KEY=$key\nDB_CONNECTION=mysql\nDB_DATABASE=shop\n',
        version: 'v13.38.0',
      );
      writeSessionConfig("    'serialization' => 'json',");
      expect(await runner.run(['adopt', laravel.path, '--skip-database']), 0);
      final env = Env.parse(
        File(p.join(daravel.path, '.env')).readAsStringSync(),
      );
      expect(env['SESSION_SERIALIZATION'], 'json');
    });
  });

  test('Laravel 8 to 13 are supported; others are told what to check', () {
    for (final (version, major) in [
      ('8.83.27', 8),
      ('9.52.20', 9),
      ('10.48.29', 10),
      ('11.55.0', 11),
      ('12.70.1', 12),
      ('13.38.0', 13),
    ]) {
      expect(laravelCompatFor(version), major);
      expect(laravelVersionAdvice(version), isNull, reason: version);
    }
    for (final version in ['7.30.6', '14.0.0', 'dev-main']) {
      expect(laravelCompatFor(version), isNull);
      expect(laravelVersionAdvice(version), contains('Laravel 8 to 13'));
    }
  });

  test('adopt keeps the Laravel version for the wire formats', () async {
    writeLaravel(
      'APP_KEY=$key\nDB_CONNECTION=mysql\nDB_DATABASE=shop\n',
      version: 'v8.83.27',
    );
    expect(await runner.run(['adopt', laravel.path, '--skip-database']), 0);
    final env = Env.parse(
      File(p.join(daravel.path, '.env')).readAsStringSync(),
    );
    expect(env['COMPAT_LARAVEL_VERSION'], '8');
    expect(env['SESSION_SERIALIZATION'], 'php');
  });

  test('laravelVersion reads composer.lock', () {
    writeLaravel('', version: 'v11.55.0');
    expect(laravelVersion(laravel.path), '11.55.0');
  });
}
