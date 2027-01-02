// `doctor` reports on the HTTP engines, experimental while they are (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart' show parseString;
import 'package:analyzer/dart/ast/ast.dart'
    show ArgumentList, NamedArgument, SimpleStringLiteral;
import 'package:analyzer/dart/ast/visitor.dart' show RecursiveAstVisitor;
import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_lints/daravel_lints.dart';
import 'package:daravel_mysql/daravel_mysql.dart' show MySqlDriver;
import 'package:meta/meta.dart' show internal, visibleForTesting;
import 'package:path/path.dart' as p;

import '../dartisan_cli.dart';
import 'address_in_use.dart';
import 'bundle_include.dart';
import 'env_write.dart';
import 'live_report.dart';
import 'names_sync.dart';
import 'pinned_connection.dart';
import 'region_format.dart';
import 'runner_environment.dart' show mcpBuildLockVariable;

/// Sets `KEY=value` in a `.env` file body (replacing or appending).
String setEnvValue(String content, String key, String value) {
  final pattern = RegExp('^${RegExp.escape(key)}=.*\$', multiLine: true);
  if (pattern.hasMatch(content)) {
    return content.replaceFirst(pattern, '$key=$value');
  }
  final separator = content.isEmpty || content.endsWith('\n') ? '' : '\n';
  return '$content$separator$key=$value\n';
}

/// Reads `KEY=value` pairs from a `.env` body (no interpolation).
Map<String, String> parseEnvKeys(String content) => <String, String>{
  for (final line in const LineSplitter().convert(content))
    if (RegExp(r'^\s*[A-Za-z_][A-Za-z0-9_]*\s*=').hasMatch(line))
      line.substring(0, line.indexOf('=')).trim(): line
          .substring(line.indexOf('=') + 1)
          .trim(),
};

/// `key:generate [--show] [--force]` — writes a fresh `APP_KEY` to `.env`.
final class KeyGenerateCommand extends Command<int> {
  /// The `dartisan key:generate` command.
  KeyGenerateCommand() {
    argParser
      ..addFlag('show', negatable: false, help: 'Print the key only.')
      ..addFlag(
        'force',
        negatable: false,
        help:
            'Replace an existing key (invalidates encrypted data, tokens '
            'signed with it and signed URLs).',
      );
  }

  @override
  String get name => 'key:generate';

  @override
  String get description => 'Set the application key.';

  @override
  Future<int> run() async {
    final key = Encrypter.generateKey();
    if (argResults!['show'] as bool) {
      stdout.writeln(key);
      return 0;
    }
    final root = ProjectPaths.locate().root;
    final env = File(p.join(root, '.env'));
    final example = File(p.join(root, '.env.example'));
    final isNew = !env.existsSync();
    final source = isNew ? example : env;
    final content = isNew && !example.existsSync()
        ? ''
        : source.readAsStringSync();
    // Once, with the key in it: no `.env` without one stays behind when the
    // disk is full.
    void write(String text) {
      writeEnvFile(env, text);
      if (isNew) {
        stdout.writeln('Created .env from .env.example.');
      }
    }

    final current = parseEnvKeys(content)['APP_KEY'] ?? '';
    if (current.isNotEmpty && !(argResults!['force'] as bool)) {
      if (isNew) {
        write(content);
      }
      stderr.writeln(
        'APP_KEY is already set. Rotating it invalidates encrypted values, '
        'JWTs and signed URLs; re-run with --force to replace it.',
      );
      return 1;
    }
    write(setEnvValue(content, 'APP_KEY', key));
    stdout.writeln('Application key set successfully.');
    return 0;
  }
}

/// Oldest Dart SDK Daravel supports (keep in sync with every pubspec).
const (int, int) minimumDartSdk = (3, 14);

/// One `doctor` finding.
///
/// [notice] is advice about tuning (worker count, log level, SQLite under
/// several isolates): printed, but it never fails `doctor`, not even with
/// `--production`, which deployments use as a gate.
enum CheckStatus {
  /// Passed.
  ok,

  /// Worth knowing; nothing to fix.
  notice,

  /// Should be fixed.
  warning,

  /// Must be fixed.
  error,
}

/// Whether a server of one process swaps (`SERVER_SWAP=true`): two run side
/// by side then, on `APP_PORT` and the port after it. One with more
/// [processes] swaps without the setting.
bool _swapsAlone(Env env, int processes) {
  try {
    return processes <= 1 && env.boolean('SERVER_SWAP');
  } on EnvException {
    return false; // The server refuses it.
  }
}

/// What `serve` reads from [env], or why it refuses it (an [EnvException]
/// or an [ArgumentError] from [ServeOptions.fromEnv]).
/// [isolates] is the number a server runs when it differs from [env]'s
/// (`APP_ISOLATES=auto` held to 1 after boot).
(ServeOptions?, String?) _serveOptionsOf(Env env, {int? isolates}) {
  try {
    return (ServeOptions.fromEnv(env, isolates: isolates), null);
  } on EnvException catch (error) {
    return (null, error.message);
  } on ArgumentError catch (error) {
    // Its toString names the variable and the value refused.
    return (null, '$error');
  }
}

/// The setting that leaves the engine of [serve] without a send timeout, or
/// null when it has one: the native engine takes a setting of its own first.
String? _sendTimeoutOff(Env env, ServeOptions serve) {
  const own = 'HTTP_NATIVE_SEND_TIMEOUT';
  if (serve.engine?.trim() == 'native' &&
      (env.maybeString(own)?.trim().isNotEmpty ?? false)) {
    try {
      return env.duration(own) <= Duration.zero ? own : null;
    } on EnvException {
      return null; // The checks of the engine say why it does not start.
    }
  }
  return serve.sendTimeout <= Duration.zero ? 'HTTP_SEND_TIMEOUT' : null;
}

/// One check of `dartisan doctor`.
final class DoctorCheck {
  /// A check with [status], [title] and an optional [detail].
  const DoctorCheck(this.status, this.title, [this.detail]);

  /// How it went.
  final CheckStatus status;

  /// What was checked.
  final String title;

  /// What was found, or how to fix it.
  final String? detail;

  /// The mark printed before the title.
  String get symbol => switch (status) {
    .ok => '[ok]  ',
    .notice => '[note]',
    .warning => '[warn]',
    .error => '[FAIL]',
  };
}

/// The keys, never the values, that Laravel reads shorter from the plain
/// `.env` files in [root] than Daravel does.
DoctorCheck? _cutByLaravel(String root) {
  final keys = <String>[];
  for (final file in Directory(root).listSync().whereType<File>()) {
    final name = p.basename(file.path);
    if (!RegExp(r'^\.env(\.[\w-]+)?$').hasMatch(name) ||
        name == '.env.example' ||
        name == '.env.encrypted') {
      continue;
    }
    try {
      keys.addAll([
        for (final key in Env.keysCutByLaravel(file.readAsStringSync()))
          '$key ($name)',
      ]);
    } on EnvException {
      // The boot says what is wrong with the one it reads.
    } on FileSystemException {
      // Not readable, or not text.
    }
  }
  return keys.isEmpty
      ? null
      : DoctorCheck(
          CheckStatus.notice,
          'Laravel ends ${keys.length} value(s) at a `#`, Daravel does not',
          '${(keys..sort()).join(', ')}: put it in single quotes, and both '
              'read all of it.',
        );
}

/// The "Native" checks: which HTTP engine a server with [serve] would use
/// (`DARAVEL_ENGINE`), and why it is `dart:io` when another was asked for;
/// for that engine, or the native one when it is registered and `dart:io`
/// serves, its package, the library behind it and whether that loads in this
/// process. A server that serves with `dart:io` starts whatever is wrong
/// with the engine: a note, which does not fail `--production`. A value it
/// does not start with is an error.
///
/// [root] is the project, whose resolved packages tell the exact versions;
/// null in a build bundle, which has no list of them.
Future<List<DoctorCheck>> _nativeChecks(
  Application app,
  ServeOptions serve,
  String? root,
) async {
  const native = 'native';
  final String name;
  final ServerTransport? engine;
  final wanted = (serve.engine ?? Platform.environment['DARAVEL_ENGINE'])
      ?.trim();
  final asked =
      wanted != null && wanted.isNotEmpty && wanted != ServeOptions.ioEngine;
  try {
    final selected = app.selectHttpEngine(serve.engine);
    name = selected?.$1 ?? native;
    engine = selected?.$2 ?? app.httpEngine(native);
    if (engine == null) {
      return const [
        DoctorCheck(
          CheckStatus.ok,
          'Native: HTTP is served by dart:io, the default',
        ),
      ];
    }
    final info = engine.info;
    final package =
        '${info.package} '
        '${_resolvedVersion(root, info.package) ?? info.version}';
    final backend =
        '${info.backend} '
        '${_resolvedVersion(root, info.backend) ?? info.backendVersion}';
    final note = info.note == null ? '' : '\n         ${info.note}';
    final String? reason;
    try {
      reason = await engine.unavailableReason();
    } on SocketException catch (error) {
      return [
        DoctorCheck(
          asked ? CheckStatus.warning : CheckStatus.notice,
          'Native: the trial bind of $package on the loopback address failed',
          '$error. The server binds APP_HOST, which was not tried. '
              'Library: $backend (${info.platform}). Experimental.',
        ),
      ];
    }
    return [
      reason == null
          ? DoctorCheck(
              CheckStatus.ok,
              'Native: $package loads on this machine',
              'Library: $backend (${info.platform}). Experimental.$note',
            )
          : DoctorCheck(
              CheckStatus.notice,
              'Native: $package does not run on this machine',
              '$reason\n         Library: $backend (${info.platform}). '
                  'Experimental.$note',
            ),
      if (selected == null)
        const DoctorCheck(
          CheckStatus.ok,
          'Native: HTTP is served by dart:io',
          'DARAVEL_ENGINE=native selects the native engine.',
        )
      else if (reason == null)
        DoctorCheck(
          CheckStatus.ok,
          'Native: HTTP is served by the $name engine '
          '(DARAVEL_ENGINE=$name)',
        )
      else
        DoctorCheck(
          CheckStatus.notice,
          'Native: HTTP is served by dart:io, not by the $name engine',
          'DARAVEL_ENGINE=$name is set, and the server falls back for the '
              'reason above.',
        ),
    ];
  } on Object catch (error) {
    // A name nothing is registered under, or what the engine's factory or
    // its trial start refuses (HTTP_NATIVE_INLINE_BODY=-1).
    final why = error is ConfigException ? error.message : '$error';
    return [
      if (asked)
        DoctorCheck(
          CheckStatus.error,
          'Native: the server does not start with DARAVEL_ENGINE=$wanted',
          why,
        )
      else
        DoctorCheck(
          CheckStatus.notice,
          'Native: HTTP is served by dart:io, and the native engine would '
          'not start',
          why,
        ),
    ];
  }
}

/// The version of [package] that `dart pub get` resolved in the project at
/// [root], from the pubspec `package_config.json` points to; null when that
/// is not known.
String? _resolvedVersion(String? root, String package) {
  if (root == null) {
    return null;
  }
  try {
    // Of the workspace, for a member of one.
    for (var directory = Directory(root).absolute; ;) {
      final file = File(
        p.join(directory.path, '.dart_tool', 'package_config.json'),
      );
      if (file.existsSync()) {
        final config = jsonDecode(file.readAsStringSync());
        for (final entry in (config as Map)['packages'] as List) {
          if ((entry as Map)['name'] == package) {
            final uri = '${entry['rootUri']}';
            final pubspec = file.uri
                .resolve(uri.endsWith('/') ? uri : '$uri/')
                .resolve('pubspec.yaml');
            return RegExp(
              r'^version:\s*(\S+)',
              multiLine: true,
            ).firstMatch(File.fromUri(pubspec).readAsStringSync())?.group(1);
          }
        }
        return null;
      }
      final parent = directory.parent;
      if (parent.path == directory.path) {
        return null;
      }
      directory = parent;
    }
  } on Object {
    // Not a reason to fail: the caller has the version it was built for.
    return null;
  }
}

/// `.dart_tool/package_config.json` written by `dart pub get` on another
/// operating system: Windows paths (`file:///C:/...`) read on Linux, as
/// when `pub get` ran on the Windows host of a WSL or DDEV project, or
/// Linux paths read on Windows. The packages then do not resolve at all.
/// `null` when there is no file or it suits this system.
DoctorCheck? packageConfigCheck(String root, {required bool windows}) {
  final file = File(p.join(root, '.dart_tool', 'package_config.json'));
  if (!file.existsSync()) {
    return null;
  }
  final text = file.readAsStringSync();
  final windowsPaths = RegExp(r'"rootUri":\s*"file:///[A-Za-z]:/')
      .hasMatch(text);
  final unixPaths = RegExp(r'"rootUri":\s*"file:///(?![A-Za-z]:/)')
      .hasMatch(text);
  if (!windows && windowsPaths) {
    return const DoctorCheck(
      CheckStatus.error,
      'Packages resolved on Windows, read on Linux',
      '.dart_tool/package_config.json has file:///C:/ paths: `dart pub get` '
          'ran on the Windows host. Run it again here, inside WSL or the '
          'container (`ddev exec dart pub get`).',
    );
  }
  if (windows && unixPaths && !windowsPaths) {
    return const DoctorCheck(
      CheckStatus.error,
      'Packages resolved on Linux, read on Windows',
      '.dart_tool/package_config.json has Linux paths: `dart pub get` ran in '
          'WSL or a container. Run it again on Windows, or run dartisan '
          'where the packages were resolved.',
    );
  }
  return null;
}

