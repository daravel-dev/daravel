import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:path/path.dart' as p;

import 'generator.dart';
import 'laravel_database.dart';
import 'project_commands.dart';

/// Settings copied from the Laravel `.env` so both applications share the
/// database, the encryption key and the password hashing parameters. The
/// TLS settings of the database and `DB_URL` are not among them: they depend
/// on `config/database.php` too.
const List<String> adoptedEnvKeys = [
  'APP_KEY',
  'APP_PREVIOUS_KEYS',
  'APP_CIPHER',
  'DB_CONNECTION',
  'DB_HOST',
  'DB_PORT',
  'DB_SOCKET',
  'DB_DATABASE',
  'DB_USERNAME',
  'DB_PASSWORD',
  'HASH_DRIVER',
  'BCRYPT_ROUNDS',
  'ARGON_MEMORY',
  'ARGON_THREADS',
  'ARGON_TIME',
];

/// Tables a Laravel application shares with Daravel (Laravel coexistence
/// guide); missing ones are reported, not created.
const List<String> sharedTables = [
  'migrations',
  'users',
  'personal_access_tokens',
  'cache',
  'jobs',
  'failed_jobs',
];

/// The Laravel majors `COMPAT_LARAVEL_VERSION` accepts, or `null` for
/// [version] outside them.
int? laravelCompatFor(String version) {
  final major = int.tryParse(version.split('.').first);
  return major != null && major >= 8 && major <= 13 ? major : null;
}

/// What to check for Laravel [version], or `null` for a supported one.
String? laravelVersionAdvice(String version) =>
    laravelCompatFor(version) != null
    ? null
    : 'Daravel coexists with Laravel 8 to 13 (COMPAT_LARAVEL_VERSION). '
          'Check the coexistence guide for changes in this version.';

/// `session.serialization` of the Laravel project at [laravel]: `json` or
/// `php`, the framework's default when `config/session.php` does not set
/// it (only the laravel/laravel 13 skeleton does, so an application
/// upgraded to 13 can still be on `php`). [env] is its `.env`.
String laravelSessionSerialization(String laravel, Map<String, String> env) {
  final file = File(p.join(laravel, 'config', 'session.php'));
  if (!file.existsSync()) {
    return 'php';
  }
  final match = RegExp(
    r"""^\s*['"]serialization['"]\s*=>\s*"""
    r"""(?:env\(\s*['"](\w+)['"]\s*,\s*)?['"](json|php)['"]""",
    multiLine: true,
  ).firstMatch(file.readAsStringSync());
  if (match == null) {
    return 'php';
  }
  final fromEnv = env[match[1]];
  return fromEnv == 'json' || fromEnv == 'php' ? fromEnv! : match[2]!;
}

/// `adopt <laravel-path> [--check]` — prepares this project to run next to
/// an existing Laravel application on the same database: copies the shared
/// settings from its `.env` and checks that coexistence will work. The
/// Laravel project is only read, never changed.
final class AdoptCommand extends Command<int> {
  /// The `dartisan adopt` command.
  AdoptCommand({this.root}) {
    argParser
      ..addFlag(
        'check',
        negatable: false,
        help: 'Only report; do not change this project\'s .env.',
      )
      ..addFlag(
        'skip-database',
        negatable: false,
        help: 'Do not connect to the database.',
      );
  }

  /// Project root; located from the working directory when `null`.
  final String? root;

  @override
  String get name => 'adopt';

  @override
  String get description =>
      'Share the database and keys of an existing Laravel application.';

