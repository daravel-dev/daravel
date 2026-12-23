import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show daravelVersion;
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The `bootstrap/app.dart` of a new `api` project.
Map<String, String> _newFiles() => newProjectFiles(
  package: 'shop',
  appName: 'Shop',
  source: const PubHostedSource(),
  appKey: 'base64:test',
);

String newBootstrap() => _newFiles()['bootstrap/app.dart']!;

String newRegistry() => _newFiles()['bootstrap/database.dart']!;

void main() {
  group('registerDriver', () {
    test('adds the import and the call after Application.configure', () {
      final source = registerDriver(newBootstrap(), driverPackages['pgsql']!)!;
      expect(
        source,
        contains("import 'package:daravel_postgres/daravel_postgres.dart';"),
      );
      expect(
        source,
        contains(
          '    Application.configure(basePath: basePath ?? Directory.current.path)\n'
          '        // DB_CONNECTION=pgsql (package:daravel_postgres).\n'
          '        .withPostgres()\n'
          '        .withEnv(',
        ),
      );
      // Imports stay grouped: the new one follows the last package import.
      expect(
        source.indexOf('daravel_postgres.dart'),
        greaterThan(source.indexOf('package:shop/app/models/user.dart')),
      );
      expect(
        source.indexOf('daravel_postgres.dart'),
        lessThan(source.indexOf("import '../routes/api.dart';")),
      );
    });

    test('a call that is there with other arguments is not added again', () {
      final session = officialPackages.firstWhere(
        (manifest) => manifest.package == 'daravel_session',
      );
      final driver = DriverPackage(
        package: session.package,
        title: session.title,
        connection: session.id,
        registration: session.registration,
        env: session.env,
      );
      final fresh = registerDriver(newBootstrap(), driver)!;
      expect(fresh, contains('.withSession(authenticateSessions: true)'));
      for (final call in [
        '.withSession()',
        ".withSession(csrfExcept: ['*'])",
      ]) {
        final given = fresh.replaceFirst(session.registration.single, call);
        expect(registerDriver(given, driver), given);
      }
    });

    test('is idempotent and leaves registered drivers alone', () {
      final once = registerDriver(newBootstrap(), driverPackages['sqlite']!)!;
      expect(registerDriver(once, driverPackages['sqlite']!), once);
      // New projects already register MySQL and MariaDB, in their
      // bootstrap/database.dart registry.
      expect(
        registerDriverEntries(newRegistry(), driverPackages['mysql']!),
        newRegistry(),
      );
      expect(
        registerDriverEntries(newRegistry(), driverPackages['mariadb']!),
        newRegistry(),
      );
    });

    test(
      'a by-name driver goes into the registry; others stay in app.dart',
      () {
        const empty = '''
import 'package:daravel/daravel.dart';

final Map<String, DatabaseDriverFactory> databaseDrivers = {};
''';
        final mysql = registerDriverEntries(empty, driverPackages['mysql']!)!;
        expect(
          mysql,
          allOf(
            contains("import 'package:daravel_mysql/daravel_mysql.dart';"),
            contains("  'mysql': MySqlDriver.fromConfig,\n"),
            contains("  'mariadb': MySqlDriver.fromConfig,\n"),
          ),
        );
        expect(registerDriverEntries(mysql, driverPackages['mysql']!), mysql);
        // .withPostgres() is not a map entry: app.dart keeps it.
        expect(registerDriverEntries(empty, driverPackages['pgsql']!), isNull);
        expect(
          registerDriverEntries('void main() {}', driverPackages['mysql']!),
          isNull,
        );
      },
    );

    test('skips parentheses inside strings when finding configure(...)', () {
      const source = '''
import 'package:daravel/daravel.dart';

Application createApp() =>
    Application.configure(basePath: ')(weird')
        .create();
''';
      final result = registerDriver(source, driverPackages['sqlite']!)!;
      expect(
        result,
        contains(
          "Application.configure(basePath: ')(weird')\n"
          '        // DB_CONNECTION=sqlite (package:daravel_sqlite).\n'
          '        .withSqlite()\n'
          '        .create();',
        ),
      );
    });

    test('is null without Application.configure', () {
      expect(
        registerDriver('void main() {}', driverPackages['sqlite']!),
        isNull,
      );
    });
  });

  group('addDependency', () {
    test('appends to the dependencies section and keeps the rest', () {
      const pubspec = '''
name: shop
dependencies:
  daravel: ^1.7.0
  http: ^1.2.0

dev_dependencies:
  test: ^1.33.0
''';
      final result = addDependency(pubspec, 'daravel_postgres', '^1.7.0');
      expect(
        result,
        contains(
          'dependencies:\n'
          '  daravel: ^1.7.0\n'
          '  http: ^1.2.0\n'
          '  daravel_postgres: ^1.7.0\n'
          '\n'
          'dev_dependencies:',
        ),
      );
      expect(addDependency(result, 'daravel_postgres', '^9.0.0'), result);
    });
  });

  group('addEnvExample', () {
    test('adds a commented block once', () {
      final once = addEnvExample('APP_NAME=Shop\n', driverPackages['pgsql']!);
      expect(
        once,
        contains(
          '# PostgreSQL (dartisan db:install pgsql)\n'
          '# DB_CONNECTION=pgsql\n'
          '# DB_HOST=127.0.0.1\n',
        ),
      );
      expect(once, startsWith('APP_NAME=Shop\n\n#'));
      expect(addEnvExample(once, driverPackages['pgsql']!), once);
    });

    test('no pool or in-flight number that would turn off the sizing of '
        'APP_ISOLATES=auto', () {
      expect(
        addEnvExample('', driverPackages['pgsql']!),
        contains(
          '# DB_SSLMODE=disable\n'
          // A note, still one once its line is uncommented: a line without
          // a value would stop the boot.
          '# # DB_POOL_SIZE unset: sized for the isolates when APP_ISOLATES '
          'is auto or unset, 10 connections for each with a number\n',
        ),
      );
      for (final driver in driverPackages.values) {
        final block = addEnvExample('', driver);
        expect(block, isNot(contains('DB_POOL_SIZE=')), reason: driver.title);
        expect(
          block,
          isNot(contains('HTTP_MAX_IN_FLIGHT')),
          reason: driver.title,
        );
      }
    });
  });

  group('db:install', () {
    late Directory project;

    setUp(() async {
      project = await Directory.systemTemp.createTemp('db_install_');
      final files = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const PubHostedSource(),
        appKey: 'base64:test',
      );
      for (final path in [
        'pubspec.yaml',
        'bootstrap/app.dart',
        '.env.example',
      ]) {
        File(p.join(project.path, path))
          ..createSync(recursive: true)
          ..writeAsStringSync(files[path]!);
      }
    });

    tearDown(() async {
      await deleteTempDirectory(project);
    });

    // The project is the cwd of the command's zone only: the process cwd
    // is shared with the other test files, which run at the same time.
    Future<int?> dartisan(List<String> args) => IOOverrides.runZoned(
      () => DartisanRunner(() => throw StateError('not booted')).run(args),
      getCurrentDirectory: () => project,
    );

    String read(String path) =>
        File(p.join(project.path, path)).readAsStringSync();

    test(
      'updates pubspec, bootstrap and .env.example; then is a no-op',
      () async {
        expect(await dartisan(['db:install', 'postgres', '--no-get']), 0);
        expect(
          read('pubspec.yaml'),
          contains('  daravel_postgres: ^$daravelVersion'),
        );
        expect(read('bootstrap/app.dart'), contains('.withPostgres()'));
        expect(read('.env.example'), contains('# DB_CONNECTION=pgsql'));
        final snapshot = [
          read('pubspec.yaml'),
          read('bootstrap/app.dart'),
          read('.env.example'),
        ];
        expect(await dartisan(['db:install', 'pgsql', '--no-get']), 0);
        expect([
          read('pubspec.yaml'),
          read('bootstrap/app.dart'),
          read('.env.example'),
        ], snapshot);
      },
    );

    test('a project on a local checkout gets the driver from it', () async {
      // As `dartisan new --path-deps` (or --path) writes it; pub:add
      // runs db:install for the database drivers (#483).
      const repo = '/work/daravel';
      File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync(
        newProjectFiles(
          package: 'shop',
          appName: 'Shop',
          source: const PathSource(repo),
          appKey: 'base64:test',
        )['pubspec.yaml']!,
      );
      expect(await dartisan(['db:install', 'pgsql', '--no-get']), 0);
      final pubspec = read('pubspec.yaml');
      final local = p
          .join(p.absolute(repo), 'packages', 'daravel_postgres')
          .replaceAll(r'\', '/');
      expect(pubspec, contains('  daravel_postgres:\n    path: $local\n'));
      expect(pubspec, isNot(contains('daravel_postgres: ^')));
      expect(await dartisan(['db:install', 'pgsql', '--no-get']), 0);
      expect(read('pubspec.yaml'), pubspec);
    });

    test('rejects an unknown driver', () async {
      expect(
        () => dartisan(['db:install', 'oracle', '--no-get']),
        throwsA(isA<UsageException>()),
      );
    });
  });

  test(
    'a new project with the sqlite and postgres drivers installed analyzes '
    'and passes its tests (e2e)',
    () async {
      final repo = p.normalize(p.join(Directory.current.path, '..', '..'));
      final root = await Directory.systemTemp.createTemp('db_install_e2e_');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } on FileSystemException {
          // Windows may still hold a file.
        }
      });
      final target = p.join(root.path, 'shop');
      expect(
        await GlobalDartisanRunner().execute(['new', target, '--path=$repo']),
        0,
      );
      // As `db:install` does, with the unpublished shims from this checkout.
      final pubspec = File(p.join(target, 'pubspec.yaml'));
      var text = pubspec.readAsStringSync();
      final bootstrap = File(p.join(target, 'bootstrap', 'app.dart'));
      var source = bootstrap.readAsStringSync();
      for (final driver in ['sqlite', 'pgsql']) {
        final package = driverPackages[driver]!;
        final path = p
            .join(repo, 'packages', package.package)
            .replaceAll(r'\', '/');
        text = addDependency(text, package.package, '{path: $path}');
        source = registerDriver(source, package)!;
      }
      pubspec.writeAsStringSync(text);
      bootstrap.writeAsStringSync(source);
      Future<ProcessResult> dart(List<String> args) =>
          Process.run(dartExecutable(), args, workingDirectory: target);
      final get = await dart(['pub', 'get']);
      expect(get.exitCode, 0, reason: '${get.stdout}${get.stderr}');
      await dart(['format', 'bootstrap/app.dart']);
      final analyze = await dart(['analyze', '--fatal-infos']);
      expect(analyze.exitCode, 0, reason: '${analyze.stdout}');
      final test = await dart(['test']);
      expect(test.exitCode, 0, reason: '${test.stdout}');
    },
    skip: Platform.environment['DARAVEL_E2E'] == '1'
        ? false
        : 'set DARAVEL_E2E=1 to run (new + pub get + analyze + test, ~1 min)',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
