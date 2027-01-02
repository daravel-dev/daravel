import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart' show Encrypter, daravelVersion;
import 'package:path/path.dart' as p;

import 'console/nudges.dart';
import 'console/runner_console.dart' show consoleOf;
import 'generator.dart';
import 'mcp_server.dart';
import 'project_commands.dart';
import 'region_format.dart';
import 'request_sync.dart';
import 'stubs.dart';

/// Where the framework packages come from in a generated `pubspec.yaml`.
sealed class FrameworkSource {
  /// Where `dartisan new` takes the framework from.
  const FrameworkSource();

  /// Dependency block for [package] (`daravel`, `dartisan_cli`, …).
  String dependency(String package);

  /// Whether every framework package must be pinned with
  /// `dependency_overrides` (git and path sources: the packages depend on
  /// each other by name, which would otherwise resolve from pub.dev).
  bool get needsOverrides => true;
}

/// Published packages on pub.dev (default): a plain `pubspec.yaml` without
/// overrides, like any other application.
final class PubHostedSource extends FrameworkSource {
  /// Depends on [version] from pub.dev.
  const PubHostedSource({this.version = '^$daravelVersion'});

  /// The version constraint.
  final String version;

  @override
  String dependency(String package) => '  $package: $version';

  @override
  bool get needsOverrides => false;
}

/// Git dependency on github.com/daravel-dev/daravel (`--source=git`).
final class GitSource extends FrameworkSource {
  /// Depends on the git repository at the given url and ref.
  const GitSource({
    this.url = 'https://github.com/daravel-dev/daravel.git',
    this.ref = 'main',
  });

  /// The repository URL.
  final String url;

  /// The branch, tag or commit.
  final String ref;

  @override
  String dependency(String package) =>
      '''
  $package:
    git:
      url: $url
      ref: $ref
      path: packages/$package''';
}

/// Local checkout of the framework repository (contributors, CI).
final class PathSource extends FrameworkSource {
  /// Depends on a local checkout of [repository].
  const PathSource(this.repository);

  /// The checkout's path.
  final String repository;

  @override
  String dependency(String package) {
    final path = p
        .join(p.absolute(repository), 'packages', package)
        .replaceAll(r'\', '/');
    return '''
  $package:
    path: $path''';
  }
}

/// The root of the Daravel repository that this `dartisan` runs from, or
/// `null` when it runs from a release.
///
/// A release is the `dartisan_cli` package that `dart pub global activate
/// dartisan_cli` or a project's `dart pub get` took from pub.dev. A
/// repository is a source checkout run with `dart run
/// packages/dartisan_cli/bin/...`, `dart pub global activate --source
/// path`, or an executable compiled inside a clone, and also the commit
/// that a git dependency on the repository put in the pub cache
/// (`<cache>/git/<name>-<commit>`), which is not a source checkout: see
/// [daravelCheckoutOf]. `dartisan new` stops and names the options when
/// it runs from either (#483).
String? dartisanCheckout() {
  Uri? library;
  try {
    library = Isolate.resolvePackageUriSync(Uri.parse('package:dartisan_cli/'));
  } on UnsupportedError {
    library = null;
  }
  return daravelCheckoutOf(
    packageRoot: library != null && library.isScheme('file')
        ? p.dirname(library.toFilePath())
        : null,
    executable: Platform.resolvedExecutable,
  );
}

/// The root of the Daravel repository that holds [packageRoot], the
/// directory of the running `dartisan_cli` package, or `null`.
///
/// [packageRoot] is a repository's when it is `<root>/packages/dartisan_cli`
/// and `<root>/packages/daravel/pubspec.yaml` exists; a package from the
/// pub cache's `hosted/` directory (`dartisan_cli-<version>`) never is. A
/// git dependency's commit in the pub cache (`<cache>/git/<name>-<sha>`)
/// is one too: `dartisan new` tells it from a source checkout by that
/// name. A compiled executable has no package directory: then
/// [executable] decides, the nearest directory above it that has both
/// packages, so a copy of the executable outside a clone counts as a
/// release.
String? daravelCheckoutOf({String? packageRoot, String? executable}) {
  bool isCheckout(String root) =>
      File(p.join(root, 'packages', 'daravel', 'pubspec.yaml')).existsSync() &&
      File(p.join(root, 'packages', 'dartisan_cli', 'pubspec.yaml'))
          .existsSync();
  if (packageRoot != null) {
    final package = p.normalize(p.absolute(packageRoot));
    final packages = p.dirname(package);
    if (p.basename(package) != 'dartisan_cli' ||
        p.basename(packages) != 'packages') {
      return null;
    }
    final root = p.dirname(packages);
    return isCheckout(root) ? root : null;
  }
  if (executable == null) {
    return null;
  }
  var directory = p.dirname(p.normalize(p.absolute(executable)));
  while (true) {
    if (isCheckout(directory)) {
      return directory;
    }
    final parent = p.dirname(directory);
    if (parent == directory) {
      return null;
    }
    directory = parent;
  }
}

/// Builds the files of a new project (`dartisan new`).
Map<String, String> newProjectFiles({
  required String package,
  required String appName,
  required FrameworkSource source,
  String template = 'api',
  String? appKey,
}) {
  if (template != 'api' && template != 'minimal') {
    throw ArgumentError.value(template, 'template', 'Use api or minimal.');
  }
  final api = template == 'api';
  final key = appKey ?? Encrypter.generateKey();
  final values = <String, String>{
    'package': package,
    'appName': appName,
    'appKey': key,
    'dependencies': [
      source.dependency('daravel'),
      source.dependency('daravel_mysql'),
      source.dependency('dartisan_cli'),
    ].join('\n'),
    'devDependencies': source.dependency('daravel_test'),
    'overrides': source.needsOverrides
        ? [
            '',
            '# dartisan_cli and daravel_test depend on daravel and '
                'daravel_lints by name, and packages such as daravel_redis',
            '# on dartisan_cli; pin every framework package to the same '
                'source.',
            'dependency_overrides:',
            source.dependency('daravel'),
            source.dependency('daravel_lints'),
            source.dependency('daravel_mysql'),
            source.dependency('daravel_test'),
            source.dependency('dartisan_cli'),
          ].join('\n')
        : '',
  };
  final files = <String, String>{
    'pubspec.yaml': _pubspec,
    'analysis_options.yaml': _analysisOptions,
    '.gitignore': _gitignore,
    '.env.example': _envExample,
    'README.md': _readme,
    'Dockerfile': dockerfileTemplate(),
    '.dockerignore': dockerignoreTemplate,
    'bin/server.dart': _binServer,
    'bin/dartisan.dart': _binDartisan,
    'bootstrap/seeders.dart': api ? _seedersRegistry : _emptySeeders,
    'bootstrap/jobs.dart': _jobsRegistry,
    'bootstrap/models.dart': api ? _modelsRegistry : _emptyModels,
    'bootstrap/database.dart': _databaseRegistry,
    'lib/app/models/models.dart': api ? _modelsBarrel : _emptyModelsBarrel,
    'bootstrap/listeners.dart': _listenersRegistry,
    'bootstrap/commands.dart': _commandsRegistry,
    'routes/web.dart': _webRoutes,
    'lib/app/http/controllers/welcome_controller.dart': _welcomeController,
    'lib/resources/views/welcome_page.dart': _welcomePage,
    'routes/console.dart': api ? _consoleRoutes : _consoleRoutesMinimal,
    'lib/app/http/controllers/ping_controller.dart': _pingController,
    'storage/.gitignore': '*\n!.gitignore\n',
    'test/architecture_test.dart': _architectureTest,
    'test/feature/welcome_test.dart': _welcomeTest,
    'lib/app/names.dart': api ? _namesApi : _namesMinimal,
    'dart_test.yaml': _dartTestYaml,
    '.github/workflows/ci.yml': _ciWorkflow,
    if (api) ...{
      'bootstrap/app.dart': _bootstrapApi,
      'bootstrap/migrations.dart': _migrationsRegistry,
      'bootstrap/policies.dart': _policiesRegistry,
      'routes/api.dart': _apiRoutes,
      'lib/app/models/user.dart': _userModel,
      'lib/app/http/controllers/auth_controller.dart': _authController,
      'lib/app/http/requests/register_request.dart': _registerRequest,
      'lib/app/http/requests/login_request.dart': _loginRequest,
      'lib/app/http/resources/user_resource.dart': _userResource,
      'lib/app/policies/user_policy.dart': _userPolicy,
      'database/migrations/m_0001_01_01_000000_create_users_table.dart':
          _usersMigration,
      'database/factories/user_factory.dart': _userFactory,
      'database/seeders/database_seeder.dart': _databaseSeeder,
      'test/feature/auth_test.dart': _authTest,
      'test/conformance/api_contract_test.dart': _conformanceTest,
      'docker-compose.yml': _dockerCompose,
    } else ...{
      'bootstrap/app.dart': _bootstrapMinimal,
      'bootstrap/migrations.dart': _emptyMigrations,
      'bootstrap/policies.dart': _policiesRegistryEmpty,
      'routes/api.dart': _apiRoutesMinimal,
      'test/feature/ping_test.dart': _pingTest,
    },
  };
  // A typed form request's input region, as `request:sync` writes it, so
  // it never drifts from the generator.
  final formatter = RegionFormatter();
  String render(String path, String template) {
    final text = renderStub(template, values);
    if (!path.startsWith('lib/app/http/requests/')) {
      return text;
    }
    return syncRequestSource(text, formatter: formatter).source ?? text;
  }

  return <String, String>{
    for (final entry in files.entries)
      entry.key: render(entry.key, entry.value),
    '.env': setEnvValue(renderStub(_envExample, values), 'APP_KEY', key),
  };
}

/// The commit of [root] when it is a git dependency's directory in the pub
/// cache, `<cache>/git/<name>-<40 hex digits>`, or `null`.
String? _pubCacheGitCommit(String root) {
  if (p.basename(p.dirname(root)) != 'git') {
    return null;
  }
  return RegExp(r'-([0-9a-f]{40})$').firstMatch(p.basename(root))?[1];
}

/// `new <name> [--template=api|minimal] [--path=<repo>] [--path-deps]`
/// `[--git] [--no-pub]`
///
/// From a source checkout of the framework ([dartisanCheckout]) it needs
/// a source: `--path-deps` (that checkout), `--path`, or an explicit
/// `--source`, since the templates of a checkout can use APIs that the
/// packages on pub.dev do not have yet (#483). From a git dependency's
/// commit in the pub cache it names `--source=git --ref=<commit>`
/// instead, and refuses `--path-deps`.
final class NewCommand extends Command<int> {
  /// The `dartisan new` command. [checkout] replaces [dartisanCheckout];
  /// it is for tests.
  NewCommand({String? Function()? checkout})
    : _checkout = checkout ?? dartisanCheckout {
    argParser
      ..addOption(
        'template',
        allowed: ['api', 'minimal'],
        defaultsTo: 'api',
        help: 'Project template.',
      )
      ..addOption(
        'source',
        allowed: ['pub', 'git'],
        defaultsTo: 'pub',
        help:
            'Where the framework packages come from: pub.dev or the git '
            'repository (follow main with --ref).',
      )
      ..addOption(
        'path',
        help: 'Use a local Daravel checkout (overrides --source).',
      )
      ..addFlag(
        'path-deps',
        negatable: false,
        help:
            'Use the Daravel checkout this dartisan runs from (path: '
            'dependencies).',
      )
      ..addOption(
        'ref',
        defaultsTo: 'main',
        help: 'Git ref of the framework (with --source=git).',
      )
      ..addFlag('git', negatable: false, help: 'Initialise a git repository.')
      ..addFlag('no-pub', negatable: false, help: 'Skip `dart pub get`.')
      ..addFlag(
        'mcp',
        negatable: false,
        help:
            'Also register the MCP server for AI coding agents (.mcp.json); '
            'AGENTS.md is always written.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Write into a non-empty directory.',
      );
  }