/// The lines of the application in [trace], the innermost first, as
/// `lib/app/reports.dart:12`: what the factory of a singleton went through,
/// up to `Container.buildSingletons`. [root] is the project and [package] its
/// name; in a build bundle, which has neither the sources nor the name, every
/// package that is not Daravel's counts.
@visibleForTesting
List<String> projectFrames(StackTrace? trace, String? root, String? package) {
  final frame = RegExp(r'\(((?:package|file):.+?\.dart):(\d+)(?::\d+)?\)$');
  final lines = <String>{};
  for (final line in '${trace ?? ''}'.split('\n')) {
    if (line.contains('Container.buildSingletons')) {
      break;
    }
    final match = frame.firstMatch(line.trimRight());
    final uri = match == null ? null : Uri.tryParse(match[1]!);
    if (uri == null) {
      continue;
    }
    final String file;
    if (uri.isScheme('package')) {
      final [name, ...rest] = uri.pathSegments;
      if (package == null
          ? name.startsWith('daravel') || name == 'dartisan_cli'
          : name != package) {
        continue;
      }
      file = ['lib', ...rest].join('/');
    } else {
      final windows = RegExp('^/[A-Za-z]:/').hasMatch(uri.path);
      final context = windows ? p.windows : p.posix;
      final path = uri.toFilePath(windows: windows);
      file = root != null && context.isWithin(root, path)
          ? context.relative(path, from: root).replaceAll(r'\', '/')
          : path;
    }
    lines.add('$file:${match![2]}');
  }
  return lines.toList();
}

/// The `daravel` server of [root]`/.mcp.json`, which a team commits and
/// every machine of it starts: a warning when it starts in a way that
/// fails, or is too slow for an MCP client, on some of them. `null` when
/// there is no such server, or it starts as `mcp:install` writes it.
DoctorCheck? mcpConfigCheck(String root) {
  final file = File(p.join(root, '.mcp.json'));
  if (!file.existsSync()) {
    return null;
  }
  final Object? json;
  try {
    json = jsonDecode(file.readAsStringSync());
  } on FormatException catch (error) {
    return DoctorCheck(
      CheckStatus.warning,
      '.mcp.json is not JSON',
      '${error.message}: MCP clients cannot start the daravel server from '
          'it.',
    );
  }
  final entry = switch (json) {
    {'mcpServers': {'daravel': final Map<Object?, Object?> entry}} => entry,
    _ => null,
  };
  final command = entry?['command'];
  if (command is! String) {
    return null;
  }
  final args = [
    if (entry?['args'] case final List<Object?> list)
      for (final arg in list) '$arg',
  ];
  final name = p.posix
      .basename(command.replaceAll(r'\', '/'))
      .toLowerCase()
      .replaceFirst(RegExp(r'\.exe$'), '');
  // The entry mcp:install writes: `dart <launcher>`.
  final launcher = [
    mcpServerEntry['command'],
    ...mcpServerEntry['args']! as List<Object?>,
  ].join(' ');
  final fix =
      'Run `dartisan mcp:install --force` to register '
      '`$launcher`, which starts a compiled server in about a '
      'second on Windows, Linux and macOS alike.';
  if (const {
    'powershell',
    'pwsh',
    'cmd',
    'bash',
    'sh',
    'zsh',
    'fish',
  }.contains(name)) {
    return DoctorCheck(
      CheckStatus.warning,
      'The MCP server "daravel" starts with `$command`, a shell of one '
          'operating system',
      'A machine without it cannot start the server from the committed '
          '.mcp.json. $fix',
    );
  }
  if (name == 'dart' && args.firstOrNull == 'run') {
    return DoctorCheck(
      CheckStatus.warning,
      'The MCP server "daravel" starts with `dart run`',
      '`dart run` compiles the whole CLI on every start: minutes on '
          'Windows, past an MCP client\'s connect timeout. $fix',
    );
  }
  final script = args.firstOrNull;
  if (name == 'dart' &&
      script != null &&
      script.endsWith('.dart') &&
      !File(p.join(root, script)).existsSync()) {
    return DoctorCheck(
      CheckStatus.warning,
      'The MCP server "daravel" starts $script, which the project does not '
          'have',
      'Run `dartisan mcp:install` to write it.',
    );
  }
  return null;
}

/// `DB_IDLE_TRANSACTION_TIMEOUT` of the default [connection]: what the
/// server does with it, or a notice that MySQL ignores it. `null` when it
/// is not set.
DoctorCheck? idleTransactionTimeoutCheck(ConnectionConfig? connection) {
  final timeout = PostgresDriver.idleTransactionTimeoutOption(
    connection?.options['idle_transaction_timeout'],
  );
  if (connection == null || timeout == null) {
    return null;
  }
  return switch (connection.driver) {
    'pgsql' || 'mariadb' => DoctorCheck(
      CheckStatus.ok,
      'Idle transaction timeout: ${timeout.inSeconds}s',
      'The server ends a session left idle inside a transaction this long '
          '(${connection.driver == 'pgsql' ? 'idle_in_transaction_session_timeout' : 'idle_transaction_timeout'}).',
    ),
    'mysql' => const DoctorCheck(
      CheckStatus.notice,
      'DB_IDLE_TRANSACTION_TIMEOUT applies only on MariaDB',
      'MySQL has no setting for sessions idle inside a transaction and '
          'ignores it; a MariaDB server behind DB_CONNECTION=mysql gets it.',
    ),
    _ => null,
  };
}

/// How many short reads of the default [connection] use one connection at
/// once (`DB_PGSQL_SHARED_READS`, `DB_MYSQL_SHARED_READS`), and whether the
/// setting says so or the engine of [env]. `null` when nobody asked and none
/// do.
@internal
DoctorCheck? sharedReadsCheck(ConnectionConfig? connection, Env env) {
  final setting = switch (connection?.driver) {
    'pgsql' => 'DB_PGSQL_SHARED_READS',
    'mysql' || 'mariadb' => 'DB_MYSQL_SHARED_READS',
    _ => null,
  };
  if (connection == null ||
      setting == null ||
      connection.driver == 'pgsql' &&
          PostgresDriver.clientOf(connection.options['client']) ==
              PostgresClient.package) {
    return null;
  }
  final value = connection.options['shared_reads'];
  final isSet = '${value ?? ''}'.trim().isNotEmpty;
  final reads = isSet
      ? PostgresDriver.sharedReadsOption(value)
      : DatabaseConfig.defaultSharedReads(env, setting: setting);
  if (reads < 2) {
    return isSet
        ? DoctorCheck(
            CheckStatus.ok,
            'Shared reads: none, each query has a connection to itself '
            '($setting=$reads)',
          )
        : null;
  }
  final detail = [
    if (!isSet) '$setting=0 gives each query a connection to itself.',
    if (connection.driver != 'pgsql')
      isSet
          ? 'ProxySQL, MaxScale and Aurora refuse it.'
          : 'Behind ProxySQL or MaxScale and on Aurora none share.',
  ].join(' ');
  return DoctorCheck(
    CheckStatus.ok,
    'Shared reads: up to $reads short reads use one connection when all are '
    'taken (${isSet ? '$setting=$reads' : 'the default with '
              'DARAVEL_ENGINE=native'})',
    detail.isEmpty ? null : detail,
  );
}

/// A notice when the server of the default [connection] runs on this machine
/// and is reached over TCP, with the setting that takes its Unix socket.
/// `null` for any other: also for one in a container whose port is published
/// here, and for a tunnel or a pooler that can be told from the server.
/// [select] asks the server; its socket is looked for, and never connected
/// to: at that path may be another server, and the notice says so. [hasUrl]:
/// the connection has a `DB_URL`, whose parts win over the other settings.
@internal
Future<DoctorCheck?> unixSocketCheck(
  ConnectionConfig? connection,
  Future<List<Map<String, Object?>>> Function(String sql) select, {
  bool hasUrl = false,
  String? hostname,
  bool Function(String path)? isSocket,
}) async {
  final host = connection?.host;
  if (connection == null ||
      host == null ||
      connection.unixSocket != null ||
      Platform.isWindows ||
      !(host.toLowerCase() == 'localhost' ||
          (InternetAddress.tryParse(host)?.isLoopback ?? false))) {
    return null;
  }
  final isThere =
      isSocket ??
      (path) =>
          FileSystemEntity.typeSync(path) ==
          FileSystemEntityType.unixDomainSock;
  final isPostgres = DatabaseConfig.postgresDrivers.contains(connection.driver);
  final Map<String, Object?> server;
  try {
    server = (await select(
      isPostgres
          ? "select host(inet_server_addr()) as host, "
                "current_setting('port') as port"
          : 'select @@hostname as host, @@port as port, @@socket as path',
    )).single;
  } catch (_) {
    // A server that does not say: no advice.
    return null;
  }
  final port = connection.port ?? (isPostgres ? 5432 : 3306);
  if ('${server['port']}' != '$port') {
    return null;
  }
  final String setting;
  if (isPostgres) {
    final address = InternetAddress.tryParse('${server['host']}');
    // Where the packages of the systems put it, and PostgreSQL itself. Its
    // own setting is for superusers to read.
    final directory = const [
      '/var/run/postgresql',
      '/run/postgresql',
      '/tmp',
    ].where((path) => isThere('$path/.s.PGSQL.$port')).firstOrNull;
    if (directory == null ||
        address == null ||
        !address.isLoopback ||
        // At the far end of a tunnel.
        (InternetAddress.tryParse(host) ?? address) != address) {
      return null;
    }
    setting = 'DB_HOST=$directory';
  } else {
    final path = '${server['path'] ?? ''}';
    if ('${server['host']}' != (hostname ?? Platform.localHostname) ||
        !path.startsWith('/') ||
        !isThere(path)) {
      return null;
    }
    setting = 'DB_SOCKET=$path';
  }
  final hasTls = '${connection.options['sslmode'] ?? ''}'.trim().isNotEmpty;
  return DoctorCheck(
    CheckStatus.notice,
    'The database is on this machine, and is reached over TCP',
    '$setting connects over its Unix socket instead, which takes less CPU: 5 '
        'to 10 % of a request with a few short statements. '
        '${isPostgres && hasUrl ? 'Take the host out of DB_URL, where it wins (postgres://user:password@/database). ' : ''}'
        '${hasTls ? 'It needs no TLS: take ${hasUrl ? 'DB_SSLMODE or the sslmode' : 'DB_SSLMODE'} out with it. ' : ''}'
        'Look whose socket it is if several run here. '
        '${isPostgres ? 'The `local` lines of pg_hba.conf say how it logs in there.' : "The account is then the one of 'localhost'."}',
  );
}

/// The body limits a request of each type gets in [app] (served with
/// [serve]), as `dartisan doctor` shows them: the global
/// `BodyLimitsMiddleware`'s when the application uses one, otherwise the
/// engine's (`HTTP_MAX_JSON_BODY`, `HTTP_MAX_FORM_BODY`), each never above
/// `HTTP_MAX_BODY`. A route's `bodyLimit` still replaces them and may be
/// larger.
DoctorCheck bodyLimitsCheck(Application app, ServeOptions serve) {
  String size(int? bytes) => switch (bytes) {
    null => 'no limit',
    final b when b % (1 << 20) == 0 => '${b >> 20} MiB',
    final b when b % (1 << 10) == 0 => '${b >> 10} KiB',
    final b => '$b bytes',
  };
  int? lower(int? a, int? b) => a == null ? b : (b == null || a < b ? a : b);
  final middleware = app.kernel.middleware.orderedGlobal
      .whereType<BodyLimitsMiddleware>()
      .firstOrNull;
  final other = serve.maxBodyBytes;
  if (middleware != null) {
    return DoctorCheck(
      CheckStatus.ok,
      'Body limits (BodyLimitsMiddleware): '
      'JSON ${size(lower(middleware.json, other))}, '
      'form ${size(lower(middleware.form, other))}, '
      'other ${size(lower(middleware.other, other))}',
    );
  }
  return DoctorCheck(
    CheckStatus.ok,
    'Body limits: JSON ${size(lower(app.kernel.jsonBodyLimit, other))}, '
    'form ${size(lower(app.kernel.formBodyLimit, other))}, '
    'other ${size(other)}',
  );
}

/// The session time zone of the MySQL or MariaDB connection [name], from
/// the answer [offset] of [MySqlDriver.sessionOffsetQuery] (null when it
/// could not be read); [timeZone] is its `DB_TIMEZONE`, null when not set.
/// Daravel writes and reads dates as UTC, so a session that is not at UTC
/// is shown, with the driver's message ([MySqlDriver.sessionOffsetWarning]):
/// as a notice, which never fails `doctor --production`, because the
/// session time zone is not something a patch release may stop a
/// deployment for.
DoctorCheck mysqlSessionTimeZoneCheck(
  String name,
  Object? offset, {
  String? timeZone,
}) {
  final seconds = MySqlDriver.sessionOffsetOf(offset);
  if (seconds == null) {
    return const DoctorCheck(
      CheckStatus.notice,
      'Database session time zone not checked',
      'The server did not answer '
          'TIMESTAMPDIFF(SECOND, UTC_TIMESTAMP(), NOW()).',
    );
  }
  final warning = MySqlDriver.sessionOffsetWarning(
    name,
    seconds,
    timeZone: timeZone,
  );
  return warning == null
      ? const DoctorCheck(CheckStatus.ok, 'Database session time zone: UTC')
      : DoctorCheck(
          CheckStatus.notice,
          'Database session time zone is '
          'UTC${MySqlDriver.offsetText(seconds)}, not UTC',
          warning,
        );
}

/// `doctor [--production]` — environment and configuration pre-flight.
final class DoctorCommand extends DaravelCommand {
  /// The `dartisan doctor` command. [executable] is the path of the running
  /// executable (tests), by default [Platform.resolvedExecutable]: a build
  /// bundle is also found as the directory above its `bin/`.
  /// [dartVmOptions] is the `DART_VM_OPTIONS` the server is started with
  /// (tests), by default that of the environment `doctor` runs in.
  DoctorCommand(super.createApp, {String? executable, String? dartVmOptions})
    : executable = executable ?? Platform.resolvedExecutable,
      dartVmOptions =
          dartVmOptions ?? Platform.environment['DART_VM_OPTIONS'] ?? '' {
    argParser
      ..addFlag(
        'production',
        negatable: false,
        help: 'Treat warnings as failures (container entrypoint pre-flight).',
      )
      ..addFlag(
        'fix-tooling',
        negatable: false,
        help:
            'Run `dart pub get` here when .dart_tool/package_config.json '
            'was resolved on another system (Windows host vs WSL or a '
            'container). In a project only, not in a build bundle.',
      )
      ..addFlag(
        'live',
        negatable: false,
        help:
            'Ask the server running on this machine to diagnose itself '
            '(DOCTOR_LIVE_TOKEN must be set for it): memory, readiness, the '
            'database pool, queues, each isolate and its recent errors.',
      )
      ..addOption(
        'url',
        help:
            'With --live: the server, on this machine (default: '
            'http://127.0.0.1:APP_PORT; every process of APP_PROCESSES).',
      )
      ..addOption(
        'token',
        help: 'With --live: the token (default: DOCTOR_LIVE_TOKEN).',
      )
      ..addOption(
        'queues',
        help:
            'With --live: queues to size besides the default one, comma '
            'separated.',
      )
      ..addFlag(
        'json',
        negatable: false,
        help: 'With --live: print what the server answered, as JSON.',
      );
  }

  /// The path of the running executable.
  final String executable;

  /// The `DART_VM_OPTIONS` the server is taken to start with. The VM reads
  /// it from the environment of the process, never from `.env`.
  final String dartVmOptions;

  @override
  String get name => 'doctor';

  @override
  String get description => 'Diagnose the environment and configuration.';

  @override
  Future<int> run() async {
    if (argResults!['live'] as bool) {
      return _live();
    }
    final strict = argResults!['production'] as bool;
    final checks = await diagnose(
      production: strict,
      fixTooling: argResults!['fix-tooling'] as bool,
    );
    for (final check in checks) {
      stdout.writeln(
        '${check.symbol} ${check.title}'
        '${check.detail == null ? '' : '\n         ${check.detail}'}',
      );
    }
    final failed = checks.where(
      (c) => c.status == .error || (strict && c.status == .warning),
    );
    stdout.writeln(
      failed.isEmpty
          ? '\nAll checks passed.'
          : '\n${failed.length} check(s) need attention.',
    );
    return failed.isEmpty ? 0 : 1;
  }

  /// Runs every check (also used by tests). With [production] (the
  /// `--production` flag) the application must run with
  /// `APP_ENV=production`, since the checks that only apply there would
  /// otherwise be skipped and the gate would pass on a configuration that
  /// was never the deployed one.
  /// [fixTooling] (`--fix-tooling`) resolves the packages again on this
  /// system when `package_config.json` came from another one.
  ///
  /// What is checked is a project or a build bundle ([buildBundleRoot]):
  /// the working directory when it is a bundle, even inside a project's
  /// tree (`build/server/bundle`); else the project found from the working
  /// directory upwards; else the bundle [executable] belongs to. In a
  /// bundle everything runs except the checks of the source tree
  /// (`package_config.json` with `--fix-tooling`, and the pubspec's sqlite3
  /// hook), which one notice names.
  Future<List<DoctorCheck>> diagnose({
    bool production = false,
    bool fixTooling = false,
  }) async {
    final checks = <DoctorCheck>[];
    final version = RegExp(r'^(\d+)\.(\d+)').firstMatch(Platform.version);
    final major = int.parse(version?.group(1) ?? '0');
    final minor = int.parse(version?.group(2) ?? '0');
    checks.add(
      major > minimumDartSdk.$1 ||
              (major == minimumDartSdk.$1 && minor >= minimumDartSdk.$2)
          ? DoctorCheck(
              CheckStatus.ok,
              'Dart SDK ${Platform.version.split(' ').first}',
            )
          : DoctorCheck(
              CheckStatus.error,
              'Dart SDK ${Platform.version.split(' ').first}',
              'Daravel needs Dart ^${minimumDartSdk.$1}.${minimumDartSdk.$2}.',
            ),
    );

    // The source tree; null in a build bundle.
    ProjectPaths? paths;
    // The directory whose .env and storage/ are checked: the project, or
    // a build bundle.
    String? root;
    // The bundle was found beside the executable, not as the working
    // directory.
    var besideExecutable = false;
    if (buildBundleRoot(Directory.current.path) case final here?) {
      // The working directory is a bundle: that is what would run, also
      // inside the tree of the project it was built from.
      root = here;
      checks.add(DoctorCheck(CheckStatus.ok, 'Build bundle at $root'));
    } else {
      try {
        paths = ProjectPaths.locate();
        root = paths.root;
        checks.add(
          DoctorCheck(
            CheckStatus.ok,
            'Project ${paths.packageName} at ${paths.root}',
          ),
        );
      } on StateError catch (e) {
        root = buildBundleRoot(p.dirname(p.dirname(executable)));
        besideExecutable = root != null;
        checks.add(
          root != null
              ? DoctorCheck(CheckStatus.ok, 'Build bundle at $root')
              : DoctorCheck(
                  CheckStatus.error,
                  'Project root',
                  '${e.message} Nor a build bundle: no compiled bin/server '
                      'in the working directory or beside this executable.',
                ),
        );
      }
    }
    final rootCheck = checks.length;
    if (paths == null && root != null) {
      checks.add(
        const DoctorCheck(
          CheckStatus.notice,
          'Source-tree checks skipped in a build bundle',
          'package_config.json (--fix-tooling) and the pubspec sqlite3 hook '
              'belong to a project; every other check runs here.',
        ),
      );
      if (fixTooling) {
        checks.add(
          const DoctorCheck(
            CheckStatus.notice,
            '--fix-tooling applies to a project only',
            'A build bundle has no packages to resolve; nothing was changed.',
          ),
        );
      }
    }
    if (paths != null) {
      var tooling = packageConfigCheck(paths.root, windows: Platform.isWindows);
      if (tooling != null && fixTooling) {
        final result = await Process.run(Platform.resolvedExecutable, const [
          'pub',
          'get',
        ], workingDirectory: paths.root);
        tooling = result.exitCode == 0
            ? packageConfigCheck(paths.root, windows: Platform.isWindows) ??
                  const DoctorCheck(
                    CheckStatus.ok,
                    'Packages resolved again on this system (--fix-tooling)',
                  )
            : DoctorCheck(
                CheckStatus.error,
                '`dart pub get` failed (--fix-tooling)',
                '${result.stderr}'.trim(),
              );
      }
      if (tooling != null) {
        checks.add(tooling);
      }
      // Tooling of the machines that work on the project, not of the
      // server: --production does not look at it.
      if (!production) {
        if (mcpConfigCheck(paths.root) case final mcp?) {
          checks.add(mcp);
        }
      }
    }
    if (root != null) {
      final env = File(p.join(root, '.env'));
      final example = File(p.join(root, '.env.example'));
      final appEnv =
          Platform.environment['APP_ENV'] ??
          (env.existsSync()
              ? parseEnvKeys(env.readAsStringSync())['APP_ENV']
              : null) ??
          '';
      final encrypted = [
        for (final name in [
          '.env.encrypted',
          if (appEnv.isNotEmpty) '.env.$appEnv.encrypted',
        ])
          if (File(p.join(root, name)).existsSync()) name,
      ];
      final hasKey = EnvironmentEncrypter.keyVariables.any(
        (name) => (Platform.environment[name] ?? '').isNotEmpty,
      );
      for (final name in encrypted) {
        checks.add(
          hasKey
              ? DoctorCheck(
                  CheckStatus.ok,
                  '$name is decrypted in memory at boot',
                )
              : DoctorCheck(
                  CheckStatus.warning,
                  '$name is present but no key is set',
                  'Set DARAVEL_ENV_ENCRYPTION_KEY (or '
                      'LARAVEL_ENV_ENCRYPTION_KEY) to load it.',
                ),
        );
      }
      if (!env.existsSync() && encrypted.isNotEmpty) {
        // Configuration comes from the encrypted file.
      } else if (!env.existsSync()) {
        // A container built by `build --docker` has no .env (its
        // .dockerignore keeps it out) and is configured by the OS
        // environment: a note, so the gate the image runs still passes.
        final fromOs = (Platform.environment['APP_ENV'] ?? '').isNotEmpty;
        checks.add(
          DoctorCheck(
            fromOs ? CheckStatus.notice : CheckStatus.warning,
            fromOs
                ? '.env is missing; configured by the OS environment'
                : '.env is missing',
            'Copy .env.example to .env (OS environment variables still apply).',
          ),
        );
      } else if (example.existsSync()) {
        final missing = parseEnvKeys(example.readAsStringSync()).keys.toSet()
          ..removeAll(parseEnvKeys(env.readAsStringSync()).keys);
        checks.add(
          missing.isEmpty
              ? const DoctorCheck(
                  CheckStatus.ok,
                  '.env has every key from .env.example',
                )
              : DoctorCheck(
                  CheckStatus.warning,
                  '.env lacks ${missing.length} key(s) from .env.example',
                  missing.join(', '),
                ),
        );
      }
      if (_cutByLaravel(root) case final check?) {
        checks.add(check);
      }
    }

    final app = createApp();
    if (root != null &&
        besideExecutable &&
        !_sameDirectory(app.basePath, root)) {
      // Said before the checks it explains: the application booted below is
      // configured from its base path, not from the bundle.
      checks.insert(
        rootCheck,
        DoctorCheck(
          CheckStatus.warning,
          'The application does not read from this bundle',
          'It reads .env, storage/ and public/ from ${app.basePath} (its '
              'base path: the working directory), not from $root. Start '
              'bin/server and bin/dartisan with the bundle as the working '
              'directory (cd there; systemd: WorkingDirectory=). The .env '
              'and storage/ checks here are those of the bundle.',
        ),
      );
    }
    // An application that is already booted (a test's, see withApp) is
    // checked as it is and left running.
    final owned = !app.booted;
    if (owned) {
      // The pool of DB_POOL_SIZE=auto is the one the server sizes.
      app.sizeForServing(vmArguments: vmOptions(dartVmOptions));
      try {
        await app.boot();
        // As serve does: APP_ISOLATES=auto chose several isolates, and the
        // booted application shows a store of one isolate the environment
        // did not. Held to 1, without a second boot.
        app.holdForIsolateState();
      } catch (error) {
        checks.add(
          DoctorCheck(CheckStatus.error, 'Application boot', '$error'),
        );
        return checks;
      }
    }
    try {
      await app.run(() async {
        checks.addAll(
          await _appChecks(app, paths, root, production: production),
        );
      });
    } finally {
      if (owned) {
        await app.shutdown();
      }
    }
    return checks;
  }

  /// `doctor --live` (#448): asks each process of the server running here
  /// for `/_daravel/doctor` and prints its checks. 1 when a check fails or
  /// a process cannot be asked.
  Future<int> _live() async {
    final results = argResults!;
    // Booted for its environment and settings only, as the server reads
    // them (.env included).
    final app = createApp();
    final Env env;
    final String? configured;
    try {
      await app.boot();
      env = app.env;
      configured = app.config.section<LiveDoctorConfig>().token;
    } on Object catch (error) {
      stderr.writeln('The application does not boot: $error');
      return 1;
    } finally {
      await app.shutdown();
    }
    // Trimmed, as the server trims DOCTOR_LIVE_TOKEN.
    final token = ((results['token'] as String?) ?? configured)?.trim();
    if (token != null && token.isNotEmpty && !_headerSafe(token)) {
      // Never shown: it is the server's secret.
      stderr.writeln(
        'The token holds a character an HTTP header cannot carry (a line '
        'break, another control character or a non-ASCII one), so it is not '
        "the server's DOCTOR_LIVE_TOKEN: check the value given.",
      );
      return 1;
    }
    if (token == null || token.isEmpty) {
      stderr.writeln(
        'DOCTOR_LIVE_TOKEN is not set, so the server serves no live '
        'diagnosis. Set it (32 characters or more, for example `openssl '
        'rand -hex 32`) in the environment the server starts with, restart '
        'it, and run this where the same .env is read (or pass --token).',
      );
      return 1;
    }
    final List<Uri> targets;
    // Pin the checked localhost addresses. Literal HTTPS targets also
    // need the connection factory so a stalled handshake can be closed.
    List<InternetAddress>? pinned;
    final given = results['url'] as String?;
    if (given != null) {
      final uri = Uri.tryParse(given);
      if (uri == null || !uri.hasScheme || !_loopbackUri(uri)) {
        usageException(
          '--url must be an http:// or https:// URL on this machine (localhost, '
          '127.0.0.1 or [::1]): the server answers the live diagnosis '
          'nowhere else, and the token is not sent elsewhere.',
        );
      }
      if (uri.host.toLowerCase() == 'localhost') {
        pinned = await _localhostLoopback();
        if (pinned == null) {
          stderr.writeln(
            'localhost does not resolve to loopback addresses only here, so '
            'the token could leave this machine: use --url with 127.0.0.1 or '
            '[::1].',
          );
          return 1;
        }
      } else if (uri.isScheme('https')) {
        pinned = [InternetAddress(uri.host)];
      }
      targets = [
        uri.path.isEmpty || uri.path == '/'
            ? uri.replace(path: LiveDoctorConfig.path)
            : uri,
      ];
    } else {
      final (options, refused) = _serveOptionsOf(env);
      if (options == null) {
        stderr.writeln('The server settings cannot be read: $refused');
        return 1;
      }
      final processes = env.integer('APP_PROCESSES', 1);
      // After every other swap the processes are on the other ports, as the
      // server tells; one that could not write it down is looked for.
      // ignore: invalid_use_of_internal_member (where the server says it is)
      var ports = await servingPorts(app.basePath, options.port);
      if (ports.isEmpty) {
        ports = [
          for (var index = 0; index < (processes < 1 ? 1 : processes); index++)
            options.port + index,
        ];
        if (_swapsAlone(env, processes) &&
            !await _listens(options.port) &&
            await _listens(options.port + 1)) {
          ports = [options.port + 1];
        }
      }
      targets = [
        for (final port in ports)
          Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: port,
            path: LiveDoctorConfig.path,
          ),
      ];
    }
    final queues = results['queues'] as String?;
    final json = results['json'] as bool;
    final client = HttpClient()
      ..connectionTimeout = _connectTimeout
      ..findProxy = (_) => 'DIRECT';
    if (pinned case final addresses?) {
      client.connectionFactory = (uri, _, _) =>
          pinnedConnection(uri, addresses, timeout: _connectTimeout);
    }
    var failed = 0;
    var incomplete = false;
    final answers = <String, Object?>{};
    try {
      for (final base in targets) {
        final target = queues == null || queues.trim().isEmpty
            ? base
            : base.replace(
                queryParameters: {...base.queryParameters, 'queues': queues},
              );
        // Without user info or query: either may hold a secret.
        final shown = Uri(
          scheme: target.scheme,
          host: target.host,
          port: target.port,
          path: target.path,
        ).toString();
        final Map<String, Object?> body;
        try {
          final request = await client.getUrl(target).timeout(_connectTimeout);
          // A redirect is never followed: the token would go along.
          request
            ..followRedirects = false
            ..headers.set('authorization', 'Bearer $token');
          final response = await request.close().timeout(
            const Duration(seconds: 15),
          );
          final text = await response
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(seconds: 15));
          if (response.statusCode != 200) {
            stderr.writeln(
              '$shown answered ${response.statusCode}: ${switch (response.statusCode) {
                401 => 'the token is not the server\'s DOCTOR_LIVE_TOKEN',
                >= 300 && < 400 => 'a redirect (to ${redactUrlInText(response.headers.value('location') ?? 'nowhere')}), not followed: ask the server itself with --url',
                404 => 'the live diagnosis is off there (DOCTOR_LIVE_TOKEN unset when it started), or it is not a Daravel server',
                _ => 'not a live diagnosis',
              }}.',
            );
            failed++;
            continue;
          }
          body = (jsonDecode(text) as Map).cast<String, Object?>();
        } on Object catch (error) {
          // The kind of failure only: an exception's text may quote a
          // header, the token's included.
          stderr.writeln('Cannot ask $shown: ${_askFailure(error)}');
          failed++;
          continue;
        }
        // Evaluated whatever the output: --json exits 1 on a failed check
        // too.
        final report = LiveReport(body);
        final checks = report.checks();
        failed += checks.where((c) => c.status == .error).length;
        incomplete = incomplete || !report.complete;
        if (json) {
          answers[shown] = body;
          continue;
        }
        stdout.writeln(targets.length > 1 ? '$shown\n' : '');
        for (final check in checks) {
          stdout.writeln(
            '${check.symbol} ${check.title}'
            '${check.detail == null ? '' : '\n         ${check.detail}'}',
          );
        }
      }
    } finally {
      client.close(force: true);
    }
    if (json) {
      stdout.writeln(
        const JsonEncoder.withIndent('  ').convert(
          targets.length == 1 && answers.length == 1
              ? answers.values.single
              : answers,
        ),
      );
    } else {
      stdout.writeln(
        failed > 0
            ? '\n$failed check(s) need attention.'
            : incomplete
            ? '\nNo check failed, but the answer is incomplete: not every '
                  'isolate reported (see above).'
            : '\nAll checks passed.',
      );
    }
    return failed == 0 ? 0 : 1;
  }

  /// Whether [token] can go in a header as it is: printable ASCII only.
  static bool _headerSafe(String token) =>
      token.codeUnits.every((c) => c >= 0x20 && c < 0x7F);

  /// How `--url` resolves `localhost`, for tests.
  @visibleForTesting
  static Future<List<InternetAddress>> Function(String host) lookup =
      InternetAddress.lookup;

  /// The addresses `localhost` resolves to here, or null unless there is
  /// one and every one is a loopback address.
  static Future<List<InternetAddress>?> _localhostLoopback() async {
    try {
      final addresses = await lookup('localhost');
      return addresses.isNotEmpty && addresses.every((a) => a.isLoopback)
          ? addresses
          : null;
    } on SocketException {
      return null;
    }
  }

  static Future<bool> _listens(int port) async {
    try {
      (await Socket.connect(
        '127.0.0.1',
        port,
        timeout: _connectTimeout,
      )).destroy();
      return true;
    } on Object {
      return false;
    }
  }

  static const _connectTimeout = Duration(seconds: 5);

  /// What went wrong asking a server, without the exception's text.
  static String _askFailure(Object error) => switch (error) {
    TimeoutException() => 'no answer in time',
    SocketException(:final osError?) => 'cannot connect (${osError.message})',
    SocketException() => 'cannot connect',
    HandshakeException() => 'the TLS handshake failed',
    FormatException() || TypeError() => 'the answer is not a live diagnosis',
    HttpException() => 'the HTTP exchange failed',
    _ => 'it failed (${error.runtimeType})',
  };

  static bool _loopbackUri(Uri uri) {
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host == 'localhost') {
      return true;
    }
    return InternetAddress.tryParse(host)?.isLoopback ?? false;
  }

  /// Whether [a] and [b] are one directory, links resolved.
  static bool _sameDirectory(String a, String b) {
    String real(String path) {
      try {
        return Directory(path).resolveSymbolicLinksSync();
      } on FileSystemException {
        return p.normalize(p.absolute(path));
      }
    }

    return p.equals(real(a), real(b));
  }

  /// The checks of the booted [app]. [paths] is the source tree (null in a
  /// build bundle) and [root] the directory whose `.env` and `storage/`
  /// are checked: the project's or the bundle's.
  Future<List<DoctorCheck>> _appChecks(
    Application app,
    ProjectPaths? paths,
    String? root, {
    required bool production,
  }) async {
    final checks = <DoctorCheck>[];
    final appConfig = app.config.section<AppConfig>();
    final env = app.env;
    checks.add(
      DoctorCheck(
        CheckStatus.ok,
        'Application boots (APP_ENV=${appConfig.env})',
      ),
    );
    if (production && !appConfig.isProduction) {
      checks.add(
        DoctorCheck(
          CheckStatus.error,
          'doctor --production with APP_ENV=${appConfig.env}',
          'Set APP_ENV=production: the checks that only apply there '
              '(debug mode, the application key, /metrics, the queue, '
              'hashing) were skipped, so this run proves nothing about the '
              'deployed configuration.',
        ),
      );
    }
    checks.addAll(_productionChecks(app, appConfig, root));
    if (horizonSqliteCheck(app, production: production) case final check?) {
      checks.add(check);
    }

    for (final issue in ConfigValidator(
      extraChecks: app.configChecks,
    ).validate(env, app.config)) {
      checks.add(
        DoctorCheck(
          issue.isError ? CheckStatus.error : CheckStatus.warning,
          'Config: ${issue.message}',
        ),
      );
    }
    final key = env.maybeString('APP_KEY');
    if (key != null && key.isNotEmpty) {
      try {
        Encrypter.fromAppKey(key);
        checks.add(
          const DoctorCheck(CheckStatus.ok, 'APP_KEY is a valid 32-byte key'),
        );
      } on DaravelException catch (e) {
        checks.add(DoctorCheck(CheckStatus.error, 'APP_KEY', e.message));
      }
    }

    // ignore: invalid_use_of_internal_member (the words of the boot)
    final missing = app.container.make<AuthManager>().missingDefaultGuard;
    if (missing case (:final title, :final advice)?) {
      checks.add(
        // A note with --production: a container starts with that gate, and
        // an application whose routes all name their guard works.
        DoctorCheck(
          production ? CheckStatus.notice : CheckStatus.warning,
          title,
          advice,
        ),
      );
    }

    final stopwatch = Stopwatch()..start();
    final db = app.config.section<DatabaseConfig>();
    var reachable = false;
    try {
      await DB.manager.select('SELECT 1');
      reachable = true;
      checks.add(
        DoctorCheck(
          CheckStatus.ok,
          'Database [${db.defaultConnection}] reachable '
          '(${stopwatch.elapsedMilliseconds} ms)',
        ),
      );
    } catch (error) {
      checks.add(
        DoctorCheck(
          CheckStatus.error,
          'Database [${db.defaultConnection}] unreachable',
          '$error',
        ),
      );
    }
    for (final check
        in app.healthChecker.checks.whereType<AdvisingHealthCheck>()) {
      try {
        for (final (:title, :detail) in await check.advice().timeout(
          const Duration(seconds: 10),
        )) {
          checks.add(
            // A note with --production: a container starts with that gate,
            // and the application has worked with the service as it is.
            DoctorCheck(
              production ? CheckStatus.notice : CheckStatus.warning,
              title,
              detail,
            ),
          );
        }
      } on Object catch (error) {
        checks.add(
          DoctorCheck(
            CheckStatus.notice,
            'How [${check.name}] is set up could not be read',
            redactUrlInText('$error'),
          ),
        );
      }
    }
    // `serve` would refuse to start: an error, and the checks that need
    // what it reads are left out.
    final (serve, refused) = _serveOptionsOf(
      env,
      isolates: app.serverSizing?.isolates,
    );
    if (refused != null) {
      checks.add(
        DoctorCheck(
          CheckStatus.error,
          'The server settings are refused',
          refused,
        ),
      );
    }
    // APP_PROCESSES that serve cannot read: an error in every environment,
    // and the checks that count processes are left out.
    int? processes;
    try {
      processes = env.integer('APP_PROCESSES', 1);
    } on EnvException catch (error) {
      checks.add(
        DoctorCheck(
          CheckStatus.error,
          'The process settings are refused',
          error.message,
        ),
      );
    }
    final connection = db.connections[db.defaultConnection];
    // The pool the driver really opens: DB_POOL_SIZE, `pool=` in DB_URL,
    // or the connection's own; the driver's 10 without one. Another
    // driver's pool is its own.
    var pool = 10;
    if (DatabaseConfig.pooledDrivers.contains(connection?.driver)) {
      try {
        pool =
            DatabaseConfig.poolSizeOption(
              connection?.options['pool'],
              connection: db.defaultConnection,
            ) ??
            10;
      } on ConfigException {
        // The boot refused it, and said so.
      }
    }
    final appZone = env.string('APP_TIMEZONE', 'UTC');
    if (appZone.toUpperCase() != 'UTC' &&
        env.string('SCHEDULE_TIMEZONE', '').isEmpty &&
        App.make<Schedule>().tasks.isNotEmpty) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          'Scheduled tasks run in UTC, not APP_TIMEZONE ($appZone)',
          'Laravel runs them in APP_TIMEZONE; set SCHEDULE_TIMEZONE=$appZone '
              'to match it.',
        ),
      );
    }
    if (paths != null &&
        connection?.driver == 'sqlite' &&
        systemSqliteConfigured(paths.root)) {
      checks.add(
        const DoctorCheck(
          CheckStatus.warning,
          'pubspec sets sqlite3 source: system but the database is SQLite',
          'Every build then loads SQLite from the OS; remove the hooks block '
              'or install libsqlite3 on the servers.',
        ),
      );
    }
    final driver = connection?.driver;
    if (reachable && (driver == 'mysql' || driver == 'mariadb')) {
      Object? offset;
      try {
        final rows = await DB.manager.select(MySqlDriver.sessionOffsetQuery);
        offset = rows.firstOrNull?['session_offset'];
      } catch (_) {
        // Reported as not checked below.
      }
      checks.add(
        mysqlSessionTimeZoneCheck(
          db.defaultConnection,
          offset,
          timeZone: connection?.options['timezone'] as String?,
        ),
      );
    }
    if (serve != null &&
        processes != null &&
        DatabaseConfig.pooledDrivers.contains(driver)) {
      // Every isolate opens a pool of its own: the HTTP workers, the
      // embedded queue worker and scheduler, in each of APP_PROCESSES
      // processes. Leave room for separate workers, migrations and other
      // clients (a Laravel app on the same database).
      // 1 or less is one process, as the server and the planner count it.
      final counted = processes < 1 ? 1 : processes;
      final embedded = serve.embeddedIsolates;
      // APP_ISOLATES=0 serves in the process: one isolate.
      final serving = serve.isolates < 1 ? 1 : serve.isolates;
      final swaps = _swapsAlone(env, processes);
      final total = pool * (serving + embedded) * counted;
      final formula = [
        '$pool × ',
        if (embedded > 0) '(',
        '$serving isolates',
        if (embedded > 0) ' + $embedded embedded)',
        if (counted > 1) ' × $counted processes',
        ' = $total',
        // The release that serves and the next one, each with its pools.
        if (swaps) ', ${total * 2} during a swap',
      ].join();
      final most = swaps ? total * 2 : total;
      final isPostgres = DatabaseConfig.postgresDrivers.contains(driver);
      int? limit;
      if (reachable) {
        try {
          // MySQL and MariaDB answer a (Variable_name, Value) row.
          final rows = await DB.manager.select(
            isPostgres
                ? 'SHOW max_connections'
                : "SHOW VARIABLES LIKE 'max_connections'",
          );
          limit = int.tryParse(
            '${rows.first[isPostgres ? 'max_connections' : 'Value']}',
          );
        } catch (_) {
          // A proxy such as PgBouncer may not answer SHOW: skipped below.
        }
      }
      if (limit == null) {
        checks.add(
          DoctorCheck(
            CheckStatus.notice,
            'Connection pool: $formula per instance '
            '(max_connections check skipped)',
            reachable
                ? 'The server did not answer SHOW max_connections.'
                : 'The database is unreachable.',
          ),
        );
      } else if (most > limit * 0.8) {
        checks.add(
          DoctorCheck(
            CheckStatus.warning,
            'Connection pool: $formula of max_connections=$limit',
            'Each instance can open $most connections; lower DB_POOL_SIZE, '
                'APP_ISOLATES or APP_PROCESSES, raise max_connections, or '
                'put ${isPostgres ? 'PgBouncer' : 'ProxySQL'} in front.',
          ),
        );
      } else {
        checks.add(
          DoctorCheck(
            CheckStatus.ok,
            'Connection pool: $formula of max_connections=$limit',
          ),
        );
      }
    }
    if (idleTransactionTimeoutCheck(connection) case final check?) {
      checks.add(check);
    }
    if (sharedReadsCheck(connection, app.env) case final check?) {
      checks.add(check);
    }
    if (reachable) {
      final url = app.env.maybeString('DB_URL') ?? '';
      if (await unixSocketCheck(
            connection,
            DB.manager.select,
            hasUrl: url.trim().isNotEmpty,
          )
          case final check?) {
        checks.add(check);
      }
    }
    if (serve != null && db.sharesSqliteFile(serve.isolates)) {
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          'SQLite file shared by ${serve.isolates} isolates',
          'SQLite calls are synchronous: a worker waiting for another '
              'isolate\'s write lock (busy_timeout, up to 5 s) blocks its '
              'event loop. Use PostgreSQL for production with '
              'APP_ISOLATES > 1.',
        ),
      );
    }
    // What auto chose and why: the line the server logs when it starts.
    if (app.describeServerSizing() case final sized?) {
      checks.add(
        DoctorCheck(CheckStatus.notice, 'What a server starts with', sized),
      );
    }
    if (serve != null) {
      for (final kept in app.isolateLocalState(serve.isolates)) {
        checks.add(
          DoctorCheck(
            CheckStatus.notice,
            '${kept.setting} kept in each of ${serve.isolates} isolates',
            kept.advice,
          ),
        );
      }
      // What serve refuses when it starts, in the process that starts the
      // others with APP_PROCESSES.
      if (app.queueRefusal(serve) case final refused?) {
        checks.add(
          DoctorCheck(
            CheckStatus.error,
            'The queue settings are refused',
            refused,
          ),
        );
      }
      checks.addAll(await _nativeChecks(app, serve, paths?.root));
    }
    // What serve warns of once with APP_PROCESSES.
    if (processes != null) {
      for (final kept in app.processLocalState(processes)) {
        checks.add(
          DoctorCheck(
            CheckStatus.warning,
            '${kept.setting} differs between the $processes processes',
            kept.advice,
          ),
        );
      }
    }
    final cores = usableProcessors;
    // What auto chose is said in its line, with why.
    if (serve != null &&
        serve.isolates == 1 &&
        cores > 1 &&
        app.serverSizing?.isolates == null) {
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          'APP_ISOLATES=1: you are using 1 of $cores cores',
          isolateSizingAdvice(
                production: true,
                isolates: 1,
                processors: cores,
              ) ??
              '',
        ),
      );
    }
    final budget = serve == null
        ? null
        : isolateBudgetAdvice(
            isolates: serve.isolates,
            hashing: app.config.section<HashConfig>().effectiveConcurrencyFor(
              vmOptions(dartVmOptions),
            ),
            concurrency: Concurrency.maxWorkers,
            embedded: serve.embeddedIsolates,
            vmArguments: vmOptions(dartVmOptions),
          );
    if (budget != null) {
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          'More isolates can be busy at once than the Dart VM runs at a time',
          '$budget DART_VM_OPTIONS in the environment doctor runs in: '
              '${dartVmOptions.isEmpty ? 'not set' : dartVmOptions}. The VM '
              'does not read it from .env.',
        ),
      );
    }
    checks.addAll(_clusterChecks(app));
    // What a server logs as warnings when it starts (#735); a notice here,
    // so that `--production` does not fail on advice.
    for (final kept in app.localDisksAcrossInstances()) {
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          '${kept.setting} keeps its files on this machine',
          kept.advice,
        ),
      );
    }
    if (processes != null) {
      checks.addAll(_processChecks(app, processes));
      if (production && serve != null) {
        checks.addAll(_topologyChecks(serve.isolates, processes, cores));
      }
    }
    final logLevel = LogLevel.parse(env.string('LOG_LEVEL', 'debug'));
    if (logLevel.index < LogLevel.warning.index) {
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          'LOG_LEVEL=${logLevel.name} is below warning',
          'At info and debug the server writes a line for every request, '
              'which is real I/O at high request rates; LOG_LEVEL=warning '
              'keeps warnings and errors.',
        ),
      );
    }
    if (serve != null) {
      // ignore: invalid_use_of_internal_member (the rule of the server)
      if (app.inMemoryDatabaseRefusal(serve) case final refused?) {
        checks.add(
          DoctorCheck(
            CheckStatus.error,
            'In-memory SQLite cannot be shared across isolates',
            refused,
          ),
        );
      }
      // ignore: invalid_use_of_internal_member (the rule of the server)
      if (app.embeddedWorkersRefusal(serve) case final refused?) {
        checks.add(
          DoctorCheck(
            CheckStatus.error,
            'The embedded workers are refused',
            refused,
          ),
        );
      }
    }

    if (serve != null) {
      try {
        final socket = await ServerSocket.bind(serve.host, serve.port);
        await socket.close();
        checks.add(
          DoctorCheck(
            CheckStatus.ok,
            'Port ${serve.host}:${serve.port} is free',
          ),
        );
      } on SocketException catch (e) {
        final reason = e.osError?.message ?? e.message;
        checks.add(
          addressInUse(e)
              // A notice, never a failure of `doctor --production`: on a
              // redeploy the server being replaced holds the port until
              // the restart the gate allows, and doctor cannot tell that
              // listener from another program's.
              ? DoctorCheck(
                  CheckStatus.notice,
                  'Port ${serve.host}:${serve.port} is in use',
                  'Expected while the server being replaced still runs; '
                      'otherwise another program holds it ($reason).',
                )
              // Any other refusal (an address this machine does not have,
              // a port it may not bind) refuses `serve` the same way.
              : DoctorCheck(
                  CheckStatus.warning,
                  'Port ${serve.host}:${serve.port} cannot be bound',
                  '$reason. `serve` cannot listen there either: check '
                      'APP_HOST and APP_PORT.',
                ),
        );
      }
      checks.add(bodyLimitsCheck(app, serve));
    }

    if (root != null) {
      final storage = Directory(p.join(root, 'storage'));
      try {
        await storage.create(recursive: true);
        final probe = File(p.join(storage.path, '.doctor'));
        await probe.writeAsString('ok');
        await probe.delete();
        checks.add(const DoctorCheck(CheckStatus.ok, 'storage/ is writable'));
      } on FileSystemException catch (e) {
        checks.add(
          DoctorCheck(CheckStatus.error, 'storage/ is not writable', e.message),
        );
      }
    }

    final metrics = app.config.section<MetricsConfig>();
    if (appConfig.isProduction && metrics.enabled && metrics.token == null) {
      checks.add(
        const DoctorCheck(
          CheckStatus.warning,
          '/metrics is public in production',
          'Set METRICS_TOKEN or expose metrics only on a private network.',
        ),
      );
    }
    final queue = app.config.section<QueueConfig>();
    if (appConfig.isProduction && queue.defaultConnection == 'sync') {
      checks.add(
        const DoctorCheck(
          CheckStatus.warning,
          'QUEUE_CONNECTION=sync in production',
          'Jobs run inside requests; use the database driver and queue:work.',
        ),
      );
    }
    checks.addAll(await waitingJobsChecks(app, reachable: reachable));
    // Last: a factory may change what the checks above look at.
    checks.addAll(await _singletonChecks(app, paths, root));
    return checks;
  }

  /// `APP_CLUSTERED=true` (#734): the stores `serveWith` refuses there, in
  /// every environment, are an error, as they are for `serve`. Unset, a
  /// production server only logs a warning, which doctor leaves out:
  /// `doctor --production` fails on any warning, and that server starts.
  static List<DoctorCheck> _clusterChecks(Application app) {
    final env = app.env;
    final raw = env.maybeString('APP_CLUSTERED')?.trim() ?? '';
    if (raw.isEmpty) {
      return const [];
    }
    final bool clustered;
    try {
      clustered = env.boolean('APP_CLUSTERED');
    } on EnvException catch (e) {
      return [
        DoctorCheck(
          CheckStatus.error,
          'APP_CLUSTERED=$raw is not a boolean',
          '${e.message} serve refuses to start.',
        ),
      ];
    }
    if (!clustered) {
      return const [];
    }
    // In the order of serve: the opt-out is read only for unshared stores.
    // ignore: invalid_use_of_internal_member (the rule of the server)
    final unshared = app.storesNotShared(instances: true);
    if (unshared.isEmpty) {
      return const [];
    }
    try {
      if (env.boolean('APP_PROCESSES_ALLOW_UNSHARED_STATE')) {
        return const [];
      }
    } on EnvException catch (e) {
      final allow = env.maybeString('APP_PROCESSES_ALLOW_UNSHARED_STATE');
      return [
        DoctorCheck(
          CheckStatus.error,
          'APP_CLUSTERED=true with APP_PROCESSES_ALLOW_UNSHARED_STATE=$allow, '
              'which is not a boolean',
          '${e.message} serve refuses to start.',
        ),
      ];
    }
    return [
      DoctorCheck(
        CheckStatus.error,
        'APP_CLUSTERED=true with state other instances would not see: '
            '${unshared.join(', ')}',
        'serve refuses to start: point these at database or redis, or set '
            'APP_PROCESSES_ALLOW_UNSHARED_STATE=true to accept caches, rate '
            'limits and locks of their own in every instance.',
      ),
    ];
  }

  /// The stores `serve` refuses with [processes] above 1 (ADR-027), in
  /// every environment, are an error, as they are there. What it only warns
  /// of when it starts is a notice.
  static List<DoctorCheck> _processChecks(Application app, int processes) {
    if (processes <= 1) {
      return const [];
    }
    try {
      if (app.env.boolean('APP_PROCESSES_ALLOW_UNSHARED_STATE')) {
        return const [];
      }
    } on EnvException catch (error) {
      return [
        DoctorCheck(
          CheckStatus.error,
          'The process settings are refused',
          error.message,
        ),
      ];
    }
    // ignore: invalid_use_of_internal_member (the rule of the server)
    final unshared = app.storesNotShared(instances: false);
    if (unshared.isNotEmpty) {
      return [
        DoctorCheck(
          CheckStatus.error,
          'APP_PROCESSES=$processes with per-process state: '
              '${unshared.join(', ')}',
          'serve refuses to start: point these at database or redis, or '
              'set APP_PROCESSES_ALLOW_UNSHARED_STATE=true to accept '
              'per-process caches, rate limits and locks.',
        ),
      ];
    }
    return const [];
  }

  /// `--production` only (ADR-031): how to spread [isolates] over
  /// processes, and the VM option for allocation-heavy endpoints. Advice,
  /// so notices.
  List<DoctorCheck> _topologyChecks(int isolates, int processes, int cores) {
    final checks = <DoctorCheck>[];
    if (processes <= 1 && isolates >= 4) {
      final suggested = cores ~/ 2 < 1 ? 1 : cores ~/ 2;
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          'APP_ISOLATES=$isolates in one process',
          'Endpoints that allocate a lot per request scale better across '
              'processes: try APP_PROCESSES=$suggested with APP_ISOLATES=2 '
              'behind the proxy (operations guide, Isolates). In '
              'bench/README.md four isolates of one process took 81–90 ms '
              'each, four processes 28 ms each.',
        ),
      );
    }
    if (isolates > 1 || processes > 1) {
      checks.add(
        const DoctorCheck(
          CheckStatus.notice,
          'DART_VM_OPTIONS=--new_gen_semi_max_size=128',
          'Reduces GC pauses on allocation-heavy endpoints (measured '
              '81–90 ms → 70–77 ms, bench/README.md). Set it in the '
              'service environment; doctor does not set it.',
        ),
      );
    }
    return checks;
  }

  /// Makes every singleton, as the first request that needs it would: an
  /// error for each that takes what belongs to one request, which that
  /// request would find as a `500`. One that fails for another reason (a key
  /// that is not set here, say) is a note: it was not checked.
  Future<List<DoctorCheck>> _singletonChecks(
    Application app,
    ProjectPaths? paths,
    String? root,
  ) async {
    final failed = await app.buildSingletons();
    final refused = <BindingKey, ScopeRequiredException>{
      for (final MapEntry(:key, :value) in failed.entries)
        if (value is ScopeRequiredException) value.singleton ?? key: value,
    };
    final others = [
      for (final MapEntry(:key, :value) in failed.entries)
        if (value is! ScopeRequiredException)
          '$key: ${redactUrlInText('$value'.split('\n').first)}'
              '${value is BindingResolutionException ? ' If a middleware puts '
                        'it into the request, the singleton is refused there: '
                        'let it keep the container and ask when it is used.' : ''}',
    ];
    return [
      for (final MapEntry(:key, :value) in refused.entries)
        DoctorCheck(
          CheckStatus.error,
          'Singleton $key takes what belongs to one request',
          '${value.message}'
              // ignore: invalid_use_of_internal_member (made for this)
              '${switch (projectFrames(value.askedAt, root, paths?.packageName)) {
                [] => '',
                [final asked] => '\n         In $asked.',
                [final asked, ..., final from] => '\n         In $asked, from $from.',
              }}',
        ),
      if (others.isNotEmpty)
        DoctorCheck(
          CheckStatus.notice,
          '${others.length} singleton(s) could not be built here, so whether '
          'they take what belongs to one request is not known',
          others.join('\n         '),
        ),
      if (failed.isEmpty)
        const DoctorCheck(
          CheckStatus.ok,
          'Singletons take nothing that belongs to one request',
        ),
    ];
  }

  /// What must not reach production: no application key (an error even
  /// without `--production`), password hashing weakened below Laravel's
  /// defaults or with its format check off (warnings, so the gate fails),
  /// and two notes: a plain-`http` `APP_URL` and secrets in a plain `.env`
  /// where `env:encrypt` is available. Nothing here fires outside
  /// `APP_ENV=production`.
  List<DoctorCheck> _productionChecks(
    Application app,
    AppConfig appConfig,
    String? root,
  ) {
    if (!appConfig.isProduction) {
      return const [];
    }
    final checks = <DoctorCheck>[];
    // Since 1.29 load shedding also counts the time queries wait for a
    // pooled database connection: a threshold chosen for the event loop
    // alone (200ms was the .env.example value before) refuses requests in
    // short bursts.
    final rawDelay = app.env.maybeString('HTTP_MAX_QUEUE_DELAY')?.trim();
    if (rawDelay != null && rawDelay.isNotEmpty) {
      Duration? delay;
      try {
        delay = ServeOptions.parseMaxQueueDelay(rawDelay);
      } on Exception {
        // Refused at serve (an EnvException; a number too large for a
        // duration, a FormatException); not a note.
      }
      if (delay != null && delay < ServeOptions.defaultMaxQueueDelay) {
        checks.add(
          DoctorCheck(
            CheckStatus.notice,
            'HTTP_MAX_QUEUE_DELAY=$rawDelay is below the 500ms default',
            'Since 1.29 it also counts the time queries wait for a pooled '
                'database connection, so a short burst can answer 503 '
                '(200ms was the .env.example value before 1.29). Remove it '
                'for the default, or keep it if you measured it.',
          ),
        );
      }
    }
    try {
      if (CancelOnTimeout.fromEnv(app.env) == .observe) {
        checks.add(
          const DoctorCheck(
            CheckStatus.notice,
            'HTTP_CANCEL_ON_TIMEOUT=enforce is not set',
            'The work of a request answered 503 at its timeout runs on, with '
                'its connection, and may still write. enforce cancels it: '
                'see first which routes the "timed out after" log lines '
                'name.',
          ),
        );
      }
    } on ConfigException {
      // Refused at serve; not a note.
    }
    final key = app.env.maybeString('APP_KEY') ?? '';
    if (key.isEmpty) {
      checks.add(
        const DoctorCheck(
          CheckStatus.error,
          'APP_KEY is not set in production',
          'Encryption, signed URLs and tokens need it: run '
              '`dartisan key:generate`.',
        ),
      );
    }
    // A revoked JWT lives in the default cache store (or `process` when
    // that is per isolate); `memory` and `process` are emptied by a
    // restart and evict silently, so a revoked token comes back.
    final auth = app.container.make<AuthManager>();
    final hasJwt = auth.guardNames.any(
      (name) => auth.guard(name) is JwtGuard<Authenticatable>,
    );
    final cacheStore = app.config.section<CacheConfig>().defaultStore;
    // ignore: invalid_use_of_internal_member (the rule of the server)
    final isVolatile = app.isVolatileStore;
    if (hasJwt && isVolatile(cacheStore)) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          'JWT denylist in the $cacheStore cache store in production',
          'Revoked tokens are forgotten on restart and when the store '
              'evicts entries (CACHE_PROCESS_MAX_ENTRIES). Set '
              'CACHE_STORE=database (Laravel\'s cache table) or redis, or '
              'pass the JWT guard a persistent denylist.',
        ),
      );
    }
    // The answers of idempotent routes are lost in the same two ways, and
    // then a repeated request runs again.
    final volatile = {
      for (final route in app.router.routes)
        if (route.idempotency case final idempotency?)
          idempotency.store ?? cacheStore,
    }.where(isVolatile);
    for (final store in volatile) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          'Idempotent routes in the $store cache store in production',
          'Stored answers are forgotten on restart and when the store is '
              'full, and a repeated request then runs again. Set '
              'CACHE_STORE=database or redis, or name such a store in '
              'idempotent(store:).',
        ),
      );
    }
    // Each key a client makes up keeps one answer for the ttl.
    bool limits(Middleware m) =>
        m is ThrottleMiddleware || m is AuthenticateMiddleware;
    final open = app.kernel.middleware.orderedGlobal.any(limits)
        ? const <String>[]
        : [
            for (final route in app.router.routes)
              if (route.idempotency != null &&
                  !route.resolvedMiddleware.any(limits))
                '${route.methods.join('|')} ${route.path}',
          ];
    if (open.isNotEmpty) {
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          'Idempotent route without throttle or auth',
          '${open.join(', ')}: each new Idempotency-Key keeps one answer in '
              'the cache store, and nothing the framework knows limits how '
              'many a guest sends. Add the throttle middleware, which runs '
              'first.',
        ),
      );
    }
    final hashing = app.config.section<HashConfig>();
    if (!hashing.verify) {
      checks.add(
        const DoctorCheck(
          CheckStatus.warning,
          'HASH_VERIFY=false in production',
          'Hashes of a weaker format are accepted; set HASH_VERIFY=true.',
        ),
      );
    }
    if (hashing.driver == HashDriver.bcrypt && hashing.bcryptRounds < 10) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          'BCRYPT_ROUNDS=${hashing.bcryptRounds} in production',
          'Laravel uses 12; below 10 passwords are cheap to brute-force.',
        ),
      );
    }
    if (hashing.driver == HashDriver.pbkdf2) {
      checks.add(
        const DoctorCheck(
          CheckStatus.notice,
          'HASH_DRIVER=pbkdf2 in production',
          'bcrypt (the default) or argon2id resist GPU attacks; existing '
              'hashes are upgraded at login.',
        ),
      );
    }
    if (Uri.tryParse(appConfig.url)?.scheme == 'http') {
      checks.add(
        DoctorCheck(
          CheckStatus.notice,
          'APP_URL=${appConfig.url} is plain http',
          'Signed URLs, redirects and links will be served without TLS.',
        ),
      );
    }
    if (Uri.tryParse(appConfig.url)?.scheme == 'https') {
      checks.add(
        const DoctorCheck(
          CheckStatus.notice,
          'APP_URL is https; the server itself speaks plain HTTP',
          'TLS ends at a proxy in front of it. Requests see https and the '
              'public host only from a proxy TRUSTED_PROXIES trusts '
              '(X-Forwarded-Proto and -Host from anyone else are ignored).',
        ),
      );
    }
    // Settings serve refuses are reported with the other app checks.
    // Only the limits are read here: the number of isolates does not count.
    final (serve, _) = _serveOptionsOf(app.env);
    if (serve != null && serve.maxBodyBytes == null) {
      checks.add(
        const DoctorCheck(
          CheckStatus.warning,
          'HTTP_MAX_BODY=0 in production',
          'Requests have no body limit: a client can make a worker buffer '
              'gigabytes. Leave it unset (50 MiB) or set the largest upload '
              'you accept.',
        ),
      );
    }
    final typeLimitsOff = [
      if (app.kernel.jsonBodyLimit == null) 'HTTP_MAX_JSON_BODY',
      if (app.kernel.formBodyLimit == null) 'HTTP_MAX_FORM_BODY',
    ];
    final bodyMiddleware = app.kernel.middleware.orderedGlobal
        .whereType<BodyLimitsMiddleware>()
        .isNotEmpty;
    if (typeLimitsOff.isNotEmpty && !bodyMiddleware) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          '${typeLimitsOff.join(', ')}=0 in production',
          'JSON or form bodies are read up to HTTP_MAX_BODY (50 MiB), as '
              'before 1.28.0: one large body makes a worker parse and '
              'validate it all. Leave them unset (1 MiB) or set the largest '
              'body you accept.',
        ),
      );
    }
    final headerLimitsOff = [
      if (serve != null && serve.maxHeaderBytes == null)
        'HTTP_MAX_HEADER_BYTES',
      if (serve != null && serve.maxHeaderLineBytes == null)
        'HTTP_MAX_HEADER_LINE_BYTES',
      if (serve != null && serve.maxHeaders == null) 'HTTP_MAX_HEADERS',
    ];
    if (headerLimitsOff.isNotEmpty) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          '${headerLimitsOff.join(', ')}=0 in production',
          'Request headers reach the application up to the 1 MiB dart:io '
              'reads. Leave them unset (32 KiB, 16 KiB, 100), unless a proxy '
              'in front limits headers already.',
        ),
      );
    }
    if (serve == null ? null : _sendTimeoutOff(app.env, serve)
        case final name?) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          '$name=0 in production',
          'A client that takes nothing of its answer keeps it in memory, and '
              'its request in flight, for as long as it likes. Leave it unset '
              '(300s), unless a proxy in front ends such a client.',
        ),
      );
    }
    final multipartOff = [
      for (final name in const [
        'HTTP_MULTIPART_MAX_PARTS',
        'HTTP_MULTIPART_MAX_FILES',
        'HTTP_MULTIPART_MAX_FIELD_BYTES',
        'HTTP_MULTIPART_MAX_PART_HEADER_BYTES',
        'HTTP_MULTIPART_MAX_PART_HEADERS',
      ])
        if (app.env.maybeString(name)?.trim() == '0') name,
    ];
    if (multipartOff.isNotEmpty) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          '${multipartOff.join(', ')}=0 in production',
          'A multipart upload is read without that limit, up to the body '
              'limit. Leave it unset (MultipartLimits defaults) or set the '
              'largest value you accept.',
        ),
      );
    }
    // Measured on Dart 3.13 with the limit off, when the rules that walk
    // or compare whole values still called themselves for every level: a
    // 500 (a stack overflow) from a few thousand nested levels, between
    // about 2 000 and 20 000 in our runs, depending on the rule, on the
    // shape of the value and on what the process ran before (`distinct`
    // over `a.*` at 2 345, a response echoing the input at 3 433,
    // `jsonEncode` of the input at 4 000). `distinct`, `in_array`, `same`,
    // `confirmed` and `different` no longer do; that is said of those
    // five rules only, and other code that reads a whole value may. 1 024
    // keeps a wide margin.
    const deepestSafeJson = 1024;
    final jsonDepth = Request.jsonMaxDepthFromEnv(app.env);
    if (jsonDepth == null || jsonDepth > deepestSafeJson) {
      checks.add(
        DoctorCheck(
          CheckStatus.warning,
          'HTTP_JSON_MAX_DEPTH=${jsonDepth ?? 0} in production',
          'A JSON body nested a few thousand levels deep can overflow the '
              'stack in validation or when echoed (a 500). Leave it unset '
              '(512, as Laravel reads JSON) or keep it at most '
              '$deepestSafeJson.',
        ),
      );
    }
    if (root != null &&
        File(p.join(root, '.env')).existsSync() &&
        !File(p.join(root, '.env.encrypted')).existsSync()) {
      checks.add(
        const DoctorCheck(
          CheckStatus.notice,
          'Secrets are in a plain .env',
          '`dartisan env:encrypt` keeps them in .env.encrypted, decrypted in '
              'memory at boot.',
        ),
      );
    }
    return checks;
  }
}

