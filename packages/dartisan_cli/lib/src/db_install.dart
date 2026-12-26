import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show daravelVersion;
import 'package:path/path.dart' as p;

import 'generator.dart';
import 'pub_commands.dart' show addPathDependency, checkoutNeeds, daravelPath;
import 'undo_install.dart';

/// A database driver package `db:install` can add.
final class DriverPackage {
  /// A database driver package `db:install` can add.
  const DriverPackage({
    required this.package,
    required this.title,
    required this.connection,
    required this.registration,
    required this.env,
    this.note,
  });

  /// The comment above the builder calls, when not `DB_CONNECTION=...`.
  final String? note;

  /// The pub package (`daravel_postgres`).
  final String package;

  /// The name shown in the list.
  final String title;

  /// The `DB_CONNECTION` value (`pgsql`).
  final String connection;

  /// The calls added to the application builder, one per line.
  final List<String> registration;

  /// Example `.env` lines.
  final List<String> env;

  /// The import line of the package.
  String get import => "import 'package:$package/$package.dart';";
}

/// The drivers by `db:install` name (aliases included).
const Map<String, DriverPackage> driverPackages = {
  'sqlite': _sqlite,
  'pgsql': _postgres,
  'postgres': _postgres,
  'postgresql': _postgres,
  'mysql': _mysql,
  'mariadb': _mariadb,
};

const DriverPackage _sqlite = DriverPackage(
  package: 'daravel_sqlite',
  title: 'SQLite',
  connection: 'sqlite',
  registration: ['.withSqlite()'],
  env: ['DB_CONNECTION=sqlite', 'DB_DATABASE=database/database.sqlite'],
);

const DriverPackage _postgres = DriverPackage(
  package: 'daravel_postgres',
  title: 'PostgreSQL',
  connection: 'pgsql',
  registration: ['.withPostgres()'],
  env: [
    'DB_CONNECTION=pgsql',
    'DB_HOST=127.0.0.1',
    'DB_PORT=5432',
    'DB_DATABASE=app',
    'DB_USERNAME=app',
    'DB_PASSWORD=',
    'DB_SSLMODE=disable',
    // Not a number: copied, DB_POOL_SIZE=10 turned off the pool sizing of
    // APP_ISOLATES=auto, also an unset one (and HTTP_MAX_QUEUE_DELAY, on in
    // production by default since 1.29.0, sheds load without an in-flight
    // limit). A comment within the comment, so uncommenting the block
    // leaves it one.
    '# DB_POOL_SIZE unset: sized for the isolates when APP_ISOLATES is auto '
        'or unset, 10 connections for each with a number',
  ],
);

const DriverPackage _mysql = DriverPackage(
  package: 'daravel_mysql',
  title: 'MySQL',
  connection: 'mysql',
  registration: [
    ".withDatabaseDriver('mysql', MySqlDriver.fromConfig)",
    ".withDatabaseDriver('mariadb', MySqlDriver.fromConfig)",
  ],
  env: [
    'DB_CONNECTION=mysql',
    'DB_HOST=127.0.0.1',
    'DB_PORT=3306',
    'DB_DATABASE=app',
    'DB_USERNAME=app',
    'DB_PASSWORD=',
  ],
);

const DriverPackage _mariadb = DriverPackage(
  package: 'daravel_mysql',
  title: 'MariaDB',
  connection: 'mariadb',
  registration: [
    ".withDatabaseDriver('mysql', MySqlDriver.fromConfig)",
    ".withDatabaseDriver('mariadb', MySqlDriver.fromConfig)",
  ],
  env: [
    'DB_CONNECTION=mariadb',
    'DB_HOST=127.0.0.1',
    'DB_PORT=3306',
    'DB_DATABASE=app',
    'DB_USERNAME=app',
    'DB_PASSWORD=',
  ],
);

/// [pubspec] with `package: constraint` under `dependencies:`, or
/// unchanged when the package is already a dependency.
String addDependency(String pubspec, String package, String constraint) {
  if (RegExp('^  $package:', multiLine: true).hasMatch(pubspec)) {
    return pubspec;
  }
  final section = RegExp(
    r'^dependencies:[ \t]*\r?\n',
    multiLine: true,
  ).firstMatch(pubspec);
  if (section == null) {
    return '${pubspec.trimRight()}\n\ndependencies:\n  $package: $constraint\n';
  }
  // After the last entry of the section, keeping its order.
  var end = section.end;
  for (final line in RegExp(
    r'^  .*\r?\n',
    multiLine: true,
  ).allMatches(pubspec, section.end)) {
    if (line.start != end) {
      break;
    }
    end = line.end;
  }
  return pubspec.replaceRange(end, end, '  $package: $constraint\n');
}