  final String? Function() _checkout;

  @override
  String get name => 'new';

  @override
  String get description => 'Create a new Daravel application.';

  @override
  Future<int> run() async {
    final r = argResults!;
    if (r.rest.isEmpty) {
      usageException('Missing <name> argument (e.g. `dartisan new blog`).');
    }
    final directory = p.absolute(r.rest.first);
    final package = Naming.snake(p.basename(directory));
    if (!RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(package)) {
      usageException('"$package" is not a valid Dart package name.');
    }
    final path = r['path'] as String?;
    final FrameworkSource source;
    if (r['path-deps'] as bool) {
      if (path != null || r.wasParsed('source')) {
        usageException(
          '--path-deps cannot be combined with --path or --source.',
        );
      }
      final checkout = _checkout();
      if (checkout == null) {
        stderr.writeln(
          'This dartisan does not run from a Daravel checkout, so '
          '--path-deps has no packages to point at. Use '
          '--path=<checkout> to name one.',
        );
        return 1;
      }
      if (_pubCacheGitCommit(checkout) case final commit?) {
        stderr.writeln('''
This dartisan comes from a git dependency on Daravel (commit $commit),
which the pub cache holds; it is not a source checkout. --path-deps would
point into the pub cache, which `dart pub cache clean` deletes. Use
  --source=git --ref=$commit
for the same commit, or --path=<checkout> for a clone of your own.''');
        return 1;
      }
      source = PathSource(checkout);
    } else if (path != null) {
      source = PathSource(path);
    } else if (r['source'] == 'git') {
      source = GitSource(ref: r['ref'] as String);
    } else {
      final checkout = r.wasParsed('source') ? null : _checkout();
      if (checkout != null) {
        if (_pubCacheGitCommit(checkout) case final commit?) {
          stderr.writeln('''
This dartisan comes from a git dependency on Daravel (commit $commit),
not from a release. Its templates can use APIs that the packages on
pub.dev (^$daravelVersion) do not have yet, so a project that takes them
from pub.dev might not compile. Add one of:
  --source=git --ref=$commit
                  depend on the same commit through git
  --source=pub    depend on the packages on pub.dev anyway''');
          return 1;
        }
        stderr.writeln('''
This dartisan runs from a source checkout of Daravel, not from a release:
  $checkout
Its templates can use APIs that the packages on pub.dev (^$daravelVersion)
do not have yet, so a project that takes them from pub.dev might not
compile. Add one of:
  --path-deps     depend on this checkout's packages (path: dependencies)
  --source=pub    depend on the packages on pub.dev anyway
or create the project with the published CLI
(dart pub global activate dartisan_cli).''');
        return 1;
      }
      source = const PubHostedSource();
    }
    final dir = Directory(directory);
    if (dir.existsSync() &&
        dir.listSync().isNotEmpty &&
        !(r['force'] as bool)) {
      stderr.writeln('Directory ${r.rest.first} is not empty (use --force).');
      return 1;
    }
    final files = newProjectFiles(
      package: package,
      appName: Naming.pascal(package),
      template: r['template'] as String,
      source: source,
    );
    for (final entry in files.entries) {
      final file = File(p.join(directory, entry.key));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(entry.value);
    }
    if (r['mcp'] as bool) {
      installMcp(directory);
    } else {
      writeAgentGuidelines(directory);
    }
    stdout.writeln('Created ${files.length + 1} files in ${r.rest.first}.');
    if (!(r['no-pub'] as bool)) {
      final pub = await Process.run(dartExecutable(), const [
        'pub',
        'get',
      ], workingDirectory: directory);
      stdout.write(pub.stdout);
      if (pub.exitCode != 0) {
        stderr.write(pub.stderr);
        return pub.exitCode;
      }
    }
    if (r['git'] as bool) {
      await Process.run('git', const [
        'init',
        '--quiet',
      ], workingDirectory: directory);
      stdout.writeln('Initialised a git repository.');
    }
    stdout.writeln('''

  cd ${r.rest.first}
  dartisan migrate${r['template'] == 'api' ? ' --seed' : ''}
  dartisan serve --watch
''');
    if (Nudges(consoleOf(this)).newProjectLine case final line?) {
      stdout.writeln(line);
    }
    return 0;
  }
}

const String _pubspec = r'''
name: {{ package }}
description: A Daravel application.
version: 0.1.0
publish_to: none

environment:
  sdk: ^3.14.0

dependencies:
{{ dependencies }}

dev_dependencies:
{{ devDependencies }}
  lints: ^6.0.0
  test: ^1.33.0
{{ overrides }}''';

const String _analysisOptions = r'''
include: package:lints/recommended.yaml

analyzer:
  language:
    strict-casts: true
    strict-inference: true
    strict-raw-types: true

linter:
  rules:
    - prefer_final_locals
    - unawaited_futures

# Opt-in Daravel lints, read by `dartisan lint` and `expectLintClean()`
# (test/architecture_test.dart): rules as a `Rules` chain, model columns as
# their typed tokens (`User.cols.email`), and computed column names as
# `SqlIdentifier`s. `dartisan lint --fix` rewrites the strings. The first
# two are a choice of style: set them to false to write strings, as in
# Laravel. The third keeps a client's input out of SQL: leave it on.
daravel_lints:
  diagnostics:
    string_validation_rule: true
    string_column_name: true
    prefer_sql_identifier: true

# The same rules in the editor, as you type, come from a plugin:
# https://pub.dev/packages/daravel_lints_plugin. It is not on by default:
# `dart analyze` takes several seconds more with it, reports nothing when
# the plugin cannot be downloaded, and takes its version apart from
# pubspec.lock. `dartisan check` runs the rules without it.
''';

const String _gitignore = r'''
.dart_tool/
build/
*.exe
.env
.env.*
!.env.example
*.sqlite
*.sqlite-*
storage/logs/
openapi.json
''';

const String _envExample = r'''
APP_NAME={{ appName }}
APP_ENV=local
APP_KEY=
APP_DEBUG=true
APP_URL=http://127.0.0.1:8000
APP_HOST=127.0.0.1
APP_PORT=8000
# HTTP isolates. Unset is auto: one per usable processor, held to 1 with
# SQLite or a store kept in each isolate (CACHE_STORE=memory); a number
# fixes it (APP_ISOLATES=1 for one)
# APP_ISOLATES=auto
# Server processes on consecutive ports behind a reverse proxy
# APP_PROCESSES=1
# true: one process that can swap to a new release on SIGHUP (`bin/server
# serve:swap`): a launcher starts it, and the next one on APP_PORT + 1
# SERVER_SWAP=false
# true: exit code 13 instead of 0 when a stop cut requests or jobs off at the end of
# SHUTDOWN_TIMEOUT
# SHUTDOWN_REPORT_FORCED=false
# Several replicas behind a load balancer: true refuses to start while
# CACHE_STORE, CACHE_LIMITER or QUEUE_UNIQUE_LOCK_STORE is not shared;
# unset, production warns; false checks nothing
# APP_CLUSTERED=
# Near the container's memory limit, in percent of it: a warning in the log,
# and a drain with exit code 12 for the process manager to start it again
# SERVER_MEMORY_WARN_PERCENT=80
# SERVER_MEMORY_RESTART_PERCENT=0
# Load shedding: 503 + Retry-After in a storm, once requests wait for a
# worker's event loop, or its queries for a pooled database connection, for
# longer than this (500ms in production when unset; 0 or off for none)
# HTTP_MAX_QUEUE_DELAY=500ms
# HTTP_MAX_IN_FLIGHT=0
# Handlers one worker runs at once; the requests beyond it wait their turn.
# auto, the default: each worker sets a limit while its handlers queue for
# the connections of a busy database, and none otherwise. A number fixes it;
# 0 or off for no limit
# HTTP_MAX_CONCURRENCY=auto
# The work of a request answered 503 at its timeout: enforce cancels it, so
# its transaction rolls back and its connection is free; observe, the default
# when unset, lets it run on and logs what it waited on
HTTP_CANCEL_ON_TIMEOUT=enforce
# Request body limit in bytes (50 MiB; 0 for none), and the lower limits of
# JSON and form bodies (1 MiB each; 0 for none of their own).
# BodyLimitsMiddleware replaces the JSON and form limits with its own, never
# above HTTP_MAX_BODY; a route's bodyLimit replaces them all and may be larger.
# HTTP_MAX_BODY=52428800
# HTTP_MAX_JSON_BODY=1048576
# HTTP_MAX_FORM_BODY=1048576
# Request headers: 431 above 32 KiB in all, 16 KiB for one header or
# 100 headers (0 for none).
# HTTP_MAX_HEADER_BYTES=32768
# HTTP_MAX_HEADER_LINE_BYTES=16384
# HTTP_MAX_HEADERS=100
# Multipart uploads: parts, files, one field, one part's headers (0 for
# none; 400 above them, 413 for a field).
# HTTP_MULTIPART_MAX_PARTS=1000
# HTTP_MULTIPART_MAX_FILES=20
# HTTP_MULTIPART_MAX_FIELD_BYTES=1048576
# HTTP_MULTIPART_MAX_PART_HEADER_BYTES=16384
# HTTP_MULTIPART_MAX_PART_HEADERS=100
# Seconds a keep-alive connection may sit idle before the server closes it.
# HTTP_IDLE_TIMEOUT=60
# Seconds a client may take nothing of its answer before the server
# disconnects it (0 for no limit). A client's system may confirm megabytes at
# a time: with 300, one that takes less than about 7 KB a second can be
# disconnected. With dart:io it holds on Linux alone, which tells how many
# bytes a client took.
# HTTP_SEND_TIMEOUT=300
# How long a response of 1 MiB or more waits for a free worker isolate of
# CompressResponseMiddleware before it is sent uncompressed.
# HTTP_COMPRESS_OFFLOAD_WAIT=2s

DB_CONNECTION=sqlite
DB_DATABASE=database/database.sqlite
# Seconds to wait for a PostgreSQL or MySQL connection and for one statement
# (0 for none).
# DB_CONNECT_TIMEOUT=10
# DB_QUERY_TIMEOUT=30
# Seconds `dartisan migrate` waits while another release migrates this
# database (0 to fail at once, off for no lock).
# DB_MIGRATION_LOCK_TIMEOUT=60
# Log each database connection that opens or closes, at debug.
# DB_LOG_CONNECTIONS=true
# MySQL and MariaDB: prepared statements each pooled connection keeps (32).
# More saves preparing a hot path's statements again, but the server holds
# them all, and every connection of every process and instance shares its
# max_prepared_stmt_count (16382 by default): past it the server refuses new
# prepares. Keep connections x this well below it (128 fits 127 connections).
# DB_STATEMENT_CACHE_SIZE=128

LOG_CHANNEL=stack
LOG_STACK=console
LOG_LEVEL=debug

# process: values shared by the isolates of this server;
# memory keeps them in each isolate; database or redis for several servers
CACHE_STORE=process
QUEUE_CONNECTION=sync
FILESYSTEM_DISK=local
HASH_DRIVER=bcrypt
AUTH_GUARD=token
METRICS_ENABLED=false

# Defaults match Laravel: AES-256-CBC and bcrypt, so a Laravel app
# sharing APP_KEY and the database interoperates without changes.
# APP_CIPHER=AES-256-GCM
# HASH_DRIVER=argon2id
''';

const String _readme = r'''
# {{ appName }}

A [Daravel](https://github.com/daravel-dev/daravel) application.

```bash
dartisan migrate --seed
dartisan serve --watch           # hot reload, http://127.0.0.1:8000
dartisan check                   # all a change must pass; --fix repairs what it can
dartisan test                    # = dart test
dartisan test --conformance      # Laravel wire-format contract
dartisan build --docker          # native bundle + Dockerfile
dartisan                         # every command, including your own
```

`dartisan` (`dart pub global activate dartisan_cli`) runs this project's own
CLI, `bin/dartisan.dart`, so `dart run bin/dartisan.dart <command>` works too.
''';

const String _binServer = r'''
import 'dart:io';

import 'package:daravel/daravel.dart';

import '../bootstrap/app.dart';

/// HTTP entrypoint (`dart run bin/server.dart` or the AOT binary).
Future<void> main(List<String> args) async {
  exitCode = await Application.serveWith(createApp, arguments: args);
}
''';

const String _binDartisan = r'''
import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';

import '../bootstrap/app.dart';
import '../bootstrap/commands.dart';

/// Project-bound CLI: `dart run bin/dartisan.dart <command>`.
Future<void> main(List<String> args) async {
  exitCode = await DartisanRunner(createApp, commands: commands).execute(args);
}
''';

const String _bootstrapApi = r'''
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/models/user.dart';

import '../routes/api.dart';
import '../routes/console.dart';
import '../routes/web.dart';
import 'database.dart';
import 'jobs.dart';
import 'listeners.dart';
import 'migrations.dart';
import 'models.dart';
import 'policies.dart';
import 'seeders.dart';

/// Builds the (unbooted) application. [env] overrides win over `.env`.
Application createApp({String? basePath, Map<String, String>? env}) =>
    Application.configure(basePath: basePath ?? Directory.current.path)
        .withEnv(env ?? const <String, String>{})
        // DB_CONNECTION=mysql or mariadb (sqlite and pgsql are built in).
        .withDatabaseDrivers(databaseDrivers)
        .withMigrations(migrations)
        .withSeeders(seeders)
        .withModels(models)
        .withJobs(jobs)
        .withEvents(registerListeners)
        .withPolicies(registerPolicies)
        .withSchedule(consoleRoutes)
        .withRouting(api: apiRoutes, web: webRoutes, health: '/up')
        .withMiddleware((middleware) {
          middleware.use(const <Middleware>[
            RequestIdMiddleware(),
            SecurityHeadersMiddleware(),
            BodyLimitsMiddleware(),
            TrimStringsMiddleware(),
            ConvertEmptyStringsToNullMiddleware(),
          ]);
        })
        .withAuth((auth) {
          auth.token<User>('token', ModelUserProvider<User>(User.definition));
        })
        .withRateLimits((limiter) {
          limiter.define('login', (request) async {
            // Lowercased, as in Breeze's LoginRequest; an array or an
            // object sent as the email reads as ''.
            final email = (await request.string('email')).toLowerCase();
            // While the store of the limits is down (Redis, say), a login is
            // refused, not counted by each server for itself.
            return Limit.perMinute(5).by('$email|${request.ip}').failsClosed();
          });
          limiter.define(
            'register',
            (request) => Limit.perMinute(5).by(request.ip),
          );
        })
        .create();
''';

const String _bootstrapMinimal = r'''
import 'dart:io';

import 'package:daravel/daravel.dart';

import '../routes/api.dart';
import '../routes/console.dart';
import '../routes/web.dart';
import 'database.dart';
import 'jobs.dart';
import 'listeners.dart';
import 'migrations.dart';
import 'models.dart';
import 'policies.dart';
import 'seeders.dart';

/// Builds the (unbooted) application. [env] overrides win over `.env`.
Application createApp({String? basePath, Map<String, String>? env}) =>
    Application.configure(basePath: basePath ?? Directory.current.path)
        .withEnv(env ?? const <String, String>{})
        // DB_CONNECTION=mysql or mariadb (sqlite and pgsql are built in).
        .withDatabaseDrivers(databaseDrivers)
        .withMigrations(migrations)
        .withSeeders(seeders)
        .withModels(models)
        .withJobs(jobs)
        .withEvents(registerListeners)
        .withPolicies(registerPolicies)
        .withSchedule(consoleRoutes)
        .withRouting(api: apiRoutes, web: webRoutes, health: '/up')
        .withMiddleware((middleware) {
          middleware.use(const <Middleware>[
            RequestIdMiddleware(),
            SecurityHeadersMiddleware(),
            BodyLimitsMiddleware(),
          ]);
        })
        .create();
''';

const String _migrationsRegistry = r'''
// Migration registry (explicit, AOT-friendly).
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import '../database/migrations/m_0001_01_01_000000_create_users_table.dart';

// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<Migration> migrations = <Migration>[
  const CreateCacheTable(),
  const CreateJobsTable(),
  // Framework-provided: Laravel Pennant's `features` (feature flags).
  const CreateFeaturesTable(),
  const CreatePersonalAccessTokensTable(),
  // <dartisan:entries>
  const CreateUsersTable(),
  // </dartisan:entries>
];
''';

const String _emptyMigrations = r'''
// Migration registry (explicit, AOT-friendly).
import 'package:daravel/daravel.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<Migration> migrations = <Migration>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';

const String _seedersRegistry = r'''
// Seeder registry (explicit, AOT-friendly). The first entry is the root seeder.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import '../database/seeders/database_seeder.dart';

// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<Seeder> seeders = <Seeder>[
  // <dartisan:entries>
  const DatabaseSeeder(),
  // </dartisan:entries>
];
''';

const String _emptySeeders = r'''
// Seeder registry (explicit, AOT-friendly). The first entry is the root seeder.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<Seeder> seeders = <Seeder>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';