/// `test [--conformance] [--security] [--coverage] [-- dart test args]` —
/// runs the project's tests with `dart test`.
///
/// `--conformance` and `--security` select the tagged suites
/// (`dart_test.yaml`); `--coverage` writes `coverage/` for
/// `package:coverage` / `format_coverage`.
final class TestCommand extends Command<int> {
  /// The `dartisan test` command.
  TestCommand() {
    argParser
      ..addFlag(
        'conformance',
        negatable: false,
        help: 'Only the Laravel conformance suite (tag "conformance").',
      )
      ..addFlag(
        'security',
        negatable: false,
        help: 'Only the security regression suite (tag "security").',
      )
      ..addFlag(
        'coverage',
        negatable: false,
        help: 'Collect coverage into coverage/.',
      );
  }

  @override
  String get name => 'test';

  @override
  String get description => 'Run the test suite (dart test).';

  @override
  String get invocation => 'dartisan test [options] [-- dart test args]';

  /// The `dart test` arguments for the parsed options.
  static List<String> dartArgs({
    bool conformance = false,
    bool security = false,
    bool coverage = false,
    List<String> rest = const <String>[],
  }) => <String>[
    'test',
    if (conformance) ...['--tags', 'conformance'],
    if (security) ...['--tags', 'security'],
    if (coverage) '--coverage=coverage',
    ...rest,
  ];