/// [source] (`bootstrap/app.dart`) with the import and the builder calls of
/// [driver], or `null` when it has no `Application.configure(...)` to add
/// them to. Calls and imports already present are not repeated.
String? registerDriver(String source, DriverPackage driver) {
  var result = source;
  final missing = [
    for (final call in driver.registration)
      // Whatever its other arguments are now: two of `.withSession` undo each
      // other. A database driver goes by the name it registers.
      if (!result.contains(
        RegExp(r"^\.\w+\(('[^']*')?").stringMatch(call) ?? call,
      ))
        call,
  ];
  if (missing.isNotEmpty) {
    final start = result.indexOf('Application.configure(');
    if (start < 0) {
      return null;
    }
    final close = _closingParen(result, start + 'Application.configure'.length);
    if (close < 0) {
      return null;
    }
    // Indent like the next builder call, or eight spaces.
    final next = RegExp(r'\n([ \t]+)\.').firstMatch(result.substring(close));
    final indent = next?[1] ?? '        ';
    final lines = [
      '$indent// ${driver.note ?? 'DB_CONNECTION=${driver.connection}'} '
          '(package:${driver.package}).',
      for (final call in missing) '$indent$call',
    ];
    result = result.replaceRange(close + 1, close + 1, '\n${lines.join('\n')}');
  }
  if (!result.contains(driver.import)) {
    final imports = RegExp(
      r"^import 'package:[^']+';\r?\n",
      multiLine: true,
    ).allMatches(result).toList();
    final at = imports.isEmpty ? 0 : imports.last.end;
    result = result.replaceRange(at, at, '${driver.import}\n');
  }
  return result;
}

/// The index of the `)` closing the `(` at [open], skipping strings.
int _closingParen(String source, int open) {
  var depth = 0;
  String? quote;
  for (var i = open; i < source.length; i++) {
    final char = source[i];
    if (quote != null) {
      if (char == r'\') {
        i++;
      } else if (char == quote) {
        quote = null;
      }
      continue;
    }
    if (char == "'" || char == '"') {
      quote = char;
    } else if (char == '(') {
      depth++;
    } else if (char == ')') {
      depth--;
      if (depth == 0) {
        return i;
      }
    }
  }
  return -1;
}

/// [example] (`.env.example`) with a commented block for [driver], once.
String addEnvExample(String example, DriverPackage driver) {
  final marker = driver.note == null
      ? '# ${driver.title} (dartisan db:install ${driver.connection})'
      : '# ${driver.title} (dartisan ${driver.connection}:install)';
  if (example.contains(marker)) {
    return example;
  }
  final block = [marker, for (final line in driver.env) '# $line'].join('\n');
  final base = example.isEmpty || example.endsWith('\n')
      ? example
      : '$example\n';
  return '$base\n$block\n';
}

/// `db:install <driver>`: adds a database driver package to the project,
/// registers it in `bootstrap/app.dart` and documents its `.env` keys.
final class DbInstallCommand extends Command<int> {
  /// The `dartisan db:install` command.
  DbInstallCommand() {
    argParser.addFlag(
      'get',
      defaultsTo: true,
      help: 'Run `dart pub get` afterwards.',
    );
  }

  @override
  String get name => 'db:install';

  @override
  String get description =>
      'Add a database driver package (${driverPackages.keys.join(', ')}).';

  @override
  String get invocation => 'dartisan db:install <driver>';

  @override
  Future<int> run() async {
    final args = argResults!.rest;
    final driver = args.length == 1 ? driverPackages[args.single] : null;
    if (driver == null) {
      usageException('Name one driver: ${driverPackages.keys.join(', ')}.');
    }
    final root = ProjectPaths.locate().root;
    return undoUnlessInstalled(
      root,
      const [],
      (written) => _install(root, driver, written),
    );
  }