const String _modelsRegistry = r'''
// Model registry (explicit, AOT-friendly): read by `dartisan model:show`
// and `dartisan mcp:serve`.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import 'package:{{ package }}/app/models/user.dart';

// </dartisan:imports>

/// Maintained by `dartisan make:model`; entries may also be added by hand.
final List<ModelDefinition<Model>> models = <ModelDefinition<Model>>[
  // <dartisan:entries>
  User.definition,
  // </dartisan:entries>
];
''';

const String _modelsBarrel = r'''
/// Every model of the application in one import, with the relation path
/// getters `dartisan model:sync` writes next to each model
/// (`User.rels.posts.comments`). Maintained by `dartisan make:model`.
library;

// <dartisan:exports>
export 'user.dart';

// </dartisan:exports>
''';

const String _emptyModelsBarrel = r'''
/// Every model of the application in one import, with the relation path
/// getters `dartisan model:sync` writes next to each model
/// (`User.rels.posts.comments`). Maintained by `dartisan make:model`.
library;

// <dartisan:exports>
// </dartisan:exports>
''';

/// `bootstrap/database.dart`, as in the starter.
const String _databaseRegistry = r'''
// Database drivers (explicit, AOT-friendly): read by createApp and by
// `dartisan model:sync`, which syncs the models without compiling the rest
// of the application. sqlite and pgsql are built into package:daravel.
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';

/// The drivers by the connection `driver` they serve: `DB_CONNECTION=mysql`
/// or `mariadb`.
final Map<String, DatabaseDriverFactory> databaseDrivers = {
  'mysql': MySqlDriver.fromConfig,
  'mariadb': MySqlDriver.fromConfig,
};
''';