  /// The environment of the `dart test` process: [environment] without
  /// [mcpRunCommandVariable] and [mcpBuildLockVariable], as from a
  /// terminal.
  static Map<String, String> testEnvironment(Map<String, String> environment) =>
      {
        for (final MapEntry(:key, :value) in environment.entries)
          if (key.toUpperCase() != mcpRunCommandVariable &&
              key.toUpperCase() != mcpBuildLockVariable)
            key: value,
      };

  @override
  Future<int> run() async {
    final paths = ProjectPaths.locate();
    final r = argResults!;
    final args = dartArgs(
      conformance: r['conformance'] as bool,
      security: r['security'] as bool,
      coverage: r['coverage'] as bool,
      rest: r.rest,
    );
    stdout.writeln('dart ${args.join(' ')}');
    final process = await Process.start(
      dartExecutable(),
      args,
      workingDirectory: paths.root,
      mode: ProcessStartMode.inheritStdio,
      // The project's tests run as from a terminal, also when run_command
      // started this process: its own guard is not theirs.
      environment: testEnvironment(Platform.environment),
      includeParentEnvironment: false,
    );
    return process.exitCode;
  }
}

/// `build [--output] [--with-cli] [--docker]` — native app bundle and
/// optional Dockerfile.
///
/// Uses `dart build cli`, which runs build hooks: SQLite (package:sqlite3)
/// is downloaded as a hash-verified prebuilt and placed next to the
/// executable, so servers need no system SQLite. The result is a bundle
/// (`bin/server` + `lib/`), deployed as one directory. `--target-os` and
/// `--target-arch` go to `dart build cli`, which cross-compiles and fetches
/// the prebuilt for the target (`dart compile exe` is no alternative: it
/// refuses packages with build hooks).
final class BuildCommand extends Command<int> {
  /// The `dartisan build` command; the native build runs `dart build cli`.
  BuildCommand() : this._(null);