  Future<int> _install(
    String root,
    DriverPackage driver,
    void Function() written,
  ) async {
    final changed = <String>[];

    final pubspec = File(p.join(root, 'pubspec.yaml'));
    final pubspecText = pubspec.readAsStringSync();
    // A project on a local checkout takes the driver from it too, as
    // pub:add does for the other packages (#483).
    final local = daravelPath(pubspecText);
    final withDependency = local != null
        ? addPathDependency(
            pubspecText,
            driver.package,
            local,
            needs: checkoutNeeds(root, local, driver.package),
          )
        : addDependency(pubspecText, driver.package, '^$daravelVersion');
    if (withDependency != pubspecText) {
      pubspec.writeAsStringSync(withDependency);
      changed.add(
        local != null
            ? 'pubspec.yaml (${driver.package} from the local checkout)'
            : 'pubspec.yaml (${driver.package}: ^$daravelVersion)',
      );
    }

    // The bootstrap/database.dart registry, which model:sync reads too,
    // when the project has one and the driver registers by name.
    final registryFile = File(p.join(root, 'bootstrap', 'database.dart'));
    final registry = registryFile.existsSync()
        ? registryFile.readAsStringSync()
        : null;
    final entries = registry == null
        ? null
        : registerDriverEntries(registry, driver);
    final bootstrap = File(p.join(root, 'bootstrap', 'app.dart'));
    if (entries != null) {
      if (entries != registry) {
        registryFile.writeAsStringSync(entries);
        changed.add('bootstrap/database.dart (databaseDrivers)');
      }
    } else if (bootstrap.existsSync()) {
      final source = bootstrap.readAsStringSync();
      final registered = registerDriver(source, driver);
      if (registered == null) {
        stderr.writeln(
          'bootstrap/app.dart has no Application.configure(...); add '
          '${driver.registration.join(' ')} and ${driver.import} by hand.',
        );
      } else if (registered != source) {
        bootstrap.writeAsStringSync(registered);
        changed.add('bootstrap/app.dart (${driver.registration.join(' ')})');
      }
    }

    final example = File(p.join(root, '.env.example'));
    final exampleText = example.existsSync() ? example.readAsStringSync() : '';
    final withEnv = addEnvExample(exampleText, driver);
    if (withEnv != exampleText) {
      example.writeAsStringSync(withEnv);
      changed.add('.env.example (${driver.title} keys)');
    }

    if (changed.isEmpty) {
      stdout.writeln('${driver.title} is already installed.');
      return 0;
    }
    for (final line in changed) {
      stdout.writeln('Updated $line');
    }
    if (argResults!['get'] == true) {
      written();
      final dart = Platform.resolvedExecutable;
      final get = await Process.run(dart, [
        'pub',
        'get',
      ], workingDirectory: root);
      if (get.exitCode != 0) {
        stderr
          ..write(get.stdout)
          ..write(get.stderr);
        return get.exitCode;
      }
      await Process.run(dart, [
        'format',
        p.join(root, 'bootstrap', 'app.dart'),
      ]);
    }
    stdout.writeln(
      'Set DB_CONNECTION=${driver.connection} and the DB_* keys in .env, then '
      'run `dartisan migrate`. To copy existing data across, use '
      '`dartisan db:transfer --from=<connection> --to=<connection>`.',
    );
    return 0;
  }
}

/// [registry] (`bootstrap/database.dart`) with the drivers of [driver] as
/// entries of its `databaseDrivers` map (`'mysql': MySqlDriver.fromConfig,`)
/// and the package import; entries and imports already there are not
/// repeated. `null` when [driver] does not register through
/// `withDatabaseDriver(name, factory)` calls only (`.withPostgres()`: those
/// stay in `bootstrap/app.dart`) or the file has no `databaseDrivers` map.
String? registerDriverEntries(String registry, DriverPackage driver) {
  final call = RegExp(r"^\.withDatabaseDriver\('([^']+)',\s*([\w.]+)\)$");
  final entries = <String>[];
  for (final registration in driver.registration) {
    final match = call.firstMatch(registration.trim());
    if (match == null) {
      return null;
    }
    entries.add("'${match[1]}': ${match[2]},");
  }
  final map = RegExp(r'databaseDrivers\s*=\s*(?:<[^>]*>\s*)?\{')
      .firstMatch(registry);
  if (map == null) {
    return null;
  }
  final close = registry.indexOf('};', map.end);
  if (close < 0) {
    return null;
  }
  final body = registry.substring(map.end, close);
  final missing = [
    for (final entry in entries)
      if (!body.contains(entry.substring(0, entry.indexOf(':') + 1))) entry,
  ];
  var result = registry;
  if (missing.isNotEmpty) {
    final insert = [for (final entry in missing) '  $entry\n'].join();
    final at = body.trimRight().isEmpty ? map.end : close;
    result = result.replaceRange(
      at,
      at,
      body.trimRight().isEmpty ? '\n$insert' : insert,
    );
  }
  if (!result.contains(driver.import)) {
    final imports = RegExp(
      r"^import 'package:[^']+';\r?\n",
      multiLine: true,
    ).allMatches(result).toList();
    final at = imports.isEmpty ? 0 : imports.last.end;
    result = result.replaceRange(at, at, '${driver.import}\n');
  }
  return result;
}