const String _emptyModels = r'''
// Model registry (explicit, AOT-friendly): read by `dartisan model:show`
// and `dartisan mcp:serve`.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Maintained by `dartisan make:model`; entries may also be added by hand.
final List<ModelDefinition<Model>> models = <ModelDefinition<Model>>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';

const String _jobsRegistry = r'''
// Job registry (explicit, AOT-friendly): name → factory from JSON.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<JobDefinition> jobs = <JobDefinition>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';

const String _policiesRegistry = r'''
// Policy registry: model type → policy (Gate::policy).
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import 'package:{{ package }}/app/models/user.dart';
import 'package:{{ package }}/app/policies/user_policy.dart';

// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
void registerPolicies(AuthorizationGate gate) {
  // <dartisan:entries>
  gate.policy<User>(const UserPolicy());
  // </dartisan:entries>
}
''';

const String _policiesRegistryEmpty = r'''
// Policy registry: model type → policy (Gate::policy).
import 'package:daravel/daravel.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
void registerPolicies(AuthorizationGate gate) {
  // <dartisan:entries>
  // </dartisan:entries>
}
''';

const String _listenersRegistry = r'''
// Listener registry: event → listeners (EventServiceProvider::$listen).
import 'package:daravel/daravel.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
void registerListeners(EventDispatcher events) {
  // <dartisan:entries>
  // </dartisan:entries>
}
''';

const String _commandsRegistry = r'''
// Console command registry (custom dartisan commands).
import 'package:dartisan_cli/dartisan_cli.dart';

// <dartisan:imports>
// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<CommandFactory> commands = <CommandFactory>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';

const String _apiRoutes = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/http/controllers/auth_controller.dart';
import 'package:{{ package }}/app/http/controllers/ping_controller.dart';
import 'package:{{ package }}/app/http/requests/login_request.dart';
import 'package:{{ package }}/app/http/requests/register_request.dart';
import 'package:{{ package }}/app/http/resources/user_resource.dart';

/// API routes, mounted under `/api`. A `postValidated` route validates its
/// form request and hands the handler the typed input; with `.returns()`
/// it also documents the route (`openapi:generate`, `client:flutter`).
void apiRoutes(Router router) {
  final auth = AuthController();

  router.get('/ping', PingController().ping).name('ping');
  router
      .postValidated('/auth/register', const RegisterRequest(), auth.register)
      .name('auth.register')
      .middleware([Mw.throttle('register')])
      .returns(AuthController.tokenSchema, name: 'AuthToken', shape: .raw);
  router
      .postValidated('/auth/login', const LoginRequest(), auth.login)
      .name('auth.login')
      .middleware([Mw.throttle('login')])
      .returns(
        AuthController.tokenSchema,
        name: 'AuthToken',
        shape: .raw,
        status: 200,
      );
  router.group((router) {
    router
        .get('/auth/me', auth.me)
        .name('auth.me')
        .returns(UserResource.schema, name: 'User');
    router
        .post('/auth/logout', auth.logout)
        .name('auth.logout')
        .returns(const <String, Object?>{}, status: 204);
  }, middleware: [Mw.auth()]);
}
''';

const String _apiRoutesMinimal = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/http/controllers/ping_controller.dart';

/// API routes, mounted under `/api`.
void apiRoutes(Router router) {
  router.get('/ping', PingController().ping).name('ping');
}
''';

const String _webRoutes = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/http/controllers/welcome_controller.dart';

/// Web routes (HTML), mounted at the root by `bootstrap/app.dart`.
void webRoutes(Router router) {
  final welcome = WelcomeController();

  router.get('/', welcome.index).name('welcome');
}
''';

const String _consoleRoutes = r'''
import 'package:daravel/daravel.dart';

/// Scheduled tasks: run `dartisan schedule:run` every minute from cron, or
/// `dartisan schedule:work` in the foreground.
void consoleRoutes(Schedule schedule) {
  schedule
      .call(() async {
        final pruned = await Auth.tokenGuard().pruneExpired();
        Log.info('Pruned $pruned expired access token(s).');
      })
      .named('tokens:prune')
      .dailyAt('03:00')
      .withoutOverlapping();
}
''';

const String _consoleRoutesMinimal = r'''
import 'package:daravel/daravel.dart';

/// Scheduled tasks (`dartisan schedule:list`).
void consoleRoutes(Schedule schedule) {}
''';

const String _pingController = r'''
import 'package:daravel/daravel.dart';

final class PingController {
  /// `GET /api/ping`
  Object? ping(Request request) => <String, Object?>{
    'message': 'pong',
    'time': now().toUtc().toIso8601String(),
  };
}
''';

const String _userModel = r'''
import 'package:daravel/daravel.dart';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password', 'remember_token'],
    casts: {
      'email_verified_at': Cast.dateTime,
      'created_at': Cast.dateTime,
      'updated_at': Cast.dateTime,
    },
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  // <dartisan:statics>
  static ModelQuery<User> query() => definition.query();
  static Future<User?> find(Object id) => query().find(id);
  static Future<User> findOrFail(Object id) => query().findOrFail(id);
  static Future<User> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static Future<ModelCollection<User>> all() => query().get();
  static ModelQuery<User> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  /// The columns of `users`, for typed queries: `User.cols.id`.
  static const cols = (
    id: ModelColumn<User, int>('id'),
    name: ModelColumn<User, String>('name'),
    email: ModelColumn<User, String>('email'),
    emailVerifiedAt: ModelColumn<User, DateTime?>('email_verified_at'),
    password: ModelColumn<User, String>('password'),
    rememberToken: ModelColumn<User, String?>('remember_token'),
    createdAt: ModelColumn<User, DateTime?>('created_at'),
    updatedAt: ModelColumn<User, DateTime?>('updated_at'),
  );
  int get id => getAttr('id');
  String get name => getAttr('name');
  set name(String value) => setAttr('name', value);
  String get email => getAttr('email');
  set email(String value) => setAttr('email', value);
  DateTime? get emailVerifiedAt => getAttr('email_verified_at');
  set emailVerifiedAt(DateTime? value) => setAttr('email_verified_at', value);
  String get password => getAttr('password');
  set password(String value) => setAttr('password', value);
  DateTime? get createdAt => getAttr('created_at');
  DateTime? get updatedAt => getAttr('updated_at');

  /// Creates and saves a `User` (`create` with a map, checked by
  /// the compiler): a `required` column has no default.
  static Future<User> createWith({
    required String name,
    required String email,
    required String password,
  }) => definition.query().create(<String, Object?>{
    'name': name,
    'email': email,
    'password': password,
  });

  /// [createWith] without saving (`make`).
  static User makeWith({
    required String name,
    required String email,
    required String password,
  }) => definition.query().make(<String, Object?>{
    'name': name,
    'email': email,
    'password': password,
  });

  /// Fills the given columns (`fill`).
  User fillWith({String? name, String? email, String? password}) {
    fill(<String, Object?>{
      'name': ?name,
      'email': ?email,
      'password': ?password,
    });
    return this;
  }

  /// Updates the given columns and saves (`update`).
  Future<bool> updateWith({String? name, String? email, String? password}) =>
      update(<String, Object?>{
        'name': ?name,
        'email': ?email,
        'password': ?password,
      });
  // </dartisan:accessors>
}
''';