  /// A test seam: [build] stands in for the native build. It receives the
  /// arguments `dart` would get (`build cli ...`) and the project root, and
  /// returns the exit code; the rest of the command runs as usual.
  @visibleForTesting
  BuildCommand.withCompiler(
    Future<int> Function(List<String> args, String root) build,
  ) : this._(build);

  BuildCommand._(this._build) {
    argParser
      ..addOption(
        'output',
        abbr: 'o',
        help: 'Bundle directory (default: build/server → build/server/bundle).',
      )
      ..addFlag(
        'with-cli',
        negatable: false,
        help: 'Also build bin/dartisan.dart into the same bundle.',
      )
      ..addFlag(
        'docker',
        negatable: false,
        help: 'Write Dockerfile and .dockerignore.',
      )
      ..addFlag(
        'distroless',
        negatable: false,
        help:
            'With --docker: run on gcr.io/distroless/cc (no shell, no package '
            'manager, non-root) instead of debian:bookworm-slim.',
      )
      ..addFlag('no-compile', negatable: false, help: 'Skip the native build.')
      ..addOption(
        'target-os',
        allowed: buildTargetOses,
        help:
            'Operating system to build for (default: this one). The Dart SDK '
            'cross-compiles to Linux only, e.g. --target-os=linux on Windows.',
      )
      ..addOption(
        'target-arch',
        allowed: buildTargetArchitectures,
        help: 'CPU architecture to build for (default: this one).',
      )
      ..addFlag(
        'sqlite',
        defaultsTo: true,
        help:
            'Bundle the SQLite library. --no-sqlite leaves it out for '
            'PostgreSQL and MySQL applications (smaller bundle); a server '
            'that still uses SQLite then needs it from the OS.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help:
            'Overwrite an existing Dockerfile; build --no-sqlite even when '
            'DB_CONNECTION is sqlite.',
      )
      ..addMultiOption(
        'include',
        valueHelp: 'path',
        help:
            'Copy a file or directory the server reads at run time (public, '
            'database, ...) into the bundle at the same relative path. '
            'Repeatable. Refused: absolute and drive paths, paths outside '
            'the project (also through a symbolic link), bin/ and lib/, '
            '.env files, the build output. Inside a directory .env files, '
            'symbolic links and named pipes are not copied.',
      );
  }

  final Future<int> Function(List<String> args, String root)? _build;

  @override
  String get name => 'build';

  @override
  String get description => 'Build the application as a native bundle.';

  @override
  Future<int> run() async {
    try {
      return await _run();
    } finally {
      await _held?.close();
      _held = null;
    }
  }

  Future<int> _run() async {
    final paths = ProjectPaths.locate();
    final r = argResults!;
    if (r['docker'] as bool) {
      // Each file is written when it is new or with --force: a project's
      // own .dockerignore may keep secrets out of the image.
      final files = <String, String Function()>{
        'Dockerfile': () => dockerfileTemplate(
          sqlite:
              (projectEnvValue(paths.root, 'DB_CONNECTION') ?? 'sqlite') ==
              'sqlite',
          distroless: r['distroless'] as bool,
        ),
        '.dockerignore': () => dockerignoreTemplate,
      };
      final written = <String>[];
      for (final MapEntry(key: name, value: contents) in files.entries) {
        final file = File(p.join(paths.root, name));
        if (file.existsSync() && !(r['force'] as bool)) {
          stdout.writeln('$name exists (use --force to overwrite).');
          continue;
        }
        file.writeAsStringSync(contents());
        written.add(name);
      }
      if (written.isNotEmpty) {
        stdout.writeln(
          'Wrote ${written.join(' and ')}.\n'
          '  docker build -t ${paths.packageName} .\n'
          '  docker run -p 8080:8080 -e APP_KEY=... ${paths.packageName}',
        );
      }
    }
    if (r['no-compile'] as bool) {
      return 0;
    }
    final output = r['output'] as String? ?? p.join('build', 'server');
    final targets = [
      'bin/server.dart',
      if (r['with-cli'] as bool) 'bin/dartisan.dart',
    ];
    final targetOs = r['target-os'] as String?;
    final targetArch = r['target-arch'] as String?;
    final withSqlite = r['sqlite'] as bool;
    final includes = r['include'] as List<String>;
    final includeOutputs = [
      output,
      if (r['with-cli'] as bool) p.join(p.dirname(output), 'dartisan'),
    ];
    // Checked before the build: a wrong path should not cost a compile.
    final includeErrors = bundleIncludeErrors(
      paths.root,
      includes,
      outputs: includeOutputs,
    );
    if (includeErrors.isNotEmpty) {
      includeErrors.forEach(stderr.writeln);
      return 1;
    }
    if (!withSqlite) {
      final connection =
          projectEnvValue(paths.root, 'DB_CONNECTION') ?? 'sqlite';
      if (connection == 'sqlite' && !(r['force'] as bool)) {
        stderr.writeln(
          'DB_CONNECTION is sqlite: without the bundled library the server '
          'would need SQLite from the operating system. Use --force if it '
          'has one (libsqlite3), or build with SQLite.',
        );
        return 1;
      }
    }
    _held = await _lockBuild(paths.root, alone: !withSqlite);
    // Only for the build: `dart run` and `dart test` keep the bundled SQLite
    // (tests often use an in-memory database).
    if (withSqlite) {
      _withoutLeftHooks(hooksPubspec(paths.root));
    }
    final restore = withSqlite ? null : useSystemSqlite(paths.root);
    // A signal would end the process before the `finally` below.
    final signals = [
      if (restore != null)
        for (final signal in [
          ProcessSignal.sigint,
          if (!Platform.isWindows) ProcessSignal.sigterm,
        ])
          signal.watch().listen((signal) async {
            await endBuild(_compiler, restore);
            exit(128 + signal.signalNumber);
          }),
    ];
    try {
      for (final target in targets) {
        final out = target == 'bin/server.dart'
            ? output
            : p.join(p.dirname(output), 'dartisan');
        final args = buildCliArguments(
          target: target,
          output: out,
          targetOs: targetOs,
          targetArch: targetArch,
        );
        stdout.writeln('dart ${args.join(' ')}');
        final code = await (_build ?? _runBuild)(args, paths.root);
        if (code != 0) {
          return code;
        }
      }
    } finally {
      restore?.call();
      for (final signal in signals) {
        await signal.cancel();
      }
    }
    // Before the SQLite removal, which then also covers what this copies.
    if (r['with-cli'] as bool) {
      addCliToBundle(
        cliBundle: p.join(paths.root, p.dirname(output), 'dartisan', 'bundle'),
        bundle: p.join(paths.root, output, 'bundle'),
        executable: bundleExecutableName('dartisan', targetOs),
      );
    }
    if (!withSqlite) {
      removeBundledSqlite(p.join(paths.root, output, 'bundle'));
      stdout.writeln(
        'SQLite left out of the bundle (loaded from the OS if used).',
      );
    }
    final bundle = Directory(p.join(paths.root, output, 'bundle'));
    if (includes.isNotEmpty) {
      // Checked again against the built bundle, then copied.
      final copy = copyBundleIncludes(
        paths.root,
        bundle.path,
        includes,
        outputs: includeOutputs,
      );
      for (final (why, label) in const [
        (
          IncludeSkip.link,
          'symbolic links; include their target, or create them on the '
              'server (storage:link)',
        ),
        (IncludeSkip.special, 'not regular files: pipes, sockets, devices'),
      ]) {
        if (copy.skipped[why] case final entries?) {
          stdout.writeln('Not copied ($label): $entries.');
        }
      }
      if (copy.errors.isNotEmpty) {
        copy.errors.forEach(stderr.writeln);
        return 1;
      }
      stdout.writeln('Included ${includes.join(', ')} (${copy.files} files).');
    }
    final hint = bundleIncludeHint(paths.root, includes);
    if (hint != null) {
      stdout.writeln(hint);
    }
    final size = _directorySize(bundle.path);
    stdout.writeln(
      'Built ${p.join(output, 'bundle')} '
      '(${(size / 1024 / 1024).toStringAsFixed(1)} MB; '
      'run bin/${bundleExecutableName('server', targetOs)}).',
    );
    return 0;
  }

  /// The `dart build` that runs.
  Process? _compiler;

  /// The lock of this build, until it has ended.
  RandomAccessFile? _held;

  /// Waits for the other builds of the project at [root] that this one would
  /// disturb. One that is [alone] writes into the pubspec that they all read
  /// ([useSystemSqlite]). The system gives the lock of a killed build back.
  static Future<RandomAccessFile?> _lockBuild(
    String root, {
    required bool alone,
  }) async {
    final path = p.join(
      hooksPubspec(root).parent.path,
      '.dart_tool',
      'dartisan_build.lock',
    );
    RandomAccessFile? file;
    try {
      Directory(p.dirname(path)).createSync();
      file = await File(path).open(mode: FileMode.append);
      try {
        await file.lock(alone ? FileLock.exclusive : FileLock.shared);
      } on FileSystemException {
        stdout.writeln(
          'Another `dartisan build` of this project runs. Waiting for it to '
          'end.',
        );
        await file.lock(
          alone ? FileLock.blockingExclusive : FileLock.blockingShared,
        );
      }
      return file;
    } on FileSystemException catch (error) {
      // A file system without locks, or the file of another user.
      stderr.writeln(
        'No lock on $path (${error.osError?.message ?? error.message}): run no '
        'other `dartisan build` of this project until this one has ended.',
      );
      await file?.close();
      return null;
    }
  }

  /// Runs `dart` with [args], forwarding its output, and explains a failed
  /// SQLite download ([sqliteDownloadHint]).
  Future<int> _runBuild(List<String> args, String root) async {
    final process = _compiler = await Process.start(
      dartExecutable(),
      args,
      workingDirectory: root,
    );
    final seen = StringBuffer();
    void forward(List<int> data, IOSink sink) {
      sink.add(data);
      if (seen.length < 1 << 20) {
        seen.write(utf8.decode(data, allowMalformed: true));
      }
    }

    final out = process.stdout
        .listen((d) => forward(d, stdout))
        .asFuture<void>();
    final err = process.stderr
        .listen((d) => forward(d, stderr))
        .asFuture<void>();
    final code = await process.exitCode;
    await Future.wait([out, err]);
    if (code != 0) {
      final hint = sqliteDownloadHint(seen.toString());
      if (hint != null) {
        stderr.writeln(hint);
      }
    }
    return code;
  }
}

/// The bytes of the files under [path], walked one directory listing at a
/// time: an included tree may be large. Links are not followed.
int _directorySize(String path) {
  var size = 0;
  final pending = [path];
  while (pending.isNotEmpty) {
    for (final entry in Directory(
      pending.removeLast(),
    ).listSync(followLinks: false)) {
      if (entry is Directory) {
        pending.add(entry.path);
      } else if (entry is File) {
        size += entry.lengthSync();
      }
    }
  }
  return size;
}

/// Operating systems `dartisan build --target-os` accepts.
const List<String> buildTargetOses = ['linux', 'macos', 'windows'];

/// Architectures `dartisan build --target-arch` accepts.
const List<String> buildTargetArchitectures = ['x64', 'arm64'];

/// The `dart` arguments that build [target] into [output] (`<output>/bundle`).
///
/// [targetOs] and [targetArch] (null: the host's) go to `dart build cli`,
/// which cross-compiles to another OS and another architecture and runs the
/// build hooks for that target, so the bundled SQLite matches it.
List<String> buildCliArguments({
  required String target,
  required String output,
  String? targetOs,
  String? targetArch,
}) => [
  'build',
  'cli',
  '-t',
  target,
  '-o',
  output,
  if (targetOs != null) '--target-os=$targetOs',
  if (targetArch != null) '--target-arch=$targetArch',
];

/// The file name of executable [base] in a bundle for [targetOs] (null: the
/// host's): `.exe` only on Windows.
String bundleExecutableName(String base, String? targetOs) =>
    (targetOs ?? Platform.operatingSystem) == 'windows' ? '$base.exe' : base;

/// Advice for a build whose output has package:sqlite3's "Hash of downloaded
/// file" error or its "This failed (attepted to download ...)" error, or
/// null when it has neither.
///
/// package:sqlite3 3.8.0 hashes whatever the download returned without
/// checking the HTTP status, so an error response from GitHub surfaces as a
/// hash mismatch (on CI the same wrong hash appeared for the Linux and the
/// macOS library at once). The "This failed" error, with the URL, is what
/// it prints when the connection itself fails; from 3.9.1 it checks the
/// HTTP status and prints it for an error status too (#534).
String? sqliteDownloadHint(String output) {
  const noSqlite =
      'An application on PostgreSQL or MySQL does not need the library: '
      'build with --no-sqlite --force (SQLite, if used, then comes from the '
      'operating system).';
  final failed = RegExp(r'This failed \(att\w*pted to download (\S+)\)')
      .firstMatch(output);
  if (failed != null) {
    return '\n'
        'The sqlite3 build hook could not download ${failed[1]} (a prebuilt '
        'SQLite library). This is usually a temporary network or GitHub '
        'error: run the build again.\n'
        '$noSqlite';
  }
  final match = RegExp(r'Hash of downloaded file (\S+) is [0-9a-f]+')
      .firstMatch(output);
  if (match == null) {
    return null;
  }
  return '\n'
      'The sqlite3 build hook downloaded ${match[1]} (a prebuilt SQLite '
      'library from github.com/simolus3/sqlite3.dart, package:sqlite3 3.8.0) '
      'and its hash did not match. The hook does not check the HTTP status '
      'of that download, so this is usually a temporary error response, not '
      'a broken library: run the build again.\n'
      '$noSqlite';
}