  @override
  String get invocation => 'dartisan adopt <laravel-path> [--check]';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.length != 1) {
      usageException('Pass the path of the Laravel project.');
    }
    final laravel = p.normalize(p.absolute(args.rest.single));
    final report = _Report();

    final version = laravelVersion(laravel);
    if (!File(p.join(laravel, 'artisan')).existsSync() || version == null) {
      stderr.writeln(
        'No Laravel project at $laravel (expected artisan and '
        'laravel/framework in composer.lock).',
      );
      return 1;
    }
    if (laravelVersionAdvice(version) case final advice?) {
      report.warn('Laravel $version', advice);
    } else {
      report.ok('Laravel $version');
    }

    final envFile = File(p.join(laravel, '.env'));
    if (!envFile.existsSync()) {
      stderr.writeln('$laravel has no .env file.');
      return 1;
    }
    final source = Env.parse(envFile.readAsStringSync());
    final adopted = <String, String>{
      for (final key in adoptedEnvKeys)
        if ((source[key] ?? '').isNotEmpty) key: source[key]!,
    };
    final projectRoot = root ?? ProjectPaths.locate().root;
    final target = File(p.join(projectRoot, '.env'));
    final own = target.existsSync()
        ? Env.parse(target.readAsStringSync())
        : const <String, String>{};
    if ((own['DB_SOCKET'] ?? '').isNotEmpty) {
      // It would win over the DB_HOST of Laravel.
      adopted['DB_SOCKET'] ??= '';
    }
    final connection = LaravelConnection(
      laravel,
      adopted['DB_CONNECTION'] ?? 'sqlite',
      source,
    );
    final url = connection.url.text;
    final driver = (url == null ? null : serverOfUrl(url)) ?? connection.name;
    if (driver == 'sqlite') {
      final database = adopted['DB_DATABASE'];
      // Laravel's default; relative paths resolve against its root.
      adopted['DB_DATABASE'] = database == null
          ? p.join(laravel, 'database', 'database.sqlite')
          : (p.isAbsolute(database) || database == ':memory:'
                ? database
                : p.normalize(p.join(laravel, database)));
    }
    // Errors and validation messages as this Laravel writes them.
    if (laravelCompatFor(version) case final compat?) {
      adopted['COMPAT_LARAVEL_VERSION'] = '$compat';
    }
    // New sessions must be readable by Laravel too.
    final serialization = laravelSessionSerialization(laravel, source);
    adopted['SESSION_SERIALIZATION'] = serialization;
    report.ok('Session format $serialization');
    // Keep cache values apart: Laravel stores PHP-serialized values.
    final appName = source['APP_NAME'] ?? 'laravel';
    adopted['CACHE_PREFIX'] = 'daravel_cache_';
    // Laravel 12's default: Str::slug(APP_NAME).'-cache-'.
    final laravelPrefix =
        source['CACHE_PREFIX'] ??
        '${appName.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '')}-cache-';
    if (laravelPrefix == 'daravel_cache_') {
      report.warn(
        'Laravel already uses CACHE_PREFIX=daravel_cache_',
        'Pick another prefix for one of the applications.',
      );
    }

    _checkKey(adopted['APP_KEY'], report);
    _checkCipherAndHash(adopted, report);
    if (!connection.isRead) {
      report.warn(
        'config/database.php sets the connection ${connection.name} by PHP '
            'that adopt does not read',
        'Taken over is what the .env of Laravel says of it. Set the rest in '
            'the .env of this project: DB_URL or DB_HOST and the like, '
            'DB_SSLMODE and DB_SSLROOTCERT.',
      );
    } else if (!connection.url.read) {
      report.warn(
        'config/database.php sets url by PHP that adopt does not read',
        'Set DB_URL in the .env of this project to what it comes to. Its '
            'parts win over DB_HOST and the like.',
      );
    }
    if (url != null && serverOfUrl(url) == null) {
      report.warn(
        'Laravel uses DB_URL, and its URL is not taken over',
        'It names no PostgreSQL, MySQL or MariaDB server: set DB_CONNECTION '
            'and DB_DATABASE.',
      );
    }
    if (connection.url == (text: null, read: true) &&
        (own['DB_URL'] ?? '').isNotEmpty) {
      // Its parts would win over the DB_* settings of Laravel.
      adopted['DB_URL'] = '';
      report.note('DB_URL of this .env is emptied: Laravel uses none.');
    }
    const mysqlFamily = {'mysql', 'mariadb'};
    final supported =
        driver == 'sqlite' || driver == 'pgsql' || mysqlFamily.contains(driver);
    if (supported) {
      report.ok(
        mysqlFamily.contains(driver)
            ? 'Database driver $driver (package:daravel_mysql, registered in '
                  'bootstrap/app.dart of new projects)'
            : 'Database driver $driver',
      );
    } else {
      report.fail(
        'Database driver $driver is not supported',
        'Daravel runs on SQLite, PostgreSQL, MySQL and MariaDB.',
      );
    }
    final skipDatabase = args['skip-database'] as bool;
    var prefersTls = false;
    if (supported && driver != 'sqlite') {
      prefersTls = _adoptServer(connection, driver, adopted, own, report);
    }
    var usable = supported;
    if (supported) {
      try {
        _config({...own, ...adopted}, projectRoot);
      } on Object catch (error) {
        usable = false;
        report.fail('The database settings cannot be used', '$error');
      }
    }
    if (usable && !skipDatabase) {
      if (prefersTls) {
        await _resolvePreferred({...own, ...adopted}, projectRoot, (mode) {
          adopted['DB_SSLMODE'] = mode;
        }, report);
      }
      await _checkDatabase(driver, {...own, ...adopted}, projectRoot, report);
    } else if (usable && prefersTls) {
      report.warn(
        'Laravel encrypts the connection when PostgreSQL offers it '
            '(sslmode prefer); Daravel has no such mode',
        'Set DB_SSLMODE=require when the server has TLS, or run adopt '
            'without --skip-database, which finds out.',
      );
    }
    report
      ..note(
        'Queues: give Daravel its own queue names '
        "(Queue.dispatch(job).onQueue('daravel'), queue:work --queue=daravel).",
      )
      ..note(
        'Schema: let one side own migrations (see migrating-from-laravel).',
      );

    if (args['check'] as bool) {
      report.note('--check: .env not changed.');
    } else if (report.failed) {
      report.note('.env not changed because of the failures above.');
    } else {
      final before = target.existsSync() ? target.readAsStringSync() : '';
      var content = before;
      for (final MapEntry(:key, :value) in adopted.entries) {
        content = setEnvValue(content, key, _quote(value));
      }
      if (content == before) {
        report.ok('.env not changed: it has these settings already.');
      } else {
        File? kept;
        if (before.isNotEmpty) {
          // An earlier one stays: it may have the only copy of a key.
          kept = File('${target.path}.before-adopt');
          for (var n = 2; kept!.existsSync(); n++) {
            kept = File('${target.path}.before-adopt-$n');
          }
          kept.writeAsStringSync(before);
        }
        target.writeAsStringSync(content);
        report.ok(
          'Wrote ${adopted.length} setting(s) to .env'
          '${kept == null ? '' : ' (previous file: ${p.basename(kept.path)})'}',
        );
      }
    }
    report.print();
    return report.failed ? 1 : 0;
  }

  void _checkKey(String? key, _Report report) {
    if (key == null) {
      report.fail('APP_KEY is not set in the Laravel .env');
      return;
    }
    try {
      if (Encrypter.fromAppKey(key).key.toSet().length == 1) {
        report.fail(
          'APP_KEY is one byte repeated 32 times, a placeholder',
          'Daravel does not boot with it. Give both applications a new key '
              '(`dartisan key:generate --show`) and list this one in '
              'APP_PREVIOUS_KEYS until the data encrypted with it is '
              'encrypted again.',
        );
        return;
      }
      report.ok('APP_KEY is a valid AES-256 key (shared with Laravel)');
    } on EncryptException catch (error) {
      report.fail('APP_KEY cannot be used', error.message);
    }
  }

  void _checkCipherAndHash(Map<String, String> env, _Report report) {
    final cipher = env['APP_CIPHER'] ?? 'AES-256-CBC';
    try {
      EncryptionCipher.parse(cipher);
      report.ok('Cipher $cipher');
    } on Object {
      report.fail('Cipher $cipher is not supported', 'Use AES-256-CBC or GCM.');
    }
    final hash = env['HASH_DRIVER'] ?? 'bcrypt';
    if (hash == 'bcrypt' || hash == 'argon2id') {
      report.ok('Password hashing $hash');
    } else {
      report.fail(
        'Password hashing $hash is not shared',
        'Daravel verifies bcrypt and argon2id hashes.',
      );
    }
  }

  /// Puts the server settings of [connection] into [adopted]: its URL and
  /// how it uses TLS. True when Laravel leaves TLS to the server (`prefer`).
  bool _adoptServer(
    LaravelConnection connection,
    String driver,
    Map<String, String> adopted,
    Map<String, String> own,
    _Report report,
  ) {
    // What a URL says of whom to trust stands in settings of its own from
    // here on, which the URL of the other application cannot replace.
    final ownUrl = splitTrustOfUrl(own['DB_URL'] ?? '');
    final ownTls = settingsOfTls(ownUrl.tls);
    var query = const <String, String>{};
    if (connection.url.text case final url? when serverOfUrl(url) != null) {
      final split = splitTrustOfUrl(url);
      query = split.tls;
      adopted['DB_CONNECTION'] = driver;
      adopted['DB_URL'] = split.url;
      for (final MapEntry(:key, :value) in split.others.entries) {
        if ((own[key] ?? '').isEmpty) {
          adopted[key] = value;
        }
      }
    } else {
      adopted.putIfAbsent('DB_DATABASE', () => 'laravel');
    }
    if (ownTls.isNotEmpty || ownUrl.others.isNotEmpty) {
      adopted.putIfAbsent('DB_URL', () => ownUrl.url);
    }
    for (final MapEntry(:key, :value) in ownUrl.others.entries) {
      adopted[key] = value;
      report.note('$key=$value: moved here from the DB_URL of this .env.');
    }
    final mine = {
      for (final key in {...LaravelDatabaseTls.keys, 'MYSQL_ATTR_SSL_CA'})
        if ((ownTls[key] ?? own[key] ?? '').isNotEmpty)
          key: ownTls[key] ?? own[key]!,
    };
    final tls = LaravelDatabaseTls(connection, driver, query: query, own: mine);
    final strictness = LaravelDatabaseTls.strictnessOf(mine, driver);
    final laravel = tls.prefers
        ? 1
        : LaravelDatabaseTls.strictnessOf(tls.settings, driver);
    // Where Laravel's mode is not known, any that this project names stays.
    final stays = tls.isKnown
        ? strictness > laravel
        : strictness == 3 || mine.containsKey('DB_SSLMODE');
    if (!stays || !tls.isKnown) {
      for (final (title, detail) in tls.warnings) {
        report.warn(title, detail);
      }
    }
    if (ownUrl.tls.isNotEmpty) {
      final what = ownUrl.tls.entries
          .map((e) => '${e.key}=${e.value}')
          .join(', ');
      report.note(
        stays
            ? '$what of its DB_URL: now DB_SSL* settings of this .env.'
            : '$what of its DB_URL gave way to the DB_SSL* settings of '
                  'Laravel, which are no weaker.',
      );
    }
    if (stays) {
      adopted.addAll(ownTls);
      final what = mine.entries
          .where((e) => e.key != 'DB_SSLCERT' && e.key != 'DB_SSLKEY')
          .map((e) => '${e.key}=${e.value}')
          .join(', ');
      report.note(
        'TLS to the database: $what of this .env '
        'stays${tls.isKnown ? ', it is stricter than Laravel' : ''}.',
      );
      return false;
    }
    adopted.addAll(tls.settings);
    for (final key in LaravelDatabaseTls.keys) {
      if (mine.containsKey(key) && !tls.settings.containsKey(key)) {
        adopted[key] = '';
      }
    }
    if (laravel > 1) {
      report.ok(
        'TLS to the database: DB_SSLMODE=${tls.settings['DB_SSLMODE']}',
      );
    }
    // A Unix socket has no TLS.
    return tls.prefers && !(adopted['DB_HOST'] ?? '').startsWith('/');
  }

  /// Does what libpq does for `prefer`, once: TLS when the server of [env]
  /// takes it, else none. [use] gets the `DB_SSLMODE`.
  Future<void> _resolvePreferred(
    Map<String, String> env,
    String projectRoot,
    void Function(String mode) use,
    _Report report,
  ) async {
    Object? refused;
    for (final mode in const ['require', 'disable']) {
      final manager = _manager({...env, 'DB_SSLMODE': mode}, projectRoot);
      try {
        await manager.select('SELECT 1');
        if (mode == 'require') {
          use(mode);
          report.ok('TLS to the database: the server has it, DB_SSLMODE=$mode');
          return;
        }
        use(mode);
        final Object? offered;
        try {
          offered = (await manager.select('SHOW ssl')).single.values.single;
        } on Object {
          return; // A pooler that does not know it.
        }
        if (offered == 'on') {
          report.warn(
            'The database server has TLS, but Daravel could not use it: the '
                'connection is not encrypted (DB_SSLMODE=disable)',
            'Laravel may encrypt it (sslmode prefer). $refused',
          );
        }
        return;
      } on Object catch (error) {
        refused = error;
      } finally {
        await manager.closeAll();
      }
    }
  }

  DatabaseConfig _config(Map<String, String> env, String projectRoot) =>
      DatabaseConfig.fromEnv(
        Env.fromMap({...env, 'DB_POOL_SIZE': '1'}),
        basePath: projectRoot,
      );

  /// The database as the application with [env] opens it, with one
  /// connection.
  DatabaseManager _manager(Map<String, String> env, String projectRoot) =>
      DatabaseManager(
        _config(env, projectRoot),
        drivers: const {
          'mysql': MySqlDriver.fromConfig,
          'mariadb': MySqlDriver.fromConfig,
        },
      );

  Future<void> _checkDatabase(
    String driver,
    Map<String, String> env,
    String projectRoot,
    _Report report,
  ) async {
    final manager = _manager(env, projectRoot);
    try {
      if (driver == 'sqlite' && !File(env['DB_DATABASE']!).existsSync()) {
        report.fail('SQLite database not found', env['DB_DATABASE']);
        return;
      }
      final schema = SchemaBuilder(await manager.executor());
      final missing = <String>[
        for (final table in sharedTables)
          if (!await schema.hasTable(table)) table,
      ];
      if (missing.isEmpty) {
        report.ok('Database reachable; shared tables present');
      } else {
        report.warn(
          'Database reachable; missing: ${missing.join(', ')}',
          'Create them from Laravel (php artisan migrate, install:api, '
              'queue:table, cache:table) so both sides use one schema.',
        );
      }
    } catch (error) {
      report.fail('Database unreachable', '$error');
    } finally {
      await manager.closeAll();
    }
  }

  /// Quotes [value] for a `.env` file so it reads back unchanged: single
  /// quotes when possible (no `$` expansion), double quotes otherwise.
  static String _quote(String value) {
    if (!RegExp(r'''[\s#"'\\$]''').hasMatch(value)) {
      return value;
    }
    if (!value.contains(RegExp(r"['\r\n]"))) {
      return "'$value'";
    }
    return '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll(r'$', r'\$').replaceAll('\n', r'\n').replaceAll('\r', r'\r')}"';
  }
}