const String _authController = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/http/requests/login_request.dart';
import 'package:{{ package }}/app/http/requests/register_request.dart';
import 'package:{{ package }}/app/http/resources/user_resource.dart';
import 'package:{{ package }}/app/models/user.dart';

/// Token authentication (Sanctum-style personal access tokens). The routes
/// validate the input (`postValidated` in `routes/api.dart`) and hand each
/// handler its form request's typed input.
final class AuthController {
  /// JSON Schema of the register and login responses, for `.returns(...)`.
  static const Map<String, Object?> tokenSchema = {
    'title': 'AuthToken',
    'type': 'object',
    'required': ['user', 'token', 'token_type'],
    'properties': {
      'user': UserResource.schema,
      'token': {'type': 'string'},
      'token_type': {
        'type': 'string',
        'enum': ['Bearer'],
      },
    },
  };

  Future<Object?> register(Request request, RegisterInput data) async {
    // Hash before the transaction so the expensive work holds no locks.
    final password = await Hash.make(data.password);
    // The user and its first token commit together, or not at all.
    final (user, token) = await DB.transaction(() async {
      final user = await User.createWith(
        name: data.name,
        email: data.email,
        password: password,
      );
      return (user, await Auth.issueToken(user, 'api'));
    });
    return Response.created(<String, Object?>{
      'user': UserResource(user),
      'token': token.plainTextToken,
      'token_type': 'Bearer',
    });
  }

  Future<Object?> login(Request request, LoginInput data) async {
    final user = await Auth.retrieveByCredentials<User>({
      LoginRequest.email: data.email,
      LoginRequest.password: data.password,
    });
    if (user == null) {
      throw ValidationException.withMessages({
        LoginRequest.email: ['These credentials do not match our records.'],
      });
    }
    final token = await Auth.issueToken(user, 'api');
    return <String, Object?>{
      'user': UserResource(user),
      'token': token.plainTextToken,
      'token_type': 'Bearer',
    };
  }

  Future<Object?> me(Request request) async =>
      UserResource(await request.user<User>() ?? abort(401));

  Future<Object?> logout(Request request) async {
    await Auth.tokenGuard().revokeCurrent();
    return Response.noContent();
  }
}
''';

const String _registerRequest = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/models/user.dart';

/// Validates `POST /api/auth/register`.
final class RegisterRequest extends FormRequest<RegisterInput> {
  const RegisterRequest();

  /// One `Field` per input; `dartisan request:sync` writes the typed
  /// getters of [RegisterInput] from them.
  static const name = Field<String>('name');
  static const email = Field<String>('email');
  static const password = Field<String>('password');

  @override
  Map<String, Object> rules(Request request) => {
    name: Rules.required().string().max(255),
    email: [
      Rules.required().email().max(255),
      Rules.of(User.definition).unique(User.cols.email),
    ],
    password: Rules.required().password(min: 8).confirmed(),
  };
}

// <dartisan:input>
// </dartisan:input>
''';

const String _loginRequest = r'''
import 'package:daravel/daravel.dart';

/// Validates `POST /api/auth/login`.
final class LoginRequest extends FormRequest<LoginInput> {
  const LoginRequest();

  /// One `Field` per input; `dartisan request:sync` writes the typed
  /// getters of [LoginInput] from them.
  static const email = Field<String>('email');
  static const password = Field<String>('password');

  @override
  Map<String, Object> rules(Request request) => {
    email: Rules.required().email(),
    password: Rules.required().string(),
  };
}

// <dartisan:input>
// </dartisan:input>
''';

const String _userResource = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/models/user.dart';

final class UserResource extends JsonResource<User> {
  UserResource(super.resource);