/// `package:sqlite3`'s build-hook setting that loads SQLite from the OS
/// instead of bundling it.
const String systemSqliteHooks = '''
hooks:
  user_defines:
    sqlite3:
      source: system
''';

/// The pubspec whose `hooks.user_defines` the build reads: the project's,
/// or the workspace root's for a workspace member (`resolution: workspace`).
File hooksPubspec(String root) {
  final own = File(p.join(root, 'pubspec.yaml'));
  final member = RegExp(
    r'^resolution:\s*workspace',
    multiLine: true,
  ).hasMatch(own.readAsStringSync());
  if (!member) {
    return own;
  }
  var dir = Directory(root).absolute.parent;
  while (true) {
    final candidate = File(p.join(dir.path, 'pubspec.yaml'));
    if (candidate.existsSync() &&
        RegExp(
          r'^workspace:',
          multiLine: true,
        ).hasMatch(candidate.readAsStringSync())) {
      return candidate;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      return own;
    }
    dir = parent;
  }
}

/// Ends an interrupted build: [restore] gives the pubspec back when
/// [compiler], which reads it, has ended.
@visibleForTesting
Future<void> endBuild(Process? compiler, void Function() restore) async {
  if (compiler != null) {
    compiler.kill();
    await compiler.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        compiler.kill(ProcessSignal.sigkill);
        return compiler.exitCode;
      },
    );
  }
  restore();
}

/// Whether [hooksPubspec] already has `sqlite3: source: system`.
bool systemSqliteConfigured(String root) =>
    RegExp(r'sqlite3:\s*\n\s+source:\s*system')
        .hasMatch(hooksPubspec(root).readAsStringSync());

/// What a build without SQLite adds to the pubspec; the comment tells it from
/// a section that the project wrote itself.
const String _hooksOfBuild =
    '\n\n# From dartisan build --no-sqlite, only while it runs.\n'
    '$systemSqliteHooks';

/// [_hooksOfBuild] as an editor may have saved it: with the line ends of
/// Windows, or without the last one.
final RegExp _savedHooksOfBuild = RegExp(
  '${RegExp.escape(_hooksOfBuild.trimRight()).replaceAll('\n', r'\r?\n')}'
  r'(?:\r?\n|$)',
);

/// The text of [pubspec], after taking out of the file what a build that was
/// killed left there.
String _withoutLeftHooks(File pubspec) {
  final text = pubspec.readAsStringSync();
  final left = _savedHooksOfBuild.firstMatch(text);
  if (left == null) {
    return text;
  }
  final own = text.replaceRange(
    left.start,
    left.end,
    left[0]!.startsWith('\r') ? '\r\n' : '\n',
  );
  pubspec.writeAsStringSync(own);
  return own;
}

/// Adds [systemSqliteHooks] to [hooksPubspec] and returns a function that
/// restores the file exactly, or only takes them out again when somebody
/// changed the file meanwhile. When the pubspec already has `hooks:`, it must
/// already say `source: system` (it is never merged); otherwise this throws.
void Function() useSystemSqlite(String root) {
  final pubspec = hooksPubspec(root);
  final original = _withoutLeftHooks(pubspec);
  if (RegExp(r'^hooks:', multiLine: true).hasMatch(original)) {
    if (systemSqliteConfigured(root)) {
      return () {};
    }
    throw StateError(
      '${pubspec.path} already has a hooks: section; add '
      '"sqlite3: source: system" under hooks.user_defines yourself.',
    );
  }
  final written = '${original.trimRight()}$_hooksOfBuild';
  pubspec.writeAsStringSync(written);
  return () {
    if (pubspec.readAsStringSync() == written) {
      pubspec.writeAsStringSync(original);
    } else {
      _withoutLeftHooks(pubspec);
    }
  };
}

/// Puts dartisan, built by `dart build cli` into [cliBundle], into the
/// server's [bundle], so both executables share one `bin/` and one `lib/`.
///
/// `dart build cli` on a Linux host writes each program as a launcher,
/// `bin/<name>` (the same file for every program), and its compiled
/// program, `lib/libdartaot<name>.so`: the launcher alone runs nothing. On
/// macOS and Windows `bin/<name>` is the whole program and `lib/` holds
/// only native assets. So [executable] is copied into `bin/` and every file
/// of [cliBundle]'s `lib/` that [bundle] lacks into `lib/`; a file the
/// server's bundle already has, such as the SQLite library both builds
/// bundle, stays the server's.
void addCliToBundle({
  required String cliBundle,
  required String bundle,
  required String executable,
}) {
  File(p.join(cliBundle, 'bin', executable))
      .copySync(p.join(bundle, 'bin', executable));
  final lib = Directory(p.join(cliBundle, 'lib'));
  if (!lib.existsSync()) {
    return;
  }
  for (final file in lib.listSync(recursive: true).whereType<File>()) {
    final target = File(
      p.join(bundle, 'lib', p.relative(file.path, from: lib.path)),
    );
    if (!target.existsSync()) {
      target.parent.createSync(recursive: true);
      file.copySync(target.path);
    }
  }
}

/// Removes SQLite libraries left in [bundle] by an earlier build.
void removeBundledSqlite(String bundle) {
  final lib = Directory(p.join(bundle, 'lib'));
  if (!lib.existsSync()) {
    return;
  }
  for (final file in lib.listSync().whereType<File>()) {
    if (p.basename(file.path).contains('sqlite3')) {
      file.deleteSync();
    }
  }
}

/// The queues the worker embedded in `serve` consumes: those of the
/// workers of `SERVER_EMBED_QUEUE_WORKERS` when it names any (#493), else
/// `SERVER_EMBED_QUEUES` (comma separated), else the default queue, as
/// `embedded_workers.dart` reads them; empty without `SERVER_EMBED_QUEUE`,
/// and when `serve` refuses its settings (it does not start, so nothing is
/// embedded; doctor reports the refusal itself).
@visibleForTesting
List<String> embeddedQueueNames(Env env, QueueConfig queue) =>
    (_serveOptionsOf(env).$1?.embedQueue ?? false)
    ? _embedQueueList(env, queue)
    : const [];

/// The queues of the workers of `SERVER_EMBED_QUEUE_WORKERS`, else
/// `SERVER_EMBED_QUEUES`, else the default queue, whether or not the queue
/// worker is embedded: what `serve --embed-queue` would take.
List<String> _embedQueueList(Env env, QueueConfig queue) {
  final groups = _serveOptionsOf(env).$1?.embedQueueWorkers ?? const [];
  if (groups.isNotEmpty) {
    return {for (final group in groups) ...group.queues}.toList();
  }
  return [
    for (final name
        in (env.maybeString('SERVER_EMBED_QUEUES') ?? queue.defaultQueue).split(
          ',',
        ))
      if (name.trim().isNotEmpty) name.trim(),
  ];
}

/// [duration] for a title: `90 seconds`, `1 minute`, `5 minutes`.
String _spanOf(Duration duration) {
  final seconds = duration.inSeconds;
  if (seconds % 60 != 0 || seconds == 0) {
    return seconds == 1 ? '1 second' : '$seconds seconds';
  }
  final minutes = duration.inMinutes;
  return minutes == 1 ? '1 minute' : '$minutes minutes';
}

/// Notices about jobs of the database queue that nobody takes (#453): per
/// queue, the jobs available for longer than [waiting] and not reserved,
/// with the likely cause.
///
/// A job dispatched to a queue no worker listens on is stored and then
/// never runs, and nothing else says so. The embedded worker listens on the
/// default queue only unless `SERVER_EMBED_QUEUES` lists more, which is the
/// usual cause; a separate `queue:work --queue=...` that keeps up leaves no
/// such jobs, so it gives no notice. They are notices, not warnings:
/// `doctor --production` must not fail on a backlog, since the deploy or
/// restart it gates is what drains it.
///
/// Empty for other drivers. With [reachable] false (doctor could not reach
/// the database) or a jobs table that cannot be read, one notice says the
/// check was skipped.
@visibleForTesting
Future<List<DoctorCheck>> waitingJobsChecks(
  Application app, {
  Duration waiting = const Duration(minutes: 5),
  bool reachable = true,
}) async {
  final queue = app.config.section<QueueConfig>();
  if (queue.defaultConnection != 'database') {
    return const [];
  }
  DoctorCheck skipped(String why) =>
      DoctorCheck(CheckStatus.notice, 'Waiting jobs (check skipped)', why);
  if (!reachable) {
    return [skipped('The database is unreachable.')];
  }
  final cutoff = Clock.now().millisecondsSinceEpoch ~/ 1000 - waiting.inSeconds;
  // Only `queue` is indexed, so this reads the whole table: nothing for an
  // ordinary backlog, seconds for one of millions of rows.
  QueryBuilder waitingOn() => DB
      .table(queue.table)
      .whereNull('reserved_at')
      .where('available_at', '<=', cutoff);
  final List<Map<String, Object?>> rows;
  try {
    rows = await waitingOn()
        .select(['queue'])
        .selectRaw('COUNT(*) AS waiting')
        .groupBy(['queue'])
        .orderBy('queue')
        .get();
  } catch (error) {
    return [
      skipped(
        'The table [${queue.table}] could not be read: '
        '${'$error'.split('\n').first}',
      ),
    ];
  }
  final manager = app.container.make<QueueManager>();
  bool Function(String)? known;
  try {
    known = app.container.make<JobRegistry>().has;
  } catch (_) {
    // No registry: only the shape of a payload decides.
  }
  // Per queue, the oldest waiting jobs (at most [_payloadSample]) by whose
  // payloads they are: this application's, another runtime's (Laravel),
  // which only its own workers take, or ones that cannot be decoded, which
  // no worker runs. And whether `queue:pause` paused the queue.
  final waitingRows = <_WaitingQueue>[];
  for (final row in rows) {
    if (row case {'queue': final String name, 'waiting': final Object count}) {
      var (checked, ours, foreign, broken) = (0, 0, 0, 0);
      try {
        final sample = await waitingOn()
            .select(['payload'])
            .where('queue', name)
            .orderBy('available_at')
            .orderBy('id')
            .limit(_payloadSample)
            .get();
        for (final job in sample) {
          checked++;
          final payload = job['payload'];
          Object? decoded;
          if (payload is String) {
            try {
              decoded = jsonDecode(payload);
            } on FormatException {
              // Counted below as not decoded.
            }
          }
          if (decoded is! Map<String, Object?>) {
            broken++;
          } else if (DatabaseQueue.isForeignPayload(
            payload as String,
            isKnownJob: known,
          )) {
            foreign++;
          } else {
            ours++;
          }
        }
      } catch (_) {
        // The payloads cannot be read: the queue is taken as this
        // application's (checked stays 0).
      }
      var paused = false;
      try {
        paused = await manager.isPaused(name);
      } catch (_) {
        // The signal store cannot be read: workers then work the queue.
      }
      waitingRows.add((
        name: name,
        count: count,
        checked: checked,
        ours: ours > 0 || checked == 0,
        foreign: foreign,
        broken: broken,
        paused: paused,
      ));
    }
  }
  final serve = _serveOptionsOf(app.env).$1;
  final embedOn = serve?.embedQueue ?? false;
  final listed = _embedQueueList(app.env, queue);
  final embedded = embedOn ? listed : const <String>[];
  // One SERVER_EMBED_QUEUES value for every queue it misses, so a single
  // change settles them all.
  final unlisted = [
    for (final row in waitingRows)
      if (row.ours && !row.paused && !listed.contains(row.name)) row.name,
  ];
  final groups = serve?.embedQueueWorkers ?? const <EmbeddedQueueWorkers>[];
  // With SERVER_EMBED_QUEUE_WORKERS, a worker of its own for the queues it
  // misses.
  final suggested = groups.isEmpty
      ? '`SERVER_EMBED_QUEUES=${[...listed, ...unlisted].join(',')}`'
      : '`${EmbeddedQueueWorkers.variable}='
            '${[...groups, unlisted.join(',')].join(';')}`';
  // Workers registered with `withEmbeddedWorker` (Horizon among them) take
  // the queues of their own configuration, which doctor does not read.
  final others = serve?.embedWorkers ?? const <String>[];
  return [
    for (final (:name, :count, :checked, :ours, :foreign, :broken, :paused)
        in waitingRows)
      DoctorCheck(
        CheckStatus.notice,
        '$count job(s) on queue [$name] waiting over ${_spanOf(waiting)}',
        [
          if (!ours && foreign > 0)
            'They were pushed by another runtime (Laravel?), whose own '
                'workers take them: those workers are behind or not running.'
          else if (!ours)
            'Their payloads cannot be decoded ($broken of $checked checked), '
                'so no worker runs them: remove them, or fix the payload.'
          else if (paused)
            // queue:continue reads up to the first colon as the connection.
            'Queue [$name] is paused: workers skip it until '
                '`dartisan queue:continue '
                '${name.contains(':') ? '${queue.defaultConnection}:' : ''}'
                '$name`.'
          else if (embedded.contains(name))
            'The embedded worker consumes [$name] but is behind or not '
                'running: check the server log, or add a '
                '`dartisan queue:work --queue=$name` process.'
          else if (embedOn)
            '${groups.isEmpty ? 'The embedded worker consumes' : 'The embedded workers consume'} '
                '${embedded.isEmpty ? 'no queue' : '${embedded.join(',')} only'}'
                ': set $suggested, or run `dartisan queue:work --queue=$name`.'
          else
            'Doctor sees no worker for [$name] (it cannot see '
                '`serve --embed-queue` or a separate `queue:work`). If none '
                'runs, start `dartisan queue:work --queue=$name`, or `serve` '
                'with SERVER_EMBED_QUEUE=true'
                '${listed.contains(name) ? '' : ' and $suggested'}.',
          if (others.isNotEmpty && ours && !paused && !embedded.contains(name))
            'SERVER_EMBED_WORKERS=${others.join(',')} runs beside serve as '
                'well: if one of them should take [$name], check that its '
                'queues list it.',
          // Beside this application's jobs: the others the sample found.
          if (ours && foreign > 0)
            'Of the $checked oldest checked, $foreign '
                '${foreign == 1 ? 'was' : 'were'} pushed by another runtime '
                '(Laravel?), whose own workers take '
                '${foreign == 1 ? 'it' : 'them'}.',
          if (broken > 0 && (ours || foreign > 0))
            'Of the $checked oldest checked, $broken cannot be decoded, so no '
                'worker runs ${broken == 1 ? 'it' : 'them'}.',
        ].join(' '),
      ),
  ];
}

/// How many of the oldest waiting jobs of a queue `waitingJobsChecks`
/// reads the payload of.
const int _payloadSample = 50;

/// A queue with jobs waiting, as `waitingJobsChecks` reports it: of the
/// [checked] oldest, [foreign] were pushed by another runtime and [broken]
/// cannot be decoded; [ours] when one is this application's or none could
/// be read.
typedef _WaitingQueue = ({
  String name,
  Object count,
  int checked,
  bool ours,
  int foreign,
  int broken,
  bool paused,
});

/// [directory], normalized, when it is a `dartisan build` bundle; otherwise
/// `null`.
///
/// A bundle has the compiled server (`bin/server` or `bin/server.exe`, a
/// file that is not empty) and not its source; a project has
/// `bin/server.dart`, also when a compiled server lies beside it. A
/// `pubspec.yaml` decides nothing: a deploy may copy one into a bundle.
String? buildBundleRoot(String directory) {
  if (File(p.join(directory, 'bin', 'server.dart')).existsSync()) {
    return null;
  }
  final compiled = ['server', 'server.exe'].any((name) {
    final file = File(p.join(directory, 'bin', name));
    return file.existsSync() && file.lengthSync() > 0;
  });
  return compiled ? p.normalize(p.absolute(directory)) : null;
}

/// [key] from the process environment, else from the project's `.env`.
String? projectEnvValue(String root, String key) {
  final fromProcess = Platform.environment[key];
  if (fromProcess != null && fromProcess.isNotEmpty) {
    return fromProcess;
  }
  final env = File(p.join(root, '.env'));
  if (!env.existsSync()) {
    return null;
  }
  for (final line in env.readAsLinesSync()) {
    final match = RegExp(
      '^\\s*${RegExp.escape(key)}\\s*=\\s*["\']?([^"\'#\\s]*)',
    ).firstMatch(line);
    if (match != null) {
      return match[1];
    }
  }
  return null;
}

/// The `dart` executable to spawn (works under `dart run` and AOT).
String dartExecutable() {
  final current = Platform.resolvedExecutable;
  final base = p.basenameWithoutExtension(current).toLowerCase();
  return base == 'dart' || base == 'dartvm' ? current : 'dart';
}

/// Multi-stage image: Dart SDK builder → slim runtime. SQLite ships inside
/// the bundle (build hooks), so the runtime needs no libsqlite3 package.
/// The generated `Dockerfile`. Without [sqlite] (an application on
/// PostgreSQL or MySQL) the image leaves the SQLite library out, as
/// `dartisan build --no-sqlite` does. With [distroless] the runtime is
/// `gcr.io/distroless/cc-debian12:nonroot`: glibc and CA certificates, no
/// shell or package manager, the `nonroot` user.
String dockerfileTemplate({bool sqlite = true, bool distroless = false}) {
  final dockerfile = distroless ? _distrolessDockerfile : _dockerfile;
  if (sqlite) {
    return dockerfile;
  }
  return dockerfile
      .replaceFirst(
        'RUN dart pub get --offline \\\n',
        '# No SQLite library in the bundle (the database is not SQLite).\n'
            "RUN grep -q '^hooks:' pubspec.yaml || printf "
            r"'\nhooks:\n  user_defines:\n    sqlite3:\n      source: system\n' "
            '>> pubspec.yaml \\\n'
            ' && dart pub get --offline \\\n',
      )
      .replaceFirst(
        '# bin/server and bin/dartisan share the bundled lib/ (SQLite); each loads\n',
        '# bin/server and bin/dartisan (no SQLite in lib/); each loads\n',
      );
}

const String _dockerfile = r'''
# syntax=docker/dockerfile:1
FROM dart:stable AS build
WORKDIR /app
COPY pubspec.* ./
RUN dart pub get
COPY . .
RUN dart pub get --offline \
 && dart build cli -t bin/server.dart -o build/server \
 && dart build cli -t bin/dartisan.dart -o build/dartisan

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --home /app daravel
WORKDIR /app
# bin/server and bin/dartisan share the bundled lib/ (SQLite); each loads
# its own compiled program from lib/libdartaot<name>.so.
COPY --from=build /app/build/server/bundle/ ./
COPY --from=build /app/build/dartisan/bundle/bin/dartisan ./bin/dartisan
COPY --from=build /app/build/dartisan/bundle/lib/libdartaotdartisan.so ./lib/
RUN mkdir -p storage/logs storage/app database && chown -R daravel /app
USER daravel
# PORT (not APP_PORT) so Cloud Run, Railway, Render and Fly.io can inject theirs.
ENV APP_ENV=production APP_DEBUG=false APP_HOST=0.0.0.0 PORT=8080 \
    LOG_STACK=json
EXPOSE 8080
# Health: GET /up (liveness) and /up/ready (readiness).
CMD ["/app/bin/server"]
''';