/// The `laravel/framework` version of the project at [root], from
/// `composer.lock` (or `null` when it is not a Laravel project).
String? laravelVersion(String root) {
  final lock = File(p.join(root, 'composer.lock'));
  if (!lock.existsSync()) {
    return null;
  }
  final match = RegExp(
    r'"name":\s*"laravel/framework",\s*"version":\s*"v?([^"]+)"',
  ).firstMatch(lock.readAsStringSync());
  return match?.group(1);
}

final class _Report {
  final List<DoctorCheck> _checks = [];
  final List<String> _notes = [];

  bool get failed => _checks.any((c) => c.status == CheckStatus.error);

  void ok(String title) => _checks.add(DoctorCheck(CheckStatus.ok, title));

  void warn(String title, [String? detail]) =>
      _checks.add(DoctorCheck(CheckStatus.warning, title, detail));

  void fail(String title, [String? detail]) =>
      _checks.add(DoctorCheck(CheckStatus.error, title, detail));

  void note(String text) => _notes.add(text);

  void print() {
    for (final check in _checks) {
      stdout.writeln(
        '${check.symbol} ${check.title}'
        '${check.detail == null ? '' : '\n         ${check.detail}'}',
      );
    }
    for (final note in _notes) {
      stdout.writeln('  - $note');
    }
  }
}