  /// JSON Schema of [toArray], for `.returns(...)`.
  static const Map<String, Object?> schema = {
    'title': 'User',
    'type': 'object',
    'required': ['id', 'name', 'email'],
    'properties': {
      'id': {'type': 'integer'},
      'name': {'type': 'string'},
      'email': {'type': 'string', 'format': 'email'},
      'created_at': {
        'type': ['string', 'null'],
        'format': 'date-time',
      },
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'name': resource.name,
    'email': resource.email,
    'created_at': resource.createdAt,
  };
}
''';

const String _userPolicy = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/models/user.dart';

final class UserPolicy extends Policy<User> {
  const UserPolicy();

  @override
  Object? view(Authenticatable? user, User model) => true;

  @override
  Object? update(Authenticatable? user, User model) =>
      user is User && user.id == model.id;
}
''';

const String _usersMigration = r'''
import 'package:daravel/daravel.dart';

final class CreateUsersTable extends Migration {
  const CreateUsersTable();

  @override
  String get name => '0001_01_01_000000_create_users_table';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('users', (table) {
    table.id();
    table.string('name');
    table.string('email').unique();
    table.timestamp('email_verified_at').nullable();
    table.string('password');
    table.rememberToken();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('users');
}
''';

const String _userFactory = r'''
import 'package:daravel/daravel.dart';
import 'package:{{ package }}/app/models/user.dart';

/// Users with a shared, pre-computed password hash (hashing is slow).
ModelFactory<User> userFactory({required String passwordHash, Faker? faker}) =>
    ModelFactory(
      User.definition,
      (f) => {'name': f.name(), 'email': f.email(), 'password': passwordHash},
      faker: faker,
    );
''';

const String _databaseSeeder = r'''
import 'package:daravel/daravel.dart';

import '../factories/user_factory.dart';

final class DatabaseSeeder extends Seeder {
  const DatabaseSeeder();

  @override
  Future<void> run() async {
    final password = await Hash.make('password');
    await userFactory(passwordHash: password)
        .create({'name': 'Test User', 'email': 'test@example.com'});
  }
}
''';

const String _authTest = r'''
import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../../bootstrap/app.dart';

void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    app = await bootTestApp(createApp);
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });

  tearDown(() => app.shutdown());

  test('register, me and logout', () async {
    final registered = (await client.post(
      '/api/auth/register',
      json: {
        'name': 'Ana',
        'email': 'ana@example.com',
        'password': 'secret-123',
        'password_confirmation': 'secret-123',
      },
    )).assertCreated().assertJsonPath('user.email', 'ana@example.com');
    final token = registered.jsonMap['token'] as String;

    (await client.get('/api/auth/me')).assertUnauthorized();
    (await client.withToken(token).get('/api/auth/me'))
        .assertOk()
        .assertJsonPath('data.name', 'Ana');
    (await client.withToken(token).post('/api/auth/logout')).assertNoContent();
    (await client.withToken(token).get('/api/auth/me')).assertUnauthorized();
  });
}
''';

const String _architectureTest = r'''
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// Architecture rules (`dart run bin/dartisan.dart lint` runs the same).
void main() {
  test('passes every Daravel lint rule', expectLintClean);
  test('keeps no mutable static state in lib/app', expectNoMutableStatics);
  test(
    'registers every migration, seeder, job and command',
    expectRegistryComplete,
  );
}
''';

const String _pingTest = r'''
import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../../bootstrap/app.dart';

void main() {
  late Application app;

  setUp(() async {
    app = await bootTestApp(createApp);
  });

  tearDown(() => app.shutdown());

  test('GET /api/ping answers pong', () async {
    (await TestClient(app).get('/api/ping'))
        .assertOk()
        .assertJsonPath('message', 'pong');
  });
}
''';

const String _dartTestYaml = r'''
# Test tags (`dartisan test --conformance`, `dart test --tags conformance`).
tags:
  conformance:
  security:
''';

const String _conformanceTest = r'''
@Tags(['conformance'])
library;

import 'package:daravel/daravel.dart';
import 'package:daravel_test/conformance.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../../bootstrap/app.dart';

/// Keeps this API on Laravel's wire format (validation errors, auth
/// messages, Sanctum tokens), so Laravel clients and a Laravel app sharing
/// the database keep working. Run with `dartisan test --conformance`.
void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    app = await bootTestApp(createApp);
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });

  tearDown(() => app.shutdown());

  test('422 bodies are Laravel validation errors', () async {
    final res = await client.post('/api/auth/register', json: {});
    res.assertUnprocessable();
    expect(res.json, isLaravelValidationError());
  });

  test('401 and 404 use Laravel messages', () async {
    expect(
      (await client.get('/api/auth/me')).json,
      isLaravelErrorBody(LaravelContract.unauthenticated),
    );
    expect(
      (await client.get('/api/nope')).json,
      isLaravelErrorBody(LaravelContract.routeNotFound('api/nope')),
    );
  });

  test('tokens are Sanctum tokens', () async {
    final res = await client.post(
      '/api/auth/register',
      json: {
        'name': 'Ana',
        'email': 'ana@example.com',
        'password': 'secret-123',
        'password_confirmation': 'secret-123',
      },
    );
    res.assertCreated();
    expect(
      res.jsonMap['token'],
      matches(LaravelContract.sanctumPlainTextToken),
    );
  });
}
''';

const String _dockerCompose = r'''
# Local stack: the app (built from Dockerfile) and Postgres 16.
#   docker compose up --build
services:
  app:
    build: .
    ports:
      - "8080:8080"
    # Stopped, the server answers the requests in flight for up to
    # SHUTDOWN_TIMEOUT; Compose kills it after stop_grace_period (10 s
    # unless set). Keep the grace period above the timeout, two seconds
    # more with APP_ISOLATES above 1; embedded workers stop within the
    # same timeout.
    stop_grace_period: 35s
    environment:
      APP_KEY: "${APP_KEY:?set APP_KEY (dartisan key:generate)}"
      SHUTDOWN_TIMEOUT: 30s
      DB_CONNECTION: pgsql
      DB_HOST: db
      DB_PORT: "5432"
      DB_DATABASE: app
      DB_USERNAME: app
      DB_PASSWORD: secret
    depends_on:
      db:
        condition: service_healthy
  db:
    image: postgres:16
    environment:
      POSTGRES_DB: app
      POSTGRES_USER: app
      POSTGRES_PASSWORD: secret
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U app -d app"]
      interval: 2s
      retries: 15
    volumes:
      - db:/var/lib/postgresql/data
volumes:
  db:
''';

const String _ciWorkflow = r'''
name: CI

on:
  push:
  pull_request:

jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: dart-lang/setup-dart@v1
        with:
          sdk: stable
      - run: dart pub get
      # package:sqlite3's build hook downloads the SQLite library from
      # GitHub on the first Dart run of a fresh checkout, and a failed
      # download fails that step. The library is kept between runs (the
      # hook checks its hash before using it), and the hook runs here once,
      # with one retry, before the steps that need it.
      - name: Restore the SQLite library
        id: sqlite3
        uses: actions/cache/restore@caa296126883cff596d87d8935842f9db880ef25 # v5.1.0
        with:
          path: .dart_tool/hooks_runner/shared/sqlite3/build/download-*
          key: sqlite3-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('pubspec.lock') }}
      - name: Run the sqlite3 build hook (one retry)
        run: |
          probe=.dart_tool/sqlite3_hook_probe.dart
          trap 'rm -f "$probe"' EXIT
          echo 'void main() {}' > "$probe"
          if dart run "$probe"; then
            exit 0
          fi
          echo "::warning::The sqlite3 build hook failed (its download); retrying once."
          sleep 10
          dart run "$probe"
      - name: Keep the SQLite library
        if: steps.sqlite3.outputs.cache-hit != 'true'
        uses: actions/cache/save@caa296126883cff596d87d8935842f9db880ef25 # v5.1.0
        with:
          path: .dart_tool/hooks_runner/shared/sqlite3/build/download-*
          key: sqlite3-${{ runner.os }}-${{ runner.arch }}-${{ hashFiles('pubspec.lock') }}
      # The environment and the database of a development machine:
      # model:sync compares the models with the migrated tables, and
      # names:sync the names with the routes of that environment.
      - run: cp .env.example .env
      - run: dart run bin/dartisan.dart migrate
      # Generated code, lints, format, analysis and tests: what
      # `dartisan check` runs on your machine.
      - run: dart run bin/dartisan.dart check
      - name: Laravel conformance
        run: dart run bin/dartisan.dart test --conformance
      - name: Native bundle
        run: dart build cli -t bin/server.dart -o build/server
''';

/// Same as `apps/daravel_starter/lib/resources/views/welcome_page.dart`
/// (kept identical by `test/s12_test.dart`).
const String _welcomePage = r"""
import 'dart:convert';

import 'package:daravel/daravel.dart'
    show daravelFaviconDataUri, daravelLogoDataUri;

/// Renders the welcome landing page served at `/`.
///
/// Views are plain Dart until the Blade-compatible compiler lands.
/// Every dynamic value passes through [escape] so the page is XSS-safe.
///
/// The "Aurora" look: a dark canvas with three slowly drifting, blurred
/// blobs behind glass cards. The page is self-contained (inline CSS, no
/// script, no web fonts): the font names fall back to the system's. The
/// blobs move only under `prefers-reduced-motion: no-preference`, and on
/// screens of 640px and less they neither blur nor move.
String welcomePage({
  required String appName,
  required String environment,
  required String dartVersion,
  required String frameworkVersion,
  required String requestId,
}) {
  final name = escape(appName);
  return '''
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark">
<title>$name</title>
<link rel="icon" type="image/png" href="$daravelFaviconDataUri">
<style>
  :root {
    --obsidian: #040207; --ink: #0b0712; --ink-2: #120b1c; --mist: #f9f6fa;
    --indigo: #4632c9; --violet: #9965e8; --lavender: #af98e4; --plum: #41234e;
    --terracotta: #c96b4b; --terracotta-light: #e28a69;
    --fg: #f3eef8; --fg-muted: #a79cb6; --on-mist: #1b1325; --on-mist-muted: #4a3f58;
    --success: #7fd69a; --line: rgb(255 255 255 / .1);
    --sans: "Inter", ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
    --display: "Plus Jakarta Sans", ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
    --mono: "Geist Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  }
  * { box-sizing: border-box; }
  html { background: var(--ink); color-scheme: dark; }
  body { margin: 0; min-height: 100vh; color: var(--fg); font: 16px/1.6 var(--sans);
         -webkit-font-smoothing: antialiased; }
  a { color: var(--lavender); text-decoration: none; text-underline-offset: 3px; }
  a:hover { text-decoration: underline; }
  :focus-visible { outline: 2px solid var(--lavender); outline-offset: 2px; }
  code { font-family: var(--mono); font-size: .875em; background: var(--ink-2);
         border: 1px solid var(--line); border-radius: .375rem; padding: .1em .35em; }

  .aurora { position: fixed; inset: 0; z-index: -10; pointer-events: none; overflow: hidden;
            background: radial-gradient(70% 50% at 50% -12%, rgb(153 101 232 / .16), transparent 72%); }
  .aurora i { position: absolute; display: block; border-radius: 9999px; }
  .aurora i:nth-child(1) { top: -38vmax; left: -24vmax; width: 76vmax; height: 76vmax;
    background: radial-gradient(closest-side, rgb(153 101 232 / .3), rgb(153 101 232 / .09) 55%, transparent); }
  .aurora i:nth-child(2) { top: 6vh; right: -42vmax; width: 86vmax; height: 86vmax;
    background: radial-gradient(closest-side, rgb(65 35 78 / .8), rgb(65 35 78 / .28) 55%, transparent); }
  .aurora i:nth-child(3) { bottom: -44vmax; left: 16vw; width: 66vmax; height: 66vmax;
    background: radial-gradient(closest-side, rgb(201 107 75 / .15), transparent); }
  @media (min-width: 641px) {
    .aurora i { filter: blur(48px); }
  }
  @media (min-width: 641px) and (prefers-reduced-motion: no-preference) {
    .aurora i { animation: aurora-drift 34s ease-in-out infinite alternate; will-change: transform; }
    .aurora i:nth-child(2) { animation-duration: 43s; animation-direction: alternate-reverse; }
    .aurora i:nth-child(3) { animation-duration: 38s; animation-delay: -14s; }
  }
  @keyframes aurora-drift {
    0% { transform: translate3d(0, 0, 0) scale(1); }
    50% { transform: translate3d(4vw, 3vh, 0) scale(1.06); }
    100% { transform: translate3d(-3vw, 6vh, 0) scale(.96); }
  }

  .glass { position: relative; border: 1px solid var(--line); border-radius: 1rem;
    background: linear-gradient(to bottom, rgb(255 255 255 / .04), transparent 7rem), rgb(255 255 255 / .05);
    -webkit-backdrop-filter: blur(24px); backdrop-filter: blur(24px);
    box-shadow: 0 32px 64px -24px var(--obsidian), 0 0 80px -24px rgb(153 101 232 / .45); }
  @supports not ((backdrop-filter: blur(1px)) or (-webkit-backdrop-filter: blur(1px))) {
    .glass, .agent.glass { background: var(--ink); }
  }

  .nav { position: sticky; top: .75rem; z-index: 10; width: min(1088px, calc(100% - 1.5rem));
    margin: .75rem auto 0; display: flex; align-items: center; gap: .75rem;
    padding: .375rem .5rem .375rem .375rem; border-radius: 9999px; color: var(--on-mist);
    background: rgb(249 246 250 / .9);
    -webkit-backdrop-filter: blur(16px) saturate(1.4); backdrop-filter: blur(16px) saturate(1.4);
    box-shadow: inset 0 1px 0 rgb(255 255 255 / .8), 0 0 0 1px rgb(255 255 255 / .1),
      0 12px 32px -12px rgb(4 2 7 / .9), 0 0 56px -14px rgb(153 101 232 / .6); }
  .nav :focus-visible { outline-color: var(--indigo); }
  .brand { display: flex; align-items: center; gap: .625rem; min-width: 0;
           font: 700 1rem/1.2 var(--display); letter-spacing: -.01em; }
  .brand span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .tile { flex: none; width: 2.5rem; height: 2.5rem; border-radius: .75rem; overflow: hidden;
          background: var(--obsidian);
          box-shadow: 0 0 0 1px rgb(4 2 7 / .2), 0 6px 20px -6px rgb(70 50 201 / .8); }
  .tile img { display: block; width: 100%; height: 100%; }
  .links { display: flex; gap: .125rem; margin-left: auto; }
  .links a { color: var(--on-mist); font-size: .9375rem; font-weight: 500;
             padding: .4375rem .875rem; border-radius: 9999px; }
  .links a:hover { color: var(--indigo); background: rgb(70 50 201 / .08); text-decoration: none; }
  .env { flex: none; display: inline-flex; align-items: center; gap: .5rem;
         padding: .4375rem .875rem; border-radius: 9999px; font-size: .875rem;
         color: var(--on-mist-muted); background: rgb(27 19 37 / .06); }
  .dot { width: .5rem; height: .5rem; border-radius: 9999px; background: var(--success);
         box-shadow: 0 0 0 3px rgb(127 214 154 / .25); }

  main { width: min(1088px, calc(100% - 2.5rem)); margin: 0 auto;
         padding: clamp(3.5rem, 9vw, 6.5rem) 0 2.5rem; }
  .status { display: inline-flex; align-items: center; gap: .625rem; padding: .375rem .875rem;
            border-radius: 9999px; font-size: .875rem; color: var(--fg); }
  h1 { font: 800 clamp(2.5rem, 6.4vw, 4.5rem)/1.04 var(--display); letter-spacing: -.035em;
       margin: 1.5rem 0 1.25rem; color: var(--lavender); }
  @supports ((-webkit-background-clip: text) or (background-clip: text)) {
    h1 span { background: linear-gradient(100deg, var(--lavender) 10%, var(--terracotta-light) 95%);
              -webkit-background-clip: text; background-clip: text; color: transparent; }
  }
  .lead { font-size: clamp(1.0625rem, 1.6vw, 1.1875rem); color: var(--fg-muted);
          max-width: 36rem; margin: 0 0 2rem; }
  .actions { display: flex; flex-wrap: wrap; gap: .75rem; }
  .btn { display: inline-flex; align-items: center; padding: .75rem 1.25rem; border-radius: .75rem;
         font-weight: 600; font-size: .9375rem; color: var(--fg); }
  .btn:hover { text-decoration: none; }
  .btn-primary { background: var(--indigo);
    box-shadow: inset 0 1px 0 rgb(255 255 255 / .18), 0 12px 32px -12px rgb(70 50 201 / .9); }
  .btn.glass { border-radius: .75rem; }

  .agent { display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1.2fr); gap: .5rem 3rem;
           align-items: end; margin-top: clamp(2.5rem, 6vw, 4rem); padding: 1.75rem 2rem;
           border-color: rgb(175 152 228 / .38);
           background: linear-gradient(110deg, rgb(70 50 201 / .2), rgb(153 101 232 / .08) 45%, rgb(201 107 75 / .1)),
             rgb(255 255 255 / .04);
           box-shadow: 0 32px 64px -24px var(--obsidian), 0 0 96px -20px rgb(153 101 232 / .6); }
  .agent::before { content: ""; position: absolute; top: -1px; left: 2rem; right: 2rem; height: 1px;
    background: linear-gradient(90deg, transparent, var(--lavender), var(--terracotta-light), transparent); }
  .agent .tag { display: inline-flex; align-items: center; gap: .5rem; margin: 0 0 .625rem; padding: .25rem .75rem;
         border-radius: 9999px; font-size: .8125rem; font-weight: 600; color: var(--lavender);
         background: rgb(175 152 228 / .12); border: 1px solid rgb(175 152 228 / .25); }
  .agent h2 { font: 800 clamp(1.5rem, 2.6vw, 1.875rem)/1.15 var(--display); letter-spacing: -.02em;
              margin: 0 0 .625rem; color: var(--fg); }
  .agent p { margin: 0; color: var(--fg-muted); font-size: .9375rem; }
  .agent .connect { grid-column: 1 / -1; margin-top: 1rem; }
  .agent .label { display: block; margin-bottom: .375rem; font-size: .8125rem; font-weight: 600; color: var(--fg-muted); }
  .agent pre { width: fit-content; max-width: 100%; margin: 0 0 .75rem; border-color: rgb(175 152 228 / .3); }
  .agent pre code { -webkit-user-select: all; user-select: all; }
  .agent pre span { white-space: nowrap; }
  .agent .more { font-size: .875rem; }
  .agent .more a { font-weight: 600; }

  .grid { display: grid; gap: 1rem; margin-top: clamp(3rem, 7vw, 5rem);
          grid-template-columns: repeat(2, minmax(0, 1fr)) minmax(0, 1.1fr); }
  .card { display: flex; flex-direction: column; gap: .375rem; padding: 1.375rem 1.5rem 1.5rem;
          color: var(--fg); overflow: hidden; }
  .card h2 { font: 700 1.0625rem/1.35 var(--display); letter-spacing: -.01em; margin: 0; }
  .card p { margin: 0; color: var(--fg-muted); font-size: .9375rem; }
  a.card:hover { text-decoration: none; border-color: rgb(255 255 255 / .2); }
  a.card::after { content: ""; position: absolute; inset: 0; border-radius: inherit; pointer-events: none;
    background: radial-gradient(70% 90% at 80% 0%, rgb(175 152 228 / .14), transparent 70%); opacity: 0; }
  a.card:hover::after { opacity: 1; }
  .card .to { margin-top: auto; padding-top: .75rem; color: var(--lavender); font-size: .875rem; font-weight: 500; }
  a.card:hover .to { text-decoration: underline; }
  .steps { grid-column: 3; grid-row: 1 / span 2; }
  .api { grid-column: 1 / -1; }
  pre { margin: .5rem 0 0; padding: 1rem 1.25rem; overflow-x: auto; background: var(--obsidian);
        border: 1px solid var(--line); border-radius: .75rem; font: .8125rem/1.8 var(--mono); color: var(--fg); }
  pre code { font-size: inherit; background: none; border: 0; padding: 0; }
  pre .c { color: var(--fg-muted); }

  footer { width: min(1088px, calc(100% - 2.5rem)); margin: 0 auto; padding: 1.5rem 0 2.5rem;
           display: flex; flex-wrap: wrap; justify-content: space-between; gap: .5rem 1.5rem;
           border-top: 1px solid var(--line); color: var(--fg-muted); font-size: .875rem; }
  footer div { display: flex; flex-wrap: wrap; gap: .5rem 1.25rem; }

  @media (prefers-reduced-motion: no-preference) {
    .agent, .grid > * { animation: rise .22s cubic-bezier(.2, .8, .2, 1) both; }
    a.card::after { transition: opacity .2s ease; }
  }
  @media (hover: hover) and (prefers-reduced-motion: no-preference) {
    a.card, .btn { transition: translate .2s ease, border-color .2s ease, box-shadow .2s ease; }
    a.card:hover { translate: 0 -2px;
      box-shadow: 0 32px 64px -24px var(--obsidian), 0 0 96px -20px rgb(153 101 232 / .6); }
    .btn:hover { translate: 0 -1px; }
  }
  @keyframes rise { from { opacity: 0; transform: translate(0, .5rem) scale(.96); } }
  @media (max-width: 960px) {
    .agent { grid-template-columns: minmax(0, 1fr); align-items: start; }
    .agent .connect { margin-top: .5rem; }
    .grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
    .steps { grid-column: 1 / -1; grid-row: auto; }
  }
  @media (max-width: 640px) {
    .glass { -webkit-backdrop-filter: blur(16px); backdrop-filter: blur(16px); }
    .links { display: none; }
    .env { margin-left: auto; }
    .grid { grid-template-columns: minmax(0, 1fr); }
    .agent { padding: 1.375rem 1.25rem; }
    .agent::before { left: 1.25rem; right: 1.25rem; }
    .agent pre { white-space: pre-wrap; }
  }
</style>
</head>
<body>
<div class="aurora" aria-hidden="true"><i></i><i></i><i></i></div>

<header class="nav">
  <div class="brand"><div class="tile"><img src="$daravelLogoDataUri" alt="Daravel logo" width="40" height="40"></div><span>$name</span></div>
  <nav class="links" aria-label="Daravel">
    <a href="https://daravel.dev">Guide</a>
    <a href="https://mcp.daravel.dev">MCP</a>
    <a href="https://github.com/daravel-dev/daravel">GitHub</a>
  </nav>
  <div class="env" title="APP_ENV"><span class="dot"></span>${escape(environment)}</div>
</header>

<main>
  <div class="status glass"><span class="dot"></span>Running on Daravel ${escape(frameworkVersion)}</div>
  <h1><span>Batteries included,<br>compiled to native Dart.</span></h1>
  <p class="lead">Your application is up. Read the guide, give your coding agent the docs, or
  scaffold your first model with <code>dartisan</code>.</p>
  <div class="actions">
    <a class="btn btn-primary" href="https://daravel.dev">Read the guide</a>
    <a class="btn glass" href="https://github.com/daravel-dev/daravel">Browse the source</a>
  </div>

  <section class="agent glass" aria-labelledby="agent">
    <div>
      <p class="tag">MCP &middot; free, no account</p>
      <h2 id="agent">Give your coding agent the Daravel docs</h2>
    </div>
    <p>The latest guide, from the main branch, in English and Indonesian, as a read-only MCP server at
    <code>https://mcp.daravel.dev/mcp</code>. Your agent searches and reads it with
    <code>docs_search</code>, <code>docs_read</code>, <code>docs_pages</code> and <code>conventions</code>.</p>
    <div class="connect">
      <span class="label">Add it to Claude Code</span>
<pre><code><span>claude mcp add</span> <span>--scope user</span> <span>--transport http</span> <span>daravel-docs</span> <span>https://mcp.daravel.dev/mcp</span></code></pre>
      <p class="more">Other clients take the URL as a remote (Streamable HTTP) server.
      <a href="https://mcp.daravel.dev">mcp.daravel.dev</a> shows the rest.</p>
    </div>
  </section>

  <div class="grid">
    <a class="card glass" href="https://daravel.dev">
      <h2>Guide</h2>
      <p>Routing, validation, the ORM, auth, queues, testing and deployment, in English and Indonesian.</p>
      <span class="to">daravel.dev</span>
    </a>
    <a class="card glass" href="https://daravel.dev/docs/1.x/dartisan.html#ai-coding-agents-mcp">
      <h2>This project, to your agent</h2>
      <p><code>dartisan mcp:serve</code> is the local counterpart: it also knows this project's routes, schema, models and logs.</p>
      <span class="to">daravel.dev/docs/1.x/dartisan.html</span>
    </a>
    <a class="card glass" href="https://daravel.dev/parity.html">
      <h2>Laravel &harr; Daravel</h2>
      <p>Routing, validation, migrations and tests, side by side.</p>
      <span class="to">daravel.dev/parity.html</span>
    </a>
    <a class="card glass" href="https://github.com/daravel-dev/daravel">
      <h2>Source on GitHub</h2>
      <p>The framework, the <code>dartisan</code> CLI, the testing toolkit and this starter.</p>
      <span class="to">github.com/daravel-dev/daravel</span>
    </a>
    <div class="card glass steps">
      <h2>Next steps</h2>
<pre><code><span class="c"># serve, with hot reload</span>
dartisan serve --watch

<span class="c"># a model with its migration,</span>
<span class="c"># factory, seeder and controller</span>
dartisan make:model Post --all
dartisan migrate --seed

dartisan route:list
dartisan test
dartisan build <span class="c"># native AOT bundle</span></code></pre>
    </div>
    <div class="card glass api">
      <h2>Try the API</h2>
      <p><a href="/api/ping"><code>GET /api/ping</code></a>, <a href="/up"><code>GET /up</code></a> and
      <a href="/up/ready"><code>GET /up/ready</code></a> answer JSON with a request id.
      Locally, <a href="/docs/api">/docs/api</a> lists every route with its schemas and lets you send requests.</p>
    </div>
  </div>
</main>

<footer>
  <div>
    <span>Daravel ${escape(frameworkVersion)}</span>
    <span>Dart ${escape(dartVersion)}</span>
    <span>APP_ENV=${escape(environment)}</span>
    <span>Request ${escape(requestId)}</span>
  </div>
  <span>This page is <code>lib/resources/views/welcome_page.dart</code></span>
</footer>
</body>
</html>
''';
}

/// HTML-escapes [value] (same character set as Laravel's `e()` helper).
String escape(String value) =>
    const HtmlEscape(HtmlEscapeMode.element)
        .convert(value)
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&#39;');
""";

const String _welcomeController = r'''
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:{{ package }}/resources/views/welcome_page.dart';

/// Serves the welcome landing page at `/` (Laravel's `welcome.blade.php`).
///
/// Browsers get the HTML page; clients asking for JSON (`Accept:
/// application/json`) get a short status document instead.
final class WelcomeController {
  static const String frameworkVersion = daravelVersion;

  Future<Object?> index(Request request) async {
    final app = Config.section<AppConfig>();
    if (request.expectsJson) {
      return <String, Object?>{
        'app': app.name,
        'env': app.env,
        'daravel': frameworkVersion,
      };
    }
    return Response.html(
      welcomePage(
        appName: app.name,
        environment: app.env,
        dartVersion: Platform.version.split(' ').first,
        frameworkVersion: frameworkVersion,
        requestId: request.id,
      ),
    );
  }
}
''';

// What names:sync writes for each template (the e2e test runs
// names:sync --check on a new project, so these stay in step).
const String _namesApi = r'''
import 'package:daravel/daravel.dart';

// <dartisan:names>
/// The named routes, as URL builders (written by `dartisan names:sync`).
abstract final class Routes {
  /// `POST /api/auth/login` (`auth.login`).
  static String authLogin({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('auth.login', params: {}, query: query, absolute: absolute);

  /// `POST /api/auth/logout` (`auth.logout`).
  static String authLogout({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('auth.logout', params: {}, query: query, absolute: absolute);

  /// `GET|HEAD /api/auth/me` (`auth.me`).
  static String authMe({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('auth.me', params: {}, query: query, absolute: absolute);

  /// `POST /api/auth/register` (`auth.register`).
  static String authRegister({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('auth.register', params: {}, query: query, absolute: absolute);

  /// `GET|HEAD /docs/api` (`daravel.api-docs`).
  static String daravelApiDocs({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl(
    'daravel.api-docs',
    params: {},
    query: query,
    absolute: absolute,
  );

  /// `GET|HEAD /docs/api.json` (`daravel.api-docs.json`).
  static String daravelApiDocsJson({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl(
    'daravel.api-docs.json',
    params: {},
    query: query,
    absolute: absolute,
  );

  /// `GET|HEAD /api/ping` (`ping`).
  static String ping({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('ping', params: {}, query: query, absolute: absolute);

  /// `GET|HEAD /` (`welcome`).
  static String welcome({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('welcome', params: {}, query: query, absolute: absolute);
}

/// The route names, for APIs that take a name (written by `dartisan names:sync`).
abstract final class RouteNames {
  static const authLogin = 'auth.login';
  static const authLogout = 'auth.logout';
  static const authMe = 'auth.me';
  static const authRegister = 'auth.register';
  static const daravelApiDocs = 'daravel.api-docs';
  static const daravelApiDocsJson = 'daravel.api-docs.json';
  static const ping = 'ping';
  static const welcome = 'welcome';
}

/// The abilities: `Gate.define` names, then the policy abilities (written by `dartisan names:sync`).
abstract final class Abilities {
  static const create = Ability('create');
  static const delete = Ability('delete');
  static const forceDelete = Ability('forceDelete');
  static const restore = Ability('restore');
  static const update = Ability('update');
  static const view = Ability('view');
  static const viewAny = Ability('viewAny');
}

/// The named rate limiters, for `Mw.throttle(...)` (written by `dartisan names:sync`).
abstract final class RateLimiters {
  static const login = 'login';
  static const register = 'register';
}

/// The configured auth guards (written by `dartisan names:sync`).
abstract final class Guards {
  static const token = 'token';
}

/// The configured storage disks (written by `dartisan names:sync`).
abstract final class Disks {
  static const local = 'local';
  static const public = 'public';
}

/// The configured database connections (written by `dartisan names:sync`).
abstract final class Connections {
  static const mariadb = 'mariadb';
  static const mysql = 'mysql';
  static const pgsql = 'pgsql';
  static const sqlite = 'sqlite';
}
// </dartisan:names>
''';

const String _namesMinimal = r'''
import 'package:daravel/daravel.dart';

// <dartisan:names>
/// The named routes, as URL builders (written by `dartisan names:sync`).
abstract final class Routes {
  /// `GET|HEAD /docs/api` (`daravel.api-docs`).
  static String daravelApiDocs({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl(
    'daravel.api-docs',
    params: {},
    query: query,
    absolute: absolute,
  );

  /// `GET|HEAD /docs/api.json` (`daravel.api-docs.json`).
  static String daravelApiDocsJson({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl(
    'daravel.api-docs.json',
    params: {},
    query: query,
    absolute: absolute,
  );

  /// `GET|HEAD /api/ping` (`ping`).
  static String ping({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('ping', params: {}, query: query, absolute: absolute);

  /// `GET|HEAD /` (`welcome`).
  static String welcome({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('welcome', params: {}, query: query, absolute: absolute);
}

/// The route names, for APIs that take a name (written by `dartisan names:sync`).
abstract final class RouteNames {
  static const daravelApiDocs = 'daravel.api-docs';
  static const daravelApiDocsJson = 'daravel.api-docs.json';
  static const ping = 'ping';
  static const welcome = 'welcome';
}

/// The abilities: `Gate.define` names, then the policy abilities (written by `dartisan names:sync`).
abstract final class Abilities {}

/// The named rate limiters, for `Mw.throttle(...)` (written by `dartisan names:sync`).
abstract final class RateLimiters {}

/// The configured auth guards (written by `dartisan names:sync`).
abstract final class Guards {}

/// The configured storage disks (written by `dartisan names:sync`).
abstract final class Disks {
  static const local = 'local';
  static const public = 'public';
}

/// The configured database connections (written by `dartisan names:sync`).
abstract final class Connections {
  static const mariadb = 'mariadb';
  static const mysql = 'mysql';
  static const pgsql = 'pgsql';
  static const sqlite = 'sqlite';
}
// </dartisan:names>
''';

const String _welcomeTest = r'''
import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';
import 'package:{{ package }}/app/names.dart';

import '../../bootstrap/app.dart';

void main() {
  late Application app;

  setUp(() async {
    app = await bootTestApp(createApp);
  });

  tearDown(() => app.shutdown());

  test('GET / renders the welcome page for browsers', () async {
    // The URL from the route's name (lib/app/names.dart, names:sync).
    (await TestClient(app)
            .get(Routes.welcome(), headers: {'accept': 'text/html'}))
        .assertOk()
        .assertHeader('content-type', 'text/html; charset=utf-8')
        .assertSee('compiled to native Dart');
  });

  test('GET / answers JSON clients with a status document', () async {
    (await TestClient(app).get('/'))
        .assertOk()
        .assertJsonPath('daravel', daravelVersion);
  });
}
''';