/// [_dockerfile] on a distroless runtime. It has no shell, so the build
/// stage prepares the writable directories and the copy gives them to
/// `nonroot` (65532).
const String _distrolessDockerfile = r'''
# syntax=docker/dockerfile:1
FROM dart:stable AS build
WORKDIR /app
COPY pubspec.* ./
RUN dart pub get
COPY . .
RUN dart pub get --offline \
 && dart build cli -t bin/server.dart -o build/server \
 && dart build cli -t bin/dartisan.dart -o build/dartisan \
 && mkdir -p /runtime/storage/logs /runtime/storage/app /runtime/database

FROM gcr.io/distroless/cc-debian12:nonroot
WORKDIR /app
# bin/server and bin/dartisan share the bundled lib/ (SQLite); each loads
# its own compiled program from lib/libdartaot<name>.so.
COPY --from=build --chown=65532:65532 /app/build/server/bundle/ ./
COPY --from=build --chown=65532:65532 /app/build/dartisan/bundle/bin/dartisan ./bin/dartisan
COPY --from=build --chown=65532:65532 /app/build/dartisan/bundle/lib/libdartaotdartisan.so ./lib/
COPY --from=build --chown=65532:65532 /runtime/ ./
USER nonroot
# PORT (not APP_PORT) so Cloud Run, Railway, Render and Fly.io can inject theirs.
ENV APP_ENV=production APP_DEBUG=false APP_HOST=0.0.0.0 PORT=8080 \
    LOG_STACK=json
EXPOSE 8080
# Health: GET /up (liveness) and /up/ready (readiness). No shell here:
# commands run as `docker exec <container> /app/bin/dartisan migrate`.
CMD ["/app/bin/server"]
''';

/// The `.dockerignore` written by `build --docker`.
const String dockerignoreTemplate = '''
.dart_tool/
build/
.env
.env.*
!.env.example
# Encrypted environments are safe to ship; the key comes from the runtime.
!.env.encrypted
!.env.*.encrypted
*.sqlite*
storage/logs/
.git/
''';

/// `openapi:generate [--output=openapi.json]`
final class OpenApiGenerateCommand extends DaravelCommand {
  /// The `dartisan openapi:generate` command.
  OpenApiGenerateCommand(super.createApp) {
    argParser
      ..addOption('output', defaultsTo: 'openapi.json', help: 'Output file.')
      ..addOption('api-version', defaultsTo: '1.0.0', help: 'info.version');
  }

  @override
  String get name => 'openapi:generate';

  @override
  String get description => 'Generate an OpenAPI 3.1 document from the routes.';

  @override
  Future<int> run() => withApp((app) async {
    final document = buildOpenApi(
      app.router.routes,
      title: app.config.section<AppConfig>().name,
      version: argResults!['api-version'] as String,
      serverUrl: app.config.section<AppConfig>().url,
    );
    final output = argResults!['output'] as String;
    final file = File(
      p.isAbsolute(output) ? output : p.join(app.basePath, output),
    );
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(document),
    );
    stdout.writeln(
      'Wrote ${p.relative(file.path, from: app.basePath)} '
      '(${(document['paths']! as Map).length} path(s)).',
    );
    return 0;
  });
}

/// `model:sync [Model...] [--dry-run] [--typed-ids]` — rewrites the
/// accessor region of models from the database schema (BLUEPRINT_V2 §8.3)
/// and fills an empty statics region with the query shortcuts `make:model`
/// writes. `--typed-ids` (opt-in, ADR-032) opts the synced models in to a
/// typed id; the opt-in stays in each model's `<dartisan:ids>` region, so
/// later runs keep it without the flag (#330). A foreign key to a model
/// with a typed id gets that type ([foreignIdTypes]).
///
/// It does not compile the application (#329): the models are read from
/// their sources, and the schema through a program in `.dart_tool` that
/// imports only the framework, the CLI and the database drivers
/// ([spawnModelSync]). `--boot` reads through the application instead.
final class ModelSyncCommand extends DaravelCommand {
  /// The `dartisan model:sync` command.
  ModelSyncCommand(super.createApp) {
    argParser
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'Print the accessors without writing.',
      )
      ..addFlag(
        'boot',
        negatable: false,
        help:
            "Read the schema through the application (it must compile), "
            'for a connection the application configures in code.',
      )
      ..addFlag(
        'reset-regions',
        negatable: false,
        help:
            'Empty the generated accessors and relation-path regions (not '
            'statics), so an application they broke compiles again.',
      )
      ..addFlag(inEntryFlag.substring(2), negatable: false, hide: true)
      ..addFlag(
        'check',
        negatable: false,
        help:
            'Write nothing; exit 1 when a model is out of date with the '
            'schema or its table does not exist (for CI).',
      )
      ..addFlag(
        'typed-ids',
        negatable: false,
        help:
            'Opt the synced models (all, or the ones named) in to a typed '
            'id: an extension type UserId in a // <dartisan:ids> region, '
            'for the primary key getter, find and findOrFail, and for '
            'foreign keys to it. Later runs keep it without the flag; '
            'delete the region to opt out.',
      );
  }

  /// The `model.id` template: the project's `stubs/model.id.stub` when it
  /// exists, otherwise the built-in one.
  static String _idStub(ProjectPaths paths) {
    final custom = File(p.join(paths.stubs, 'model.id.stub'));
    return custom.existsSync()
        ? custom.readAsStringSync()
        : builtInStubs['model.id']!;
  }

  /// Whether the model in [source] names a connection other than the
  /// default one of [db]. Only what its `ModelDefinition(...)` is given
  /// counts: a column or another query's argument can be called
  /// `connection` too. A value that is not a plain string counts as another.
  static bool _ownConnection(String source, DatabaseManager db) {
    final found = _DefinitionConnection();
    parseString(content: source, throwIfDiagnostics: false).unit.accept(found);
    final argument = found.argument;
    return argument != null &&
        switch (argument.argumentExpression) {
          SimpleStringLiteral(:final value) =>
            value != db.config.defaultConnection,
          _ => true,
        };
  }

  @override
  String get name => 'model:sync';

  /// Passed by the program [spawnModelSync] runs: sync here, in the
  /// application it built from the environment and the drivers.
  static const String inEntryFlag = '--in-entry';

  @override
  String get description => '''
Sync model accessors with the database schema.

The models are read from their sources and the tables through a database
connection from the environment (.env, DB_*), without compiling the
application: output that no longer compiles is repaired by syncing
again. --boot reads through the application instead (it must compile), for
a connection configured in code; --reset-regions empties the generated
regions.''';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args['reset-regions'] as bool) {
      final paths = ProjectPaths.locate();
      final dryRun = args['dry-run'] as bool;
      final files = paths.modelFiles();
      final only = {
        for (final name in args.rest) Naming.snake(Naming.baseName(name)),
      };
      final missing = only.difference({
        for (final file in files) p.basenameWithoutExtension(file.path),
      });
      final emptied = [
        for (final name in only.isEmpty ? const <String?>{null} : only)
          ...resetModelRegions(
            Directory(paths.models),
            only: name,
            dryRun: dryRun,
            files: files,
          ),
      ];
      for (final line in emptied) {
        stdout.writeln('${dryRun ? 'Would empty' : 'Emptied'} $line.');
      }
      if (emptied.isEmpty) {
        stdout.writeln('No generated region to empty.');
      } else if (!dryRun) {
        stdout.writeln('Run dartisan model:sync to write them again.');
      }
      for (final name in missing) {
        stdout.writeln('Model [$name] not found.');
      }
      return missing.isEmpty ? 0 : 1;
    }
    final inEntry = args[inEntryFlag.substring(2)] as bool;
    if (!inEntry && !(args['boot'] as bool)) {
      return spawnModelSync(ProjectPaths.locate().root, [
        for (final a in args.arguments)
          if (a != '--boot') a,
      ]);
    }
    return _syncInApp(inEntry: inEntry);
  }

  Future<int> _syncInApp({required bool inEntry}) => withApp((app) async {
    if (!inEntry) {
      return _sync(app);
    }
    try {
      return await _sync(app);
    } on Object catch (error) {
      stderr
        ..writeln(
          'model:sync: the schema could not be read without the '
          'application: $error',
        )
        ..writeln(
          'model:sync: a connection or driver the application sets up in '
          'code is not seen here; run dartisan model:sync --boot.',
        );
      return 1;
    }
  });

  Future<int> _sync(Application app) async {
    final paths = ProjectPaths.locate(app.basePath);
    // `model:sync Attempt AttemptItem`: these models only.
    final only = {
      for (final name in argResults!.rest) Naming.snake(Naming.baseName(name)),
    };
    // Every models folder under lib/app: lib/app/models, its subfolders,
    // a module's lib/app/billing/models (#480).
    final modelFiles = paths.modelFiles();
    if (modelFiles.isEmpty) {
      stdout.writeln('No models found in the models folders under lib/app.');
      return 0;
    }
    // One class in two model files (two modules with an Invoice): the
    // registry and the barrel do not compile, and a foreign key typed by
    // that model would not say which (#480).
    final duplicates = duplicateModelClasses(modelFiles);
    if (duplicates.isNotEmpty) {
      for (final MapEntry(key: className, value: files) in duplicates.entries) {
        stderr.writeln(
          'The model $className is declared by ${files.length} files: '
          '${files.map((f) => p.relative(f.path, from: paths.root).replaceAll(r'\', '/')).join(', ')}. '
          'The model registry and the models barrel import both, so the '
          'project does not compile: rename one of them.',
        );
      }
      return 1;
    }
    // A model file as a path from lib/app/models (`user.dart`,
    // `../billing/models/invoice.dart`): how model files import each other.
    String fromModels(File file) =>
        p.relative(file.path, from: paths.models).replaceAll(r'\', '/');
    final dryRun = argResults!['dry-run'] as bool;
    final check = argResults!['check'] as bool;
    final typedIds = argResults!['typed-ids'] as bool;
    final formatter = RegionFormatter.forProject(paths.root);
    final dialect = App.make<DatabaseManager>().dialectOf();
    // First every model, selected or not: a foreign key is typed by the
    // model it references, which this run may not sync.
    final models =
        <
          ({
            File file,
            String source,
            ModelSource model,
            List<ColumnInfo>? columns,
            bool typed,
          })
        >[];
    for (final file in modelFiles) {
      final source = file.readAsStringSync();
      final model = ModelSource.parse(source);
      if (model == null) {
        continue;
      }
      final selected =
          only.isEmpty || only.contains(p.basenameWithoutExtension(file.path));
      final exists =
          await Schema.hasTable(model.table) ||
          await Schema.hasView(model.table);
      models.add((
        file: file,
        source: source,
        model: model,
        columns: exists ? await Schema.getColumns(model.table) : null,
        // The opt-in lives in the source; the flag adds the models this
        // run syncs.
        typed: hasTypedIds(source) || (typedIds && selected),
      ));
    }
    final byTable = <String, List<TypedModel>>{};
    for (final (:file, source: _, :model, :columns, :typed) in models) {
      final representation = typed && columns != null
          ? typedIdRepresentation(
              model,
              columns,
              dialect: dialect,
            ).representation
          : null;
      (byTable[model.table] ??= []).add((
        className: model.className,
        table: model.table,
        primaryKey: model.primaryKey,
        idType: representation == null ? null : idTypeName(model.className),
        file: fromModels(file),
      ));
    }
    // Foreign keys are typed, and their notes printed, only in a project
    // that uses typed ids.
    final anyTyped = byTable.values.any((l) => l.any((m) => m.idType != null));
    final barrelFile = File(paths.modelsBarrel);
    final barrel = barrelFile.existsSync()
        ? barrelFile.readAsStringSync()
        : null;
    var noForeignKeys = false;
    var unmodelled = 0;
    var synced = 0;
    var withPaths = 0;
    var stale = 0;
    var withoutTable = 0;
    for (final (:file, :source, :model, :columns, :typed) in models) {
      if (only.isNotEmpty &&
          !only.contains(p.basenameWithoutExtension(file.path))) {
        continue;
      }
      if (columns == null) {
        // The schema read is the default connection's, so the table of a
        // model with a connection of its own is no failure; neither is a
        // model without the region, which is never written.
        if (_ownConnection(source, App.make<DatabaseManager>())) {
          stdout.writeln(
            '${model.className}: table [${model.table}] is not on the default '
            'connection, the only one model:sync reads; skipped.',
          );
          continue;
        }
        stdout.writeln(
          '${model.className}: table [${model.table}] does not exist; run migrate first.',
        );
        if (source.contains('// <dartisan:accessors>')) {
          withoutTable++;
        }
        continue;
      }
      var foreign = (
        types: const <String, String>{},
        files: const <String, String>{},
        notes: const <String>[],
        unmodelled: 0,
      );
      if (anyTyped) {
        try {
          foreign = foreignIdTypes(
            model,
            fromModels(file),
            await Schema.getForeignKeys(model.table),
            byTable,
          );
        } on UnsupportedError {
          noForeignKeys = true;
        }
      }
      unmodelled += foreign.unmodelled;
      final sync = syncModelSource(
        source,
        model,
        columns,
        dialect: dialect,
        idStub: typed ? _idStub(paths) : null,
        formatter: formatter,
        foreignIds: foreign.types,
      );
      final plan = sync.plan;
      for (final warning in [...sync.warnings, ...foreign.notes]) {
        stdout.writeln('${model.className}: $warning');
      }
      var updated = sync.source;
      if (updated != null && foreign.files.isNotEmpty) {
        final imported = addModelImports(
          updated,
          foreign.files,
          barrel: barrel,
          from: fromModels(file),
        );
        updated = imported.source;
        for (final added in imported.added) {
          stdout.writeln(
            "${model.className}: ${dryRun || check ? 'would add' : 'added'} "
            "import '$added' to ${p.basename(file.path)}.",
          );
        }
      }
      if (updated == null) {
        stdout.writeln(
          '${model.className}: no // <dartisan:accessors> region; skipped.',
        );
        continue;
      }
      if (dryRun) {
        stdout.writeln('--- ${model.className}\n${plan.lines.join('\n')}');
      } else if (check && updated != source) {
        stale++;
        stdout.writeln(
          '${model.className}: out of date; run dartisan model:sync.',
        );
      } else if (updated != source) {
        file.writeAsStringSync(updated);
        stdout.writeln(
          '${model.className}: ${plan.lines.length} accessor line(s) written.',
        );
      } else {
        stdout.writeln('${model.className}: up to date.');
      }
      if (hasRelationPath(updated, model.className)) {
        withPaths++;
      }
      synced++;
    }
    if (noForeignKeys) {
      stdout.writeln(
        'The database driver does not report foreign keys: foreign keys '
        'are left untyped.',
      );
    }
    if (unmodelled > 0) {
      stdout.writeln(
        '$unmodelled foreign key(s) reference a table without a model in '
        'the models folders: left untyped.',
      );
    }
    if (withPaths > 0 && !File(paths.modelsBarrel).existsSync()) {
      stdout.writeln(
        'Tip: a lib/app/models/models.dart exporting every model lets one '
        'import bring every relation path (User.rels.posts.comments); new '
        'projects have it and make:model keeps it.',
      );
    }
    final found = {
      for (final m in models) p.basenameWithoutExtension(m.file.path),
    };
    final missing = only.difference(found);
    for (final name in missing) {
      stdout.writeln('Model [$name] not found.');
    }
    if (synced == 0 && only.isEmpty) {
      stdout.writeln('No models synced.');
    }
    return stale == 0 &&
            withoutTable == 0 &&
            missing.isEmpty &&
            (synced > 0 || only.isEmpty)
        ? 0
        : 1;
  }
}

/// Finds the `connection:` argument of `ModelDefinition<X>(...)`.
final class _DefinitionConnection extends RecursiveAstVisitor<void> {
  NamedArgument? argument;

  @override
  void visitArgumentList(ArgumentList node) {
    if (node.parent?.beginToken.lexeme == 'ModelDefinition') {
      argument ??= node.arguments
          .whereType<NamedArgument>()
          .where((a) => a.name.lexeme == 'connection')
          .firstOrNull;
    }
    super.visitArgumentList(node);
  }
}

/// One `dartisan lint` finding as `dart analyze` prints one:
/// `  info - lib/app/x.dart:14:18 - <message> - <rule>`. Daravel rules have
/// no severity of their own, so every finding is an `info` (a lint, in
/// `dart analyze` terms); the command still fails on any of them.
String formatLintIssue(LintIssue issue) =>
    '  info - ${issue.path.replaceAll(r'\', '/')}:${issue.line}:${issue.column}'
    ' - ${issue.message} - ${issue.rule}';

/// `lint [--json] [--enable=a,b] [--disable=c]` — runs `daravel_lints` over
/// the project: the default rules and the registry check, with the
/// `diagnostics:` of the project's `analysis_options.yaml` ([lintConfig]),
/// then `--enable`/`--disable` for this run.
final class LintCommand extends Command<int> {
  /// The `dartisan lint` command; [analyzer] replaces the `dart` that
  /// `--fix` analyzes with (tests).
  LintCommand({this.analyzer}) {
    argParser
      ..addFlag('json', negatable: false, help: 'Output JSON.')
      ..addMultiOption(
        'enable',
        help:
            'Also run these rules for this run (opt-in rules are enabled '
            'for good under diagnostics: in analysis_options.yaml).',
        valueHelp: 'rule',
      )
      ..addMultiOption(
        'disable',
        help: 'Skip these rules for this run.',
        valueHelp: 'rule',
      )
      ..addFlag(
        'fix',
        negatable: false,
        help:
            'Apply the fixes the rules offer (the editor quick fixes), '
            'format the files changed, and undo a file the fix broke.',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'With --fix: print the changes, write nothing.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help:
            'With --fix: also change files with uncommitted changes, or '
            'outside a git work tree (git checkout cannot undo that).',
      );
  }

  /// The `dart` executable `--fix` formats and analyzes with; the SDK's
  /// by default.
  final String? analyzer;

  @override
  String get name => 'lint';

  @override
  String get description =>
      'Check the project with the Daravel lint rules and registries.';

  @override
  Future<int> run() async {
    final root = ProjectPaths.locate().root;
    final LintConfig config;
    try {
      config = lintConfig(root).withOverrides(
        enable: argResults!['enable'] as List<String>,
        disable: argResults!['disable'] as List<String>,
      );
    } on FormatException catch (error) {
      stderr.writeln(error.message);
      return 64;
    } on ArgumentError catch (error) {
      stderr.writeln('${error.message}');
      return 64;
    }
    for (final warning in config.warnings) {
      stderr.writeln('Warning: $warning');
    }
    final rules = config.rulesIn(
      root,
      warn: (warning) => stderr.writeln('Warning: $warning'),
    );
    if (argResults!['fix'] as bool) {
      final refused = await _fix(root, rules);
      if (refused != null) {
        return refused;
      }
    } else if (argResults!['dry-run'] as bool || argResults!['force'] as bool) {
      stderr.writeln('--dry-run and --force go with --fix.');
      return 64;
    }
    final issues = lintProject(
      root,
      rules: rules,
      registries: config.registries,
    );
    final optIn = [
      for (final rule in rules)
        if (optionalRules.any((o) => o.name == rule.name) ||
            projectRuleNames.contains(rule.name))
          rule.name,
    ];
    final off = [
      for (final rule in defaultRules)
        if (config.disabled.contains(rule.name)) rule.name,
      if (!config.registries) registryRuleName,
    ];
    final checked = [
      if (optIn.isNotEmpty) 'opt-in rules on: ${optIn.join(', ')}',
      if (off.isNotEmpty) 'rules off: ${off.join(', ')}',
    ];
    final scope = checked.isEmpty ? '' : ' (${checked.join('; ')})';
    if (argResults!['json'] as bool) {
      stdout.writeln(
        jsonEncode([
          for (final i in issues)
            {
              'rule': i.rule,
              'message': i.message,
              'path': i.path,
              'line': i.line,
              'column': i.column,
            },
        ]),
      );
    } else {
      for (final issue in issues) {
        stdout.writeln(formatLintIssue(issue));
      }
      if (issues.isNotEmpty) {
        stdout.writeln();
      }
      stdout.writeln(
        issues.isEmpty
            ? 'No issues found$scope.'
            : '${issues.length} issue${issues.length == 1 ? '' : 's'} '
                  'found$scope.',
      );
    }
    // Any finding fails the command, as `dart analyze --fatal-infos` does,
    // so CI can run `dartisan lint` as a gate.
    return issues.isEmpty ? 0 : 1;
  }

  /// `--fix`: applies the fixes, or with `--dry-run` prints them. Returns
  /// an exit code when it refuses to write, otherwise `null` and the
  /// command goes on to report what is left.
  Future<int?> _fix(String root, List<LintRule> rules) async {
    // With --json, stdout holds only the JSON of what is left.
    // ignore: close_sinks (the process's stdout or stderr, not ours to close)
    final IOSink out = argResults!['json'] as bool ? stderr : stdout;
    final dryRun = argResults!['dry-run'] as bool;
    for (final stale in removeStaleLintFixFiles(root, dryRun: dryRun)) {
      out.writeln(
        '${dryRun ? 'Would remove' : 'Removed'} $stale, left by a lint --fix '
        'that did not finish.',
      );
    }
    final changes = planLintFixes(root, rules);
    final count = changes.fold(0, (n, c) => n + c.messages.length);
    String summary(String verb) =>
        '$verb $count finding${count == 1 ? '' : 's'} in ${changes.length} '
        'file${changes.length == 1 ? '' : 's'}.';
    if (changes.isEmpty) {
      out.writeln('Nothing to fix.');
      return null;
    }
    if (argResults!['dry-run'] as bool) {
      for (final change in changes) {
        out.write(lintFixDiff(change.path, change.before, change.after));
      }
      out
        ..writeln(summary('Would fix'))
        ..writeln();
      return null;
    }
    final paths = [for (final c in changes) c.path];
    if (!(argResults!['force'] as bool)) {
      final dirty = await uncommittedFiles(root, paths);
      if (dirty == null) {
        stderr.writeln(
          'lint --fix: not a git work tree, so git checkout could not undo '
          'the fixes; commit first, or pass --force.',
        );
        return 1;
      }
      if (dirty.isNotEmpty) {
        stderr
          ..writeln(
            'lint --fix: git checkout could not bring these files back; '
            'commit or stash them first, or pass --force:',
          )
          ..writeln(
            [for (final (path, why) in dirty) '  $path ($why)'].join('\n'),
          );
        return 1;
      }
    }
    // Every file touched goes back to the text this process read when a
    // step fails: a write (a file open elsewhere, no permission), or an
    // analysis that did not run (no verdict means no fix).
    final written = <LintFileFix>[];
    int putBack(String why) {
      final stuck = <String>[];
      for (final change in written) {
        try {
          writeFileAtomically(p.join(root, change.path), change.before);
        } on FileSystemException {
          stuck.add(change.path);
        }
      }
      stderr.writeln(
        'lint --fix: $why; '
        '${stuck.isEmpty ? 'every file is left as it was' : 'could not put back ${stuck.join(', ')} (git checkout will)'}.',
      );
      return 1;
    }

    late final Map<String, int> errorsAfter;
    late final Set<String> broken;
    try {
      for (final change in changes) {
        writeFileAtomically(p.join(root, change.path), change.after);
        written.add(change);
      }
      // A format that cannot run leaves the files unformatted, which is
      // said; they are still analyzed, so nothing broken is kept.
      try {
        final format = await Process.run(analyzer ?? dartExecutable(), [
          'format',
          ...paths,
        ], workingDirectory: root);
        final said = '${format.stdout}${format.stderr}'.trim();
        if (format.exitCode > 1 && said.isEmpty) {
          stderr.writeln(
            'lint --fix: dart format did not run (exit ${format.exitCode}); '
            'the fixed files are not formatted.',
          );
        }
      } on ProcessException catch (error) {
        stderr.writeln(
          'lint --fix: dart format did not run (${error.message}); the '
          'fixed files are not formatted.',
        );
      }
      // A file is judged with the rest of its library (its parts, or the
      // library it is part of): parts share the library's imports, so an
      // import a fix adds can break a part that was not changed.
      final groups = {
        for (final change in changes)
          change.path: libraryFiles(root, change.path),
      };
      int sum(Map<String, int> errors, String path) =>
          groups[path]!.fold(0, (n, f) => n + (errors[f] ?? 0));
      // One analysis in the common case: a file whose library has no errors
      // after the fix is kept as it is. Only a file with errors there is
      // put back (from the text this process read, not git) and analyzed
      // again; it keeps the fix when its library had as many errors before.
      final after = await analyzeErrors(
        root,
        {for (final group in groups.values) ...group}.toList(),
        executable: analyzer,
      );
      if (after == null) {
        return putBack('dart analyze did not run, so no fix could be checked');
      }
      errorsAfter = after;
      final suspects = [
        for (final change in changes)
          if (sum(errorsAfter, change.path) > 0) change,
      ];
      final formatted = {
        for (final change in suspects)
          change.path: File(p.join(root, change.path)).readAsStringSync(),
      };
      for (final change in suspects) {
        writeFileAtomically(p.join(root, change.path), change.before);
      }
      final errorsBefore = suspects.isEmpty
          ? const <String, int>{}
          : await analyzeErrors(
              root,
              {for (final c in suspects) ...groups[c.path]!}.toList(),
              executable: analyzer,
            );
      if (errorsBefore == null) {
        return putBack('dart analyze did not run, so no fix could be checked');
      }
      broken = {
        for (final change in suspects)
          if (sum(errorsAfter, change.path) > sum(errorsBefore, change.path))
            change.path,
      };
      for (final change in suspects) {
        if (!broken.contains(change.path)) {
          writeFileAtomically(
            p.join(root, change.path),
            formatted[change.path]!,
          );
        }
      }
    } on FileSystemException catch (error) {
      return putBack(
        'could not write ${error.path ?? 'a file'} (${error.message}'
        '${error.osError == null ? '' : ': ${error.osError!.message}'})',
      );
    }
    var fixed = 0;
    var files = 0;
    var reverted = 0;
    for (final change in changes) {
      if (broken.contains(change.path)) {
        reverted++;
        stderr.writeln(
          'lint --fix: ${change.path} did not compile after the fix; '
          'left as it was.',
        );
        continue;
      }
      files++;
      fixed += change.messages.length;
      for (final message in change.messages) {
        out.writeln('  fixed - $message');
      }
    }
    out
      ..writeln(
        'Fixed $fixed finding${fixed == 1 ? '' : 's'} in $files '
        'file${files == 1 ? '' : 's'}'
        '${reverted == 0 ? '' : '; $reverted file${reverted == 1 ? '' : 's'} left as it was'}.',
      )
      ..writeln();
    return null;
  }
}

/// `down [--secret] [--with-secret] [--retry] [--refresh] [--status]
/// [--except]` — puts the application in maintenance mode, where
/// `APP_MAINTENANCE_DRIVER` keeps it (`Application.maintenanceMode`):
/// Laravel's `storage/framework/down` file, or a cache store several
/// machines share. Running servers notice within a second.
final class DownCommand extends Command<int> {
  /// The `dartisan down` command. With [createApp] it boots the
  /// application and uses its driver; without, it writes the down file of
  /// [root].
  DownCommand({this.root, this.createApp}) {
    argParser
      ..addOption('secret', help: 'Path that sets a bypass cookie (/<secret>).')
      ..addFlag(
        'with-secret',
        negatable: false,
        help: 'Generate the bypass secret.',
      )
      ..addOption('retry', help: 'Retry-After header, in seconds.')
      ..addOption('refresh', help: 'Refresh header, in seconds.')
      ..addOption('status', defaultsTo: '503', help: 'Response status.')
      ..addMultiOption('except', help: 'Paths that stay available.');
  }

  /// Project root; located from the working directory when `null`. Read
  /// only without [createApp].
  final String? root;

  /// Builds the project's application, whose maintenance driver is used.
  final AppFactory? createApp;

  @override
  String get name => 'down';

  @override
  String get description => 'Put the application into maintenance mode.';

  @override
  Future<int> run() async {
    final args = argResults!;
    int? number(String option) {
      final value = args[option] as String?;
      if (value == null) {
        return null;
      }
      return int.tryParse(value) ??
          usageException('--$option must be an integer, got "$value".');
    }

    final secret =
        args['secret'] as String? ??
        ((args['with-secret'] as bool) ? Str.random(32) : null);
    final payload = MaintenanceModeDriver.payload(
      secret: secret,
      retry: number('retry'),
      refresh: number('refresh'),
      status: number('status') ?? 503,
      except: [for (final path in args['except'] as List<String>) path],
    );
    final activated = await _withMaintenanceMode(
      createApp,
      root,
      'enter maintenance mode',
      (mode) async {
        await mode.activate(payload);
        return true;
      },
    );
    if (activated == null) {
      return 1;
    }
    stdout.writeln('Application is now in maintenance mode.');
    if (secret != null) {
      stdout.writeln('Bypass: visit /$secret to set the bypass cookie.');
    }
    return 0;
  }
}

/// `up` — brings the application out of maintenance mode, where
/// `APP_MAINTENANCE_DRIVER` keeps it.
final class UpCommand extends Command<int> {
  /// The `dartisan up` command. With [createApp] it boots the application
  /// and uses its driver; without, it removes the down file of [root].
  UpCommand({this.root, this.createApp});

  /// Project root; located from the working directory when `null`. Read
  /// only without [createApp].
  final String? root;

  /// Builds the project's application, whose maintenance driver is used.
  final AppFactory? createApp;

  @override
  String get name => 'up';

  @override
  String get description => 'Bring the application out of maintenance mode.';

  @override
  Future<int> run() async {
    final wasDown = await _withMaintenanceMode(
      createApp,
      root,
      'disable maintenance mode',
      (mode) => mode.deactivate(),
    );
    if (wasDown == null) {
      return 1;
    }
    stdout.writeln(
      wasDown ? 'Application is now live.' : 'Application is already up.',
    );
    return 0;
  }
}

/// Runs [body] on the maintenance driver of the application [createApp]
/// builds in the project's root (booted, then shut down; one it returns
/// already booted is used and left running, as `withApp` does), or on the down
/// file of [root] without one. Returns null, after printing why to
/// stderr, when the driver's store lives in this process's memory or
/// [body] fails, as Laravel's `down` and `up` print `Failed to ...` and
/// return 1.
Future<T?> _withMaintenanceMode<T>(
  AppFactory? createApp,
  String? root,
  String action,
  Future<T> Function(MaintenanceModeDriver mode) body,
) async {
  if (createApp == null) {
    return body(
      FileBasedMaintenanceMode.at(root ?? ProjectPaths.locate().root),
    );
  }
  // As before this change, the command acts on the project's root, also
  // from a directory under it: the application is built there, so its
  // basePath and `.env` are the root's (the starter's basePath is the
  // working directory). Outside a project the working directory stays.
  final previous = Directory.current;
  final projectRoot = _projectRoot();
  if (projectRoot != null && !p.equals(projectRoot, previous.path)) {
    Directory.current = projectRoot;
  }
  try {
    return await _withApp(createApp(), action, body);
  } finally {
    if (!p.equals(Directory.current.path, previous.path)) {
      Directory.current = previous;
    }
  }
}

String? _projectRoot() {
  try {
    return ProjectPaths.locate().root;
  } on StateError {
    return null;
  }
}

Future<T?> _withApp<T>(
  Application app,
  String action,
  Future<T> Function(MaintenanceModeDriver mode) body,
) async {
  final owned = !app.booted;
  try {
    if (owned) {
      await app.boot();
    }
    return await app.run<T?>(() async {
      final mode = app.maintenanceMode;
      if (mode is CacheBasedMaintenanceMode &&
          // ignore: invalid_use_of_internal_member (the rule of the server)
          !mode.store.isShared(instances: false)) {
        stderr.writeln(
          'Failed to $action: APP_MAINTENANCE_DRIVER=cache keeps it in a '
          '${mode.store.store.runtimeType} (APP_MAINTENANCE_STORE, or '
          'CACHE_STORE when it is empty), which lives in this command\'s '
          'process, so no server would see it. Use a store the servers '
          'share, such as database or redis.',
        );
        return null;
      }
      try {
        return await body(mode);
      } on Exception catch (error) {
        stderr.writeln('Failed to $action: $error.');
        return null;
      }
    });
  } finally {
    if (owned) {
      await app.shutdown();
    }
  }
}

/// `daravel_horizon` embedded in the server (`SERVER_EMBED_WORKERS` naming
/// `horizon`) on a SQLite file queue: a killed worker would keep the write
/// lock of the server's own database until the process restarts. Allowed by
/// `HORIZON_ALLOW_SQLITE` it is a warning (development only), an error with
/// `--production`; null without Horizon, without embedding or off SQLite. Reads the `horizon` config
/// section by key, so the CLI does not depend on the package.
DoctorCheck? horizonSqliteCheck(Application app, {required bool production}) {
  final config = app.config;
  if (!config.has('horizon') || config.get<bool?>('horizon.enabled') == false) {
    return null;
  }
  final embedded = app.env
      .list('SERVER_EMBED_WORKERS', const <String>[])
      .any((name) => name.trim() == 'horizon');
  final database = config.section<DatabaseConfig>();
  final connection = database.connections[database.defaultConnection];
  final sqliteFile =
      connection?.driver == 'sqlite' && connection?.database != ':memory:';
  final queue = config.section<QueueConfig>().defaultConnection;
  final plans = config.get<List<Object?>?>('horizon.defaults') ?? const [];
  final onDatabase = plans.any(
    (plan) =>
        plan is Map &&
        ((plan['connection'] as String?) ?? queue) == 'database' &&
        ((plan['maxProcesses'] as num?) ?? 0) > 0,
  );
  if (!embedded || !sqliteFile || !onDatabase) {
    return null;
  }
  // Without HORIZON_ALLOW_SQLITE the boot already failed with Horizon's own
  // config check; with it, this says it is for development only.
  final allowed = config.get<bool?>('horizon.allow_sqlite') == true;
  return DoctorCheck(
    production || !allowed ? CheckStatus.error : CheckStatus.warning,
    allowed
        ? 'Horizon embedded on a SQLite file queue (HORIZON_ALLOW_SQLITE)'
        : 'Horizon embedded on a SQLite file queue',
    'A killed worker keeps the write lock of the database the HTTP server '
    'uses until the process restarts. Use PostgreSQL or MySQL, '
    'QUEUE_CONNECTION=redis, or serve --embed-queue; '
    'HORIZON_ALLOW_SQLITE=1 for development only.',
  );
}

/// `dartisan names:sync [--check]`: writes the application's names into
/// `lib/app/names.dart` (wave 9, W9.6): `Routes.*` URL builders and
/// `RouteNames`, `Abilities`, `RateLimiters`, `Guards`, `Disks` and
/// `Connections`. It boots the application for inspection
/// (`Application.bootForInspection`): no database connection, no metrics
/// publisher, nothing sent; a provider that needs the database at boot
/// makes it fail with that reason, and `--boot` boots it fully instead.
/// With `--check` it writes nothing and exits 1 when the file is out of
/// date (for CI). Routes are code, so the application must compile:
/// add a route, run names:sync, then use `Routes.x`.
final class NamesSyncCommand extends DaravelCommand {
  /// The `dartisan names:sync` command.
  NamesSyncCommand(super.createApp) {
    argParser
      ..addFlag(
        'check',
        negatable: false,
        help: 'Write nothing; exit 1 when lib/app/names.dart is out of date.',
      )
      ..addFlag(
        'boot',
        negatable: false,
        help:
            'Boot the application fully (it may connect), for a provider '
            'that needs the database while booting.',
      );
  }

  @override
  String get name => 'names:sync';

  @override
  String get description => '''
Write route, ability, limiter, guard, disk and connection names.

The names come from the application booted with this machine's
environment: disks, connections, guards and routes or limiters registered
only in some environments (only with APP_DEBUG, say) come and go with it.
Run names:sync and names:sync --check with the same environment (for
example APP_ENV=testing in both); a failed --check lists the names that
differ.''';

  /// The names registered in [app] (booted).
  static AppNames readNames(Application app) {
    final c = app.container;
    final gate = c.make<AuthorizationGate>();
    final seen = <String>{};
    return (
      routes: [
        for (final route in c.make<Router>().routes)
          if (route.routeName case final name? when seen.add(name))
            (name: name, methods: route.methods, path: route.path),
      ],
      abilities: gate.abilities.toList(),
      policies: gate.hasPolicies,
      rateLimiters: c.make<RateLimiter>().names.toList(),
      guards: c.make<AuthManager>().guardNames.toList(),
      disks: c.make<StorageManager>().diskNames.toList(),
      connections: c
          .make<ConfigRepository>()
          .section<DatabaseConfig>()
          .connections
          .keys
          .toList(),
    );
  }

  @override
  Future<int> run() => argResults!['boot'] as bool
      ? withApp(_sync)
      : withAppForInspection(_sync, hint: 'run dartisan names:sync --boot');

  Future<int> _sync(Application app) async {
    final unnamed = app.container
        .make<Router>()
        .routes
        .where((route) => route.routeName == null)
        .length;
    if (unnamed > 0) {
      stdout.writeln(
        '$unnamed route${unnamed == 1 ? '' : 's'} without a name: no '
        'builder for ${unnamed == 1 ? 'it' : 'them'}.',
      );
    }
    final paths = ProjectPaths.locate(app.basePath);
    final file = File(p.join(paths.root, 'lib', 'app', 'names.dart'));
    final current = file.existsSync() ? file.readAsStringSync() : null;
    final sync = syncNamesSource(
      current,
      readNames(app),
      formatter: RegionFormatter.forProject(paths.root),
    );
    for (final warning in sync.warnings) {
      stdout.writeln(warning);
    }
    if (sync.source == current) {
      stdout.writeln('lib/app/names.dart: up to date.');
      return 0;
    }
    if (argResults!['check'] as bool) {
      stdout.writeln(
        'lib/app/names.dart: out of date; run dartisan names:sync.',
      );
      // What differs, so a name registered only in some environments (a
      // disk, a debug route) is seen as such, not as a stale file.
      for (final line in namesDiff(current, sync.source)) {
        stdout.writeln('  $line');
      }
      return 1;
    }
    file
      ..createSync(recursive: true)
      ..writeAsStringSync(sync.source);
    stdout.writeln('lib/app/names.dart: written.');
    return 0;
  }
}
