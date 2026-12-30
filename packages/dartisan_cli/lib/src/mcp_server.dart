import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../dartisan_cli.dart';
import 'runner_environment.dart';

export 'conventions.g.dart';

/// MCP protocol versions this server speaks, newest first.
const List<String> mcpProtocolVersions = [
  '2025-11-25',
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
];

/// Commands `run_command` offers an agent, by their canonical name: reading
/// the project, writing its code (every `make:*` command too), checks, and
/// `migrate` (without `--seed` in production). Any other command is refused
/// unless `mcp:serve --allow-command=<name>` opens it.
///
/// Options that would take an offered command outside the project are
/// refused: `route:diff --laravel` (runs `php` in another directory),
/// `security:audit --target` (it audits `APP_URL`), `doctor --token` (a
/// secret: the command reads `DOCTOR_LIVE_TOKEN` from `.env`), and an
/// `--output` of
/// `openapi:generate`, `route:explain` or `security:audit`, or
/// `route:diff --laravel-json`,
/// outside the project directory.
const Set<String> mcpOfferedCommands = {
  'about',
  'doctor',
  'list',
  'help',
  'route:list',
  'route:explain',
  'route:diff',
  'model:show',
  'db:show',
  'db:table',
  'migrate:status',
  'schedule:list',
  'queue:failed',
  'security:audit',
  'model:sync',
  'request:sync',
  'names:sync',
  'openapi:generate',
  'stub:publish',
  'lint',
  'migrate',
};

/// Commands `run_command` offers an agent outside production only. `test`,
/// and `check`, which runs the tests, are: the project's tests run with the database their setup picks,
/// which on a production machine is production's.
const Set<String> mcpOfferedOutsideProduction = {
  'check',
  'test',
  'migrate:fresh',
  'migrate:reset',
  'migrate:rollback',
  'db:seed',
  'cache:clear',
  'storage:link',
  'queue:retry',
  'queue:forget',
};

/// Commands `--allow-command` cannot open: they run until stopped or read
/// a terminal.
const Set<String> mcpNeverOffered = {
  'serve',
  'mcp:serve',
  'tinker',
  'queue:work',
  'schedule:work',
};

/// Commands `--allow-command` cannot open while `APP_ENV=production`:
/// they change data or the deployment, which stays a terminal's job.
const Set<String> mcpProductionOnlyInTerminal = {
  ...mcpOfferedOutsideProduction,
  'db:restore',
  'db:transfer',
  'db:replicate',
  // Creates a database on the server it compares with.
  'schema:diff',
  'queue:flush',
  'queue:prune-batches',
  'queue:prune-failed',
  'queue:clear',
  'key:generate',
  'env:decrypt',
  'env:encrypt',
  'down',
  'up',
};

/// Set to `1` in the environment of the dartisan process `run_command`
/// starts. That process refuses what [mcpProductionRefusal] names when the
/// configuration it boots is production, so a `.env` changed after
/// `mcp:serve` started cannot slip past the server's own check. `dartisan
/// test` leaves it out of the `dart test` process it starts.
const String mcpRunCommandVariable = 'DARTISAN_MCP_RUN_COMMAND';

/// Why `run_command` refuses the command [name] (canonical, with
/// [command] its parsed options) when `APP_ENV=production`, or null: the
/// commands in [mcpProductionOnlyInTerminal], and `migrate --seed`. The
/// same words from the server and from the dartisan process.
String? mcpProductionRefusal(String name, ArgResults command) {
  if (mcpProductionOnlyInTerminal.contains(name)) {
    return '$name is refused when APP_ENV=production; run it in a terminal.';
  }
  // migrate --seed is db:seed by another name.
  if (name == 'migrate' &&
      command.options.contains('seed') &&
      command['seed'] == true) {
    return 'migrate --seed is refused when APP_ENV=production; run it in a '
        'terminal.';
  }
  return null;
}

/// What an option (or the positional arguments) of a command `run_command`
/// offers does with its value, in [mcpArgumentUses].
enum McpArgumentUse {
  /// Names a file the command writes: checked by [mcpProjectPath] and
  /// passed on resolved; only a new file or the command's own default.
  writesPath,

  /// Names a file the command reads: checked by [mcpProjectPath] and passed
  /// on resolved.
  readsPath,

  /// Refused through `run_command` whenever it is given.
  refused,

  /// Not a path Daravel opens: a flag, a name made safe by the command, an
  /// id, a format, a URI pattern.
  value,
}

/// The key of [mcpArgumentUses] entries for a command's positional
/// arguments.
const String mcpPositional = '<arguments>';

/// The options every `make:*` command may take; all are values (names go
/// through the generator's naming, other text is escaped).
const Map<String, McpArgumentUse> _makeArguments = {
  'force': .value,
  'dry-run': .value,
  'no-registry': .value,
  'model': .value,
  'event': .value,
  'table': .value,
  'create': .value,
  'command': .value,
  'api': .value,
  'resource': .value,
  'migration': .value,
  'factory': .value,
  'seeder': .value,
  'controller': .value,
  'all': .value,
  'policy': .value,
  'soft-deletes': .value,
  // make:model --path: a folder, checked as a path read is (inside the
  // project, links resolved, passed on resolved); the generator then
  // takes only a models folder under lib/app (#480).
  'path': .readsPath,
  'unit': .value,
  mcpPositional: .value,
};

/// Every option and the positional arguments of every command
/// `run_command` offers ([mcpOfferedCommands], [mcpOfferedOutsideProduction]
/// and the `make:*` commands, under `make:*`): what each does with its
/// value. A command or option missing here is a test failure, so a new one
/// cannot reach a path unchecked.
const Map<String, Map<String, McpArgumentUse>> mcpArgumentUses = {
  'about': {'json': .value, mcpPositional: .value},
  'doctor': {
    'production': .value,
    // Resolves the project's own packages again; no path given.
    'fix-tooling': .value,
    // `--live` asks the server on this machine (#448); `--url` is refused
    // by the command unless it is on this machine.
    'live': .value,
    'url': .value,
    'queues': .value,
    'json': .value,
    // A secret in a tool call ends up in transcripts: the command reads
    // DOCTOR_LIVE_TOKEN from .env instead.
    'token': .refused,
    mcpPositional: .value,
  },
  'list': {'raw': .value, 'format': .value, mcpPositional: .value},
  // Command names.
  'help': {mcpPositional: .value},
  'route:list': {
    // A URI pattern, not a file.
    'path': .value,
    'method': .value,
    'name': .value,
    'json': .value,
    'channels': .value,
    mcpPositional: .value,
  },
  // A method and a path (or URL), not a file; a host name.
  'route:explain': {
    'host': .value,
    'json': .value,
    // The report, written instead of printed.
    'output': .writesPath,
    mcpPositional: .value,
  },
  'route:diff': {
    'laravel': .refused,
    'laravel-json': .readsPath,
    'json': .value,
    'by-prefix': .value,
    mcpPositional: .value,
  },
  // A model name.
  'model:show': {'json': .value, mcpPositional: .value},
  // A connection name.
  'db:show': {mcpPositional: .value},
  // A table name.
  'db:table': {'limit': .value, mcpPositional: .value},
  'migrate:status': {mcpPositional: .value},
  'schedule:list': {'timezone': .value, mcpPositional: .value},
  'queue:failed': {mcpPositional: .value},
  'security:audit': {
    'target': .refused,
    'format': .value,
    'output': .writesPath,
    'severity': .value,
    'only': .value,
    // A route of the audited server, not a file.
    'json-path': .value,
    'timeout': .value,
    mcpPositional: .value,
  },
  // Model files of the project's models directory; the positional is a
  // model name.
  'model:sync': {
    'dry-run': .value,
    'boot': .value,
    'reset-regions': .value,
    'in-entry': .value,
    'check': .value,
    'typed-ids': .value,
    mcpPositional: .value,
  },
  // Request files of the project's requests directory; the positional is
  // a request name.
  'request:sync': {'check': .value, mcpPositional: .value},
  // Writes lib/app/names.dart.
  'names:sync': {'check': .value, 'boot': .value, mcpPositional: .value},
  'openapi:generate': {
    'output': .writesPath,
    'api-version': .value,
    mcpPositional: .value,
  },
  // Writes the built-in stubs into stubs/.
  'stub:publish': {
    'force': .value,
    'dry-run': .value,
    'no-registry': .value,
    mcpPositional: .value,
  },
  // Lints (and with --fix rewrites) the project's own files.
  'lint': {
    'json': .value,
    'enable': .value,
    'disable': .value,
    'fix': .value,
    'dry-run': .value,
    'force': .value,
    mcpPositional: .value,
  },
  'migrate': {'seed': .value, 'force': .value, mcpPositional: .value},
  // Checks (and with --fix rewrites) the project's own files.
  'check': {
    'json': .value,
    'fix': .value,
    'force': .value,
    'tests': .value,
    mcpPositional: .value,
  },
  // Outside production only: the positional arguments go to `dart test`,
  // which runs the files named, so each is a path inside the project; an
  // option of `dart test` (it starts with `-`) is refused here.
  'test': {
    'conformance': .value,
    'security': .value,
    'coverage': .value,
    mcpPositional: .readsPath,
  },
  'migrate:fresh': {'seed': .value, 'force': .value, mcpPositional: .value},
  'migrate:reset': {'force': .value, mcpPositional: .value},
  'migrate:rollback': {'step': .value, 'force': .value, mcpPositional: .value},
  'db:seed': {
    'class': .value,
    'all': .value,
    'force': .value,
    mcpPositional: .value,
  },
  // A cache store name.
  'cache:clear': {'locks': .value, mcpPositional: .value},
  // Links public/storage to storage/app/public.
  'storage:link': {'force': .value, mcpPositional: .value},
  // Failed job ids.
  'queue:retry': {'queue': .value, mcpPositional: .value},
  'queue:forget': {mcpPositional: .value},
  'make:*': _makeArguments,
};

/// The [mcpArgumentUses] entry of the command [name].
Map<String, McpArgumentUse>? mcpArgumentUsesOf(String name) =>
    mcpArgumentUses[name.startsWith('make:') ? 'make:*' : name];

/// The file [value] (an option of a command `run_command` offers) names,
/// as the absolute path inside the project [root] that is passed on in its
/// place, or a [StateError] saying why it is refused.
///
/// What is checked is what is used: [value] is resolved against [root],
/// the deepest part of it that exists has its links resolved, and the
/// result must lie inside [root]'s own resolved path; that result is the
/// path returned. Refused before that: an empty value, a NUL, a path
/// starting with `\\` or `//`, a drive letter without a separator after it
/// (`C:name`), a `:` elsewhere, a `\` outside Windows, a Windows device
/// name (`CON`, `NUL.json`)
/// and a part ending in a dot or a space. A path that exists as a link is
/// refused. When [write]: a file that exists is refused, unless it is
/// [writeDefault] (the command's own default output, relative to [root]).
String mcpProjectPath(
  String root,
  String value, {
  required bool write,
  String? writeDefault,
}) {
  Never refuse(String why) => throw StateError(why);
  if (value.isEmpty || value.contains('\u0000')) {
    refuse('an empty path or a NUL in it');
  }
  if (value.startsWith(r'\\') || value.startsWith('//')) {
    refuse('a network or device path');
  }
  // Not a separator here, so a name to the checks below, but a separator
  // to a command that treats `\` as one on every system (#480).
  if (p.style != p.Style.windows && value.contains(r'\')) {
    refuse('a "\\" in a path, which separates nothing on this system');
  }
  final drive = RegExp('^[A-Za-z]:').hasMatch(value);
  if (drive && (value.length == 2 || (value[2] != r'\' && value[2] != '/'))) {
    refuse('a drive letter without a separator after it');
  }
  if (value.indexOf(':', drive ? 2 : 0) >= 0) {
    refuse('a ":" in a name');
  }
  final device = RegExp(
    r'^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?$',
    caseSensitive: false,
  );
  for (final part in value.split(RegExp(r'[\\/]'))) {
    if (part == '.' || part == '..' || part.isEmpty) {
      continue;
    }
    if (part.endsWith('.') || part.endsWith(' ')) {
      refuse('a name ending in a dot or a space');
    }
    if (device.hasMatch(part)) {
      refuse('a device name');
    }
  }
  final base = p.normalize(p.absolute(root));
  final realRoot = Directory(base).resolveSymbolicLinksSync();
  final target = p.normalize(p.isAbsolute(value) ? value : p.join(base, value));
  if (FileSystemEntity.typeSync(target, followLinks: false) ==
      FileSystemEntityType.link) {
    refuse('a link');
  }
  // The deepest part that exists, with its links resolved, and the rest.
  var existing = target;
  final missing = <String>[];
  while (FileSystemEntity.typeSync(existing, followLinks: false) ==
      FileSystemEntityType.notFound) {
    final parent = p.dirname(existing);
    if (parent == existing) {
      refuse('a path outside the project');
    }
    missing.insert(0, p.basename(existing));
    existing = parent;
  }
  final realExisting =
      FileSystemEntity.typeSync(existing) == FileSystemEntityType.directory
      ? Directory(existing).resolveSymbolicLinksSync()
      : File(existing).resolveSymbolicLinksSync();
  final real = p.normalize(p.joinAll([realExisting, ...missing]));
  if (!p.isWithin(realRoot, real)) {
    refuse('a path outside the project');
  }
  if (write && missing.isEmpty) {
    final own = writeDefault == null
        ? null
        : p.normalize(p.join(realRoot, writeDefault));
    if (own == null || !p.equals(own, real)) {
      refuse(
        'a file that exists; pick a new name, or run the command in a '
        'terminal',
      );
    }
  }
  return real;
}

/// Runs a dartisan command for `run_command`: exit code and output.
typedef McpCommandRunner =
    Future<({int exitCode, String stdout, String stderr})> Function(
      String command,
      List<String> arguments,
    );

/// A tool a package adds to `mcp:serve` (daravel_redis's `redis_inspect`),
/// offered by one of its commands ([McpToolSource]).
final class McpTool {
  /// A tool the MCP server offers an assistant.
  const McpTool({
    required this.name,
    required this.description,
    required this.run,
    this.properties = const {},
    this.required = const [],
    this.readOnly = true,
  });

  /// The tool's name.
  final String name;

  /// What the tool does, for the assistant.
  final String description;

  /// The input schema's properties (`{'key': {'type': 'string'}}`).
  final Map<String, Object?> properties;

  /// The arguments it requires.
  final List<String> required;

  /// Tools that change something are offered with `--allow-write` only.
  final bool readOnly;

  /// Answers a call, inside the application's scope; a string, or a value
  /// sent as JSON.
  final Future<Object?> Function(Map<String, Object?> arguments) run;
}

/// A command that brings MCP tools: `mcp:serve` offers the tools of every
/// registered command that is one, so a package adds tools through the
/// commands it already registers in `bootstrap/commands.dart`.
abstract interface class McpToolSource {
  /// The tools offered.
  List<McpTool> get mcpTools;
}

/// The tools of [runner]'s commands that are [McpToolSource]s.
List<McpTool> mcpToolsOf(CommandRunner<int>? runner) => [
  for (final command in {...?runner?.commands.values})
    if (command case final McpToolSource source) ...source.mcpTools,
];

/// A Model Context Protocol server (JSON-RPC 2.0) that gives AI coding
/// agents the project's routes, database schema, conventions and guide.
///
/// Read-only unless [allowWrite]; then `run_command` runs the dartisan
/// commands in [mcpOfferedCommands] (and [mcpOfferedOutsideProduction]
/// outside production) and those [allowedCommands] opens. It needs the
/// [runner] the command runs with: the command is read with that runner's
/// own parser before anything is decided, so global flags in front, `--`
/// and aliases name the command that would really run. Without a runner,
/// `run_command` refuses every command.
final class McpServer {
  /// An MCP server over stdin and stdout for an AI assistant.
  McpServer(
    this.app, {
    this.allowWrite = false,
    McpCommandRunner? runCommand,
    this.tools = const [],
    this.runner,
    Set<String> allowedCommands = const {},
  }) : _runCommand = runCommand ?? _spawnDartisan,
       allowedCommands = Set.unmodifiable(allowedCommands);

  /// The runner `run_command`'s commands run with (the project's
  /// `bin/dartisan.dart`).
  final CommandRunner<int>? runner;

  /// Commands the user opened beyond [mcpOfferedCommands]
  /// (`mcp:serve --allow-command`); never [mcpNeverOffered], and never
  /// [mcpProductionOnlyInTerminal] in production.
  final Set<String> allowedCommands;

  /// Tools packages add ([McpToolSource]).
  final List<McpTool> tools;

  Iterable<McpTool> get _extra =>
      tools.where((tool) => tool.readOnly || allowWrite);

  /// A booted application.
  final Application app;

  /// Whether tools that change the project are offered.
  final bool allowWrite;
  final McpCommandRunner _runCommand;

  /// Handles one JSON-RPC message; `null` for notifications.
  Future<Map<String, Object?>?> handle(Object? message) async {
    if (message is! Map<String, Object?>) {
      return _error(null, -32600, 'Invalid Request');
    }
    final id = message['id'];
    final method = message['method'];
    if (method is! String) {
      return id == null ? null : _error(id, -32600, 'Invalid Request');
    }
    if (!message.containsKey('id')) {
      // Notifications (`notifications/initialized`, cancellations) need no
      // answer.
      return null;
    }
    final params = message['params'] is Map<String, Object?>
        ? message['params']! as Map<String, Object?>
        : const <String, Object?>{};
    switch (method) {
      case 'initialize':
        final requested = params['protocolVersion'];
        return _result(id, {
          'protocolVersion': mcpProtocolVersions.contains(requested)
              ? requested
              : mcpProtocolVersions.first,
          'capabilities': {
            'tools': {'listChanged': false},
          },
          'serverInfo': {'name': 'dartisan', 'version': daravelVersion},
          'instructions': _instructions,
        });
      case 'ping':
        return _result(id, const <String, Object?>{});
      case 'tools/list':
        return _result(id, {'tools': _tools()});
      case 'tools/call':
        final name = params['name'];
        final arguments = params['arguments'] is Map<String, Object?>
            ? params['arguments']! as Map<String, Object?>
            : const <String, Object?>{};
        if (name is! String || !_tools().any((t) => t['name'] == name)) {
          return _error(id, -32602, 'Unknown tool: $name');
        }
        try {
          final value = await app.run(() => _call(name, arguments));
          return _result(id, {
            'content': [
              {
                'type': 'text',
                'text': value is String
                    ? value
                    // As in an answer of the application: a row can hold what
                    // is no JSON value.
                    : const JsonEncoder.withIndent('  ')
                          .convert(jsonDecode(Response.encodeJson(value))),
              },
            ],
            'isError': false,
          });
        } on Object catch (error) {
          return _result(id, {
            'content': [
              {'type': 'text', 'text': '$error'},
            ],
            'isError': true,
          });
        }
      default:
        return _error(id, -32601, 'Method not found: $method');
    }
  }

  /// Serves newline-delimited JSON-RPC from [input] to [output] (the MCP
  /// stdio transport) until [input] closes.
  ///
  /// A `run_command` runs beside the other requests, which are answered
  /// meanwhile: a test or a migration may take minutes, or hang. The commands
  /// run one after another, and one that the client cancels
  /// (`notifications/cancelled`) before its turn does not run.
  Future<void> serve(Stream<List<int>> input, IOSink output) async {
    // Each byte as a letter of its own, so that a line which is no UTF-8 ends
    // here and is refused below, and the next one is served.
    final lines = input
        .transform(latin1.decoder)
        .transform(const LineSplitter());
    var written = Future<void>.value();
    // One after another: a sink takes nothing while it is flushed.
    Future<void> send(Map<String, Object?>? response) => response == null
        ? written
        : written = written.then((_) {
            output.writeln(jsonEncode(response));
            return output.flush();
          });
    var commands = Future<void>.value();
    // By turn and not by id, which a client may use again.
    final waiting = <Object, Object>{};
    final reader = StreamIterator(lines);
    try {
      while (await reader.moveNext()) {
        final line = reader.current;
        if (_blank.hasMatch(line)) {
          continue;
        }
        final Object? message;
        try {
          message = jsonDecode(utf8.decode(latin1.encode(line)));
        } on FormatException {
          await send(_error(null, -32700, 'Parse error'));
          continue;
        }
        switch (message) {
          case {
            'id': final Object id,
            'method': 'tools/call',
            'params': {'name': 'run_command'},
          }:
            final turn = Object();
            waiting[turn] = id;
            commands = commands.then((_) async {
              if (waiting.remove(turn) != null) {
                await send(await handle(message));
              }
            });
            // An answer that cannot be written ends the server also while no
            // other line comes.
            unawaited(
              commands.then((_) {}, onError: (Object _) => reader.cancel()),
            );
          case {
            'method': 'notifications/cancelled',
            'params': {'requestId': final Object id},
          }:
            waiting.removeWhere((_, queued) => queued == id);
          default:
            await send(await handle(message));
        }
      }
      await commands;
    } finally {
      await reader.cancel();
    }
  }

  /// A line without a message: the blanks of JSON only, for others of Latin-1
  /// are bytes that are no UTF-8.
  static final RegExp _blank = RegExp(r'^[ \t\r]*$');

  List<Map<String, Object?>> _tools() => [
    _tool(
      'about',
      'Daravel version, environment and the configured drivers.',
      const {},
    ),
    _tool(
      'routes',
      'The registered routes: methods, URI, name, controller action, '
          'middleware, validation rules (and their JSON Schema) and the '
          'documented response.',
      const {
        'path': {'type': 'string', 'description': 'URI contains this.'},
        'method': {'type': 'string', 'description': 'GET, POST, ...'},
      },
    ),
    _tool(
      'schema',
      'Database tables with column and row counts; with "table", that '
          "table's columns (type, nullable, default, key).",
      const {
        'table': {'type': 'string', 'description': 'One table to describe.'},
      },
    ),
    _tool(
      'models',
      'The models in bootstrap/models.dart with their tables and relations; '
          'with "model", its attributes (columns with type, cast, fillable, '
          'hidden), keys and relations (type, related model, foreign keys).',
      const {
        'model': {
          'type': 'string',
          'description': 'Class name (Post), morph class or table.',
        },
      },
    ),
    _tool(
      'db_query',
      'Runs one read-only SELECT, WITH or EXPLAIN statement on the default '
          'connection (in a read-only transaction, always rolled back, '
          'stopped after 10 seconds) and returns at most "limit" rows.',
      const {
        'sql': {'type': 'string', 'description': 'Use ? for bindings.'},
        'bindings': {'type': 'array', 'description': 'Values for the ?s.'},
        'limit': {'type': 'integer', 'description': 'Rows (default 100).'},
      },
      required: const ['sql'],
    ),
    _tool(
      'read_logs',
      'The newest records of the log files (LOG_STACK must include '
          '"daily" or "single"), oldest first.',
      const {
        'count': {'type': 'integer', 'description': 'Records (default 20).'},
        'level': {
          'type': 'string',
          'description': 'Minimum level: debug, info, warning, error, ...',
        },
      },
    ),
    _tool(
      'last_error',
      'The newest error-level log record (message, exception, stack trace).',
      const {},
    ),
    _tool(
      'conventions',
      'How a Daravel project is organised: explicit registries, '
          'generators, the model pattern, time, Laravel-compatible formats '
          'and lint rules. Read it before writing code.',
      const {},
    ),
    _tool(
      'docs_search',
      'Searches the Daravel guide of the installed version; returns the '
          'best matching sections. When no section has every word, the '
          'closest sections are returned with the words they lack under '
          '"missing": read those as not found, not as absent from Daravel.',
      const {
        'query': {'type': 'string', 'description': 'Words to look for.'},
        'limit': {'type': 'integer', 'description': 'Sections (default 5).'},
        'locale': {
          'type': 'string',
          'enum': ['en', 'id'],
          'description': 'id also searches the Indonesian pages (default en).',
        },
      },
      required: const ['query'],
    ),
    if (allowWrite)
      _tool(
        'run_command',
        'Runs a dartisan command in the project and returns its output. '
            'Offered: ${_offered.join(', ')}. Any other command is refused '
            '(migrate --seed too, in production).',
        const {
          'command': {'type': 'string', 'description': 'e.g. make:model'},
          'arguments': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': 'e.g. ["Post", "--migration"]',
          },
        },
        required: const ['command'],
        readOnly: false,
      ),
    for (final tool in _extra)
      _tool(
        tool.name,
        tool.description,
        tool.properties,
        required: tool.required,
        readOnly: tool.readOnly,
      ),
  ];

  static Map<String, Object?> _tool(
    String name,
    String description,
    Map<String, Object?> properties, {
    List<String> required = const [],
    bool readOnly = true,
  }) => {
    'name': name,
    'description': description,
    'inputSchema': {
      'type': 'object',
      'properties': properties,
      if (required.isNotEmpty) 'required': required,
    },
    'annotations': {'readOnlyHint': readOnly},
  };

  Future<Object?> _call(String name, Map<String, Object?> args) async {
    switch (name) {
      case 'about':
        final config = app.config.section<DatabaseConfig>();
        final appConfig = app.config.section<AppConfig>();
        return {
          'daravel': daravelVersion,
          'dart': Platform.version.split(' ').first,
          'app': {'name': appConfig.name, 'env': appConfig.env},
          'database': {
            'default': config.defaultConnection,
            'driver': config.connections[config.defaultConnection]?.driver,
          },
          // As the application resolved them, defaults included.
          'queue': app.config.section<QueueConfig>().defaultConnection,
          'cache': app.config.section<CacheConfig>().defaultStore,
          'routes': app.router.routes.length,
        };
      case 'routes':
        final path = args['path'] as String?;
        final method = (args['method'] as String?)?.toUpperCase();
        return [
          for (final route in app.router.routes)
            if ((path == null || route.path.contains(path)) &&
                (method == null || route.methods.contains(method)))
              _route(route),
        ];
      case 'schema':
        final table = args['table'] as String?;
        final rows = table == null
            ? await describeDatabase(DB.manager)
            : await describeTable(DB.manager, table);
        if (rows == null) {
          throw StateError('Table [$table] does not exist.');
        }
        final header = rows.first;
        return [
          for (final row in rows.skip(1))
            {
              for (var i = 0; i < header.length; i++)
                header[i].toLowerCase(): row[i],
            },
        ];
      case 'models':
        final registry = app.container.make<ModelRegistry>();
        final wanted = args['model'] as String?;
        if (wanted == null) {
          if (registry.models.isEmpty) {
            return 'No models are registered. List them in '
                'bootstrap/models.dart and pass it to withModels(...).';
          }
          return [
            for (final model in registry.models)
              {
                'class': modelClassName(model),
                'table': model.table,
                'relations': {
                  for (final name in model.relationNames)
                    name: describeRelation(model.requireRelation(name))['type'],
                },
              },
          ];
        }
        final model = registry.find(wanted);
        if (model == null) {
          throw StateError('Model [$wanted] is not registered.');
        }
        return modelDetails(DB.manager, model);
      case 'db_query':
        final sql = args['sql'];
        if (sql is! String || sql.trim().isEmpty) {
          throw ArgumentError('Pass the SQL.');
        }
        final limit = args['limit'] is int
            ? (args['limit']! as int).clamp(1, 1000)
            : 100;
        final result = await readOnlySelect(
          DB.manager,
          sql,
          bindings: args['bindings'] as List<Object?>? ?? const [],
          limit: limit,
        );
        return {'rows': result.rows, 'truncated': result.truncated};
      case 'read_logs' || 'last_error':
        final config = app.config.section<LoggingConfig>();
        final directory = p.isAbsolute(config.path)
            ? config.path
            : p.join(app.basePath, config.path);
        final last = name == 'last_error';
        final level = args['level'] as String?;
        final records = readLogRecords(
          directory,
          count: last
              ? 1
              : args['count'] is int
              ? (args['count']! as int).clamp(1, 500)
              : 20,
          minLevel: last
              ? LogLevel.error
              : level == null
              ? null
              : LogLevel.parse(level),
        );
        if (records.isEmpty) {
          return last
              ? 'No error is logged in $directory.'
              : 'No log records in $directory (LOG_STACK needs "daily" or '
                    '"single" for log files).';
        }
        return last ? records.single : records;
      case 'conventions':
        return daravelConventions;
      case 'docs_search':
        final query = args['query'];
        if (query is! String || query.trim().isEmpty) {
          throw ArgumentError('Pass a query.');
        }
        final limit = args['limit'] is int ? args['limit']! as int : 5;
        return searchGuide(
          query,
          limit: limit,
          locale: args['locale'] == 'id' ? 'id' : 'en',
        );
      case 'run_command':
        final command = args['command'];
        if (command is! String || command.isEmpty) {
          throw ArgumentError('Pass a command.');
        }
        final arguments = [
          for (final value in args['arguments'] as List<Object?>? ?? const [])
            '$value',
        ];
        final checked = _checkCommand(command, arguments);
        final result = await _runCommand(checked.name, checked.arguments);
        return {
          'exitCode': result.exitCode,
          'stdout': _truncate(result.stdout),
          'stderr': _truncate(result.stderr),
        };
    }
    for (final tool in _extra) {
      if (tool.name == name) {
        return tool.run(args);
      }
    }
    throw StateError('Unknown tool: $name');
  }

  static Map<String, Object?> _route(RouteEntry route) {
    final rules = route.documentedRules();
    final response = route.declaredResponse;
    return {
      'methods': route.methods,
      'uri': route.path,
      'name': route.routeName,
      'action': route.actionName,
      'middleware': [
        for (final m in route.activeMiddlewareEntries)
          m is String ? m : m.runtimeType.toString(),
      ],
      if (route.parameterNames.isNotEmpty) 'parameters': route.parameterNames,
      if (route.formRequest != null)
        'formRequest': route.formRequest.runtimeType.toString(),
      if (rules != null) ...{
        'rules': {
          for (final MapEntry(:key, :value) in rules.entries)
            key: describeRules(value),
        },
        'requestSchema': rulesToJsonSchema(rules),
      },
      if (response != null)
        'response': {
          'name': response.name,
          'shape': response.shape.name,
          if (response.raw) 'raw': true,
          'contentType': ?response.contentType,
          'status': response.status,
          'schema': response.schema,
        },
      if (route.summaryText != null) 'summary': route.summaryText,
      if (route.tagList.isNotEmpty) 'tags': route.tagList,
    };
  }

  bool get _production => app.config.section<AppConfig>().isProduction;

  /// Whether `run_command` offers the command named [name] (canonical).
  bool _offers(String name) {
    if (mcpNeverOffered.contains(name)) {
      return false;
    }
    if (_production && mcpProductionOnlyInTerminal.contains(name)) {
      return false;
    }
    return mcpOfferedCommands.contains(name) ||
        name.startsWith('make:') ||
        mcpOfferedOutsideProduction.contains(name) ||
        allowedCommands.contains(name);
  }

  /// The commands `run_command` offers here, for its description.
  List<String> get _offered => [
    for (final name in [
      ...mcpOfferedCommands,
      'make:*',
      ...mcpOfferedOutsideProduction,
      ...allowedCommands,
    ])
      if (name == 'make:*' || _offers(name)) name,
  ];

  /// Refuses [command] with [arguments] unless the runner's own parser
  /// reads them as a command `run_command` offers; else the command's
  /// canonical name and the arguments to run it with ([_checkOptions]).
  ({String name, List<String> arguments}) _checkCommand(
    String command,
    List<String> arguments,
  ) {
    final runner = this.runner;
    if (runner == null) {
      throw StateError(
        'run_command needs the dartisan runner; start the server with '
        'dartisan mcp:serve --allow-write.',
      );
    }
    if (command.startsWith('-')) {
      throw ArgumentError(
        'Pass the command name in command and its options in arguments.',
      );
    }
    final ArgResults parsed;
    try {
      parsed = runner.argParser.parse([command, ...arguments]);
    } on FormatException catch (error) {
      throw ArgumentError(
        'dartisan cannot read this command: ${error.message}',
      );
    }
    final named = parsed.command;
    final resolved = named == null ? null : runner.commands[named.name];
    if (named == null || resolved == null) {
      throw ArgumentError('dartisan reads no command here.');
    }
    final name = resolved.name;
    if (mcpNeverOffered.contains(name)) {
      throw StateError(
        '$name runs until stopped; start it in a terminal instead.',
      );
    }
    // The first filter; the dartisan process checks again with the
    // configuration it boots (mcpRunCommandVariable).
    final refusal = _production ? mcpProductionRefusal(name, named) : null;
    if (refusal != null) {
      throw StateError(refusal);
    }
    if (!_offers(name)) {
      throw StateError(
        '$name is not offered to agents; run it in a terminal, or start the '
        'server with --allow-command=$name.',
      );
    }
    return (
      name: name,
      arguments: _checkOptions(name, resolved.argParser, named),
    );
  }

  /// Why `run_command` refuses an option of [mcpArgumentUses] marked
  /// [McpArgumentUse.refused].
  static const Map<String, String> _refusedOptions = {
    'laravel': 'it runs php in another directory; pass --laravel-json',
    'target': 'it audits another server; run_command audits APP_URL',
    'token':
        'a secret in a tool call ends up in transcripts; the command '
        'reads DOCTOR_LIVE_TOKEN from .env',
  };

  /// The arguments the offered command [name] is run with: rebuilt from
  /// [named], what [parser] read (each option given as `--name=value`, then
  /// `--` and the positional arguments), so the dartisan process reads the
  /// same command line that was checked, never the client's text. Options
  /// marked [McpArgumentUse.refused] are refused; paths
  /// ([McpArgumentUse.writesPath], [McpArgumentUse.readsPath], a path
  /// option's default too) are checked by [mcpProjectPath] and passed on
  /// resolved.
  List<String> _checkOptions(String name, ArgParser parser, ArgResults named) {
    final uses = mcpArgumentUsesOf(name) ?? const <String, McpArgumentUse>{};
    final root = app.basePath;
    String path(String option, String value, McpArgumentUse use) {
      try {
        return mcpProjectPath(
          root,
          value,
          write: use == McpArgumentUse.writesPath,
          writeDefault: use == McpArgumentUse.writesPath
              ? parser.options[option]?.defaultsTo as String?
              : null,
        );
      } on StateError catch (error) {
        final what = option.isEmpty ? value : '--$option';
        throw StateError('$name: $what: ${error.message}.');
      }
    }

    final out = <String>[];
    for (final option in parser.options.values) {
      final use = uses[option.name] ?? McpArgumentUse.value;
      final given = named.wasParsed(option.name);
      if (use == McpArgumentUse.refused) {
        if (given) {
          throw StateError(
            '$name: --${option.name}: '
            '${_refusedOptions[option.name] ?? 'refused here'}.',
          );
        }
        continue;
      }
      final isPath =
          use == McpArgumentUse.writesPath || use == McpArgumentUse.readsPath;
      if (option.isFlag) {
        if (given) {
          out.add(
            named.flag(option.name)
                ? '--${option.name}'
                : '--no-${option.name}',
          );
        }
      } else if (option.isMultiple) {
        for (final value in named.multiOption(option.name)) {
          out.add(
            '--${option.name}=${isPath ? path(option.name, value, use) : value}',
          );
        }
      } else {
        // A path option's default is checked and passed on as well: the
        // command would otherwise open it unchecked.
        final value = given
            ? named.option(option.name)
            : (isPath ? option.defaultsTo as String? : null);
        if (value != null) {
          out.add(
            '--${option.name}=${isPath ? path(option.name, value, use) : value}',
          );
        }
      }
    }
    if (named.rest.isNotEmpty) {
      final use = uses[mcpPositional] ?? McpArgumentUse.value;
      if (use == McpArgumentUse.refused) {
        throw StateError('$name: arguments are refused here.');
      }
      final isPath =
          use == McpArgumentUse.writesPath || use == McpArgumentUse.readsPath;
      out.add('--');
      for (final value in named.rest) {
        if (isPath && value.startsWith('-')) {
          throw StateError(
            '$name: $value: only paths are passed here, no options.',
          );
        }
        out.add(isPath ? path('', value, use) : value);
      }
    }
    return out;
  }

  static String _truncate(String text, [int max = 20000]) =>
      text.length <= max ? text : '${text.substring(0, max)}\n[truncated]';

  static Map<String, Object?> _result(Object? id, Object? result) => {
    'jsonrpc': '2.0',
    'id': id,
    'result': result,
  };

  static Map<String, Object?> _error(Object? id, int code, String message) => {
    'jsonrpc': '2.0',
    'id': id,
    'error': {'code': code, 'message': message},
  };

  static const String _instructions =
      'Context for a Daravel (Laravel-style Dart) project. Call '
      '"conventions" before writing code, "routes" and "schema" for the '
      'application as it is, and "docs_search" for framework APIs.';

  static Future<({int exitCode, String stdout, String stderr})> _spawnDartisan(
    String command,
    List<String> arguments,
  ) async {
    final result = await Process.run(
      dartExecutable(),
      ['run', 'bin/dartisan.dart', command, ...arguments],
      workingDirectory: ProjectPaths.locate().root,
      environment: const {mcpRunCommandVariable: '1'},
    );
    return (
      exitCode: result.exitCode,
      stdout: '${result.stdout}',
      stderr: '${result.stderr}',
    );
  }
}

/// Runs one `SELECT`/`WITH`/`EXPLAIN` statement that cannot write: inside a
/// transaction that is always rolled back and that the database keeps
/// read-only (SQLite `query_only`, PostgreSQL `SET TRANSACTION READ ONLY`,
/// MySQL and MariaDB `START TRANSACTION READ ONLY`, which also refuses
/// `FOR UPDATE` and `NEXTVAL`). At most [limit] rows, stopped after
/// [timeout] (`statement_timeout` on PostgreSQL, `sqlite3_interrupt` on
/// SQLite, `MAX_EXECUTION_TIME` on MySQL, `max_statement_time` on MariaDB);
/// MySQL's hint does not reach an `EXPLAIN`, which has no limit there.
///
/// On MySQL and MariaDB a statement calling `GET_LOCK` is refused: a named
/// lock belongs to the connection and outlives the rollback. Only a database
/// user that may read and nothing else guarantees a read; point the
/// connection `mcp:serve` uses at one where the database is shared.
Future<({List<Map<String, Object?>> rows, bool truncated})> readOnlySelect(
  DatabaseManager db,
  String sql, {
  List<Object?> bindings = const [],
  int limit = 100,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final statement = sql.trim().replaceFirst(RegExp(r';\s*$'), '');
  if (statement.contains(';')) {
    throw ArgumentError('Pass a single statement.');
  }
  final verb = RegExp(
    r'^(select|with|explain)\b',
    caseSensitive: false,
  ).firstMatch(statement)?.group(1)?.toLowerCase();
  if (verb == null) {
    throw ArgumentError('Only SELECT, WITH and EXPLAIN statements run.');
  }
  final dialect = db.dialectOf();
  if (dialect.isMySqlFamily &&
      RegExp(r'\bget_lock\b', caseSensitive: false).hasMatch(statement)) {
    throw ArgumentError(
      'GET_LOCK does not run: a named lock outlives the rollback.',
    );
  }
  final explain = verb == 'explain';
  final milliseconds = timeout.inMilliseconds;
  // Ask for one row more than the limit to know whether rows were left out.
  final selected = explain
      ? statement
      : 'SELECT${dialect == SqlDialect.mysql ? ' /*+ MAX_EXECUTION_TIME($milliseconds) */' : ''} '
            '* FROM ($statement) daravel_mcp_query LIMIT ${limit + 1}';
  final query = dialect == SqlDialect.mariadb
      ? 'SET STATEMENT max_statement_time = ${milliseconds / 1000} FOR $selected'
      : selected;
  late List<Map<String, Object?>> rows;
  try {
    await db.transaction(() async {
      switch (dialect) {
        case SqlDialect.postgres:
          await db.statement('SET TRANSACTION READ ONLY');
          await db.statement('SET LOCAL statement_timeout = $milliseconds');
        case SqlDialect.sqlite:
          await db.statement('PRAGMA query_only = ON');
        case SqlDialect.mysql || SqlDialect.mariadb:
          // A transaction is read-only from its start: this one ends the
          // empty transaction the callback runs in and opens a read-only
          // one on the same connection, which the rollback then ends.
          await db.statement('START TRANSACTION READ ONLY');
      }
      try {
        final driver = await db.connection();
        rows = driver is SqliteDriver
            // ignore: invalid_use_of_internal_member (the time limit)
            ? await driver.interruptAfter(
                timeout,
                () => db.select(query, bindings),
              )
            : await db.select(query, bindings);
      } finally {
        if (dialect == SqlDialect.sqlite) {
          // Also when the client cancelled the call: the connection serves
          // the next one.
          await CancellationToken.uncancellable(
            () => db.statement('PRAGMA query_only = OFF'),
          );
        }
      }
      throw const _Rollback();
    });
  } on _Rollback {
    // Always rolled back.
  } finally {
    if (dialect == SqlDialect.sqlite) {
      // Again: a cancelled transaction runs no more statements of its body,
      // nor the one that ends query_only.
      await CancellationToken.uncancellable(
        () => db.statement('PRAGMA query_only = OFF'),
      );
    }
  }
  return (
    rows: rows.length > limit ? rows.sublist(0, limit) : rows,
    truncated: rows.length > limit,
  );
}

final class _Rollback implements Exception {
  const _Rollback();
}

/// The newest [count] records of the log files in [directory] (`LOG_STACK`
/// with `daily` or `single`), newest last; [minLevel] filters by severity.
List<Map<String, Object?>> readLogRecords(
  String directory, {
  int count = 20,
  LogLevel? minLevel,
}) {
  final dir = Directory(directory);
  if (count < 1 || !dir.existsSync()) {
    return const [];
  }
  final files =
      dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.log'))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path));
  final records = <Map<String, Object?>>[];
  for (final file in files) {
    _fromLastLine(file, (line) {
      final Object? record;
      try {
        record = jsonDecode(line);
      } on FormatException {
        return true;
      }
      if (record is! Map<String, Object?>) {
        return true;
      }
      if (minLevel != null) {
        final level = LogLevel.values.asNameMap()[record['level']];
        // LogLevel runs from debug up to emergency.
        if (level == null || level.index < minLevel.index) {
          return true;
        }
      }
      records.add(record);
      return records.length < count;
    });
    if (records.length == count) {
      break;
    }
  }
  return records.reversed.toList();
}

/// Gives [take] the lines of [file] from the last to the first, until it
/// answers false. Only as much of the file is read: a log may be larger than
/// the memory. Bytes that are no UTF-8 become U+FFFD.
void _fromLastLine(File file, bool Function(String line) take) {
  final open = file.openSync();
  try {
    // The end of a line whose beginning is not read yet, last part first.
    final parts = <Uint8List>[];
    String line() {
      final bytes = BytesBuilder(copy: false);
      parts.reversed.forEach(bytes.add);
      parts.clear();
      return utf8.decode(bytes.takeBytes(), allowMalformed: true);
    }

    for (var from = open.lengthSync(); from > 0;) {
      final size = min(from, 64 * 1024);
      from -= size;
      open.setPositionSync(from);
      final block = open.readSync(size);
      var end = block.length;
      for (var i = end - 1; i >= 0; i--) {
        if (block[i] == 0x0A) {
          parts.add(Uint8List.sublistView(block, i + 1, end));
          end = i;
          if (!take(line())) {
            return;
          }
        }
      }
      parts.add(Uint8List.sublistView(block, 0, end));
    }
    take(line());
  } finally {
    open.closeSync();
  }
}

/// A rule value (`'required|email'`, a list, a [Rule], a [RuleBuilder]) as
/// strings in the rule DSL.
List<String> describeRules(Object value) => switch (value) {
  final String text => [
    for (final part in text.split('|'))
      if (part.isNotEmpty) part,
  ],
  final RuleBuilder builder => [for (final r in builder.toList()) _rule(r)],
  final Rule rule => [_rule(rule)],
  final Iterable<Object?> list => [
    for (final item in list)
      if (item != null) ...describeRules(item),
  ],
  _ => ['$value'],
};

String _rule(Rule rule) => rule.parameters.isEmpty
    ? rule.name
    : '${rule.name}:${rule.parameters.values.join(',')}';

/// The best sections of the guide for [query]; a word in a heading counts
/// three times. [locale] `id` adds the Indonesian pages.
///
/// A section that has every word of the query is a match, and the matches
/// are the answer. When no section has every word, the answer is the
/// sections that have the most telling words of it, each with the words it
/// lacks under `missing`: one word the guide does not use no longer turns
/// the answer into nothing. There a word tells more the fewer sections have
/// it; a section is left out when it has only words that every section has,
/// or tells less than half of what the best section tells.
List<Map<String, Object?>> searchGuide(
  String query, {
  int limit = 5,
  String locale = 'en',
}) {
  final words = query
      .toLowerCase()
      .split(RegExp(r'[^a-z0-9_:.]+'))
      .where((w) => w.length > 1)
      .toSet();
  if (words.isEmpty) {
    return const [];
  }
  // The sections that have a word of the query, with how often (a heading
  // three times), and the number of sections read.
  final sections =
      <({String page, String heading, String text, Map<String, int> counts})>[];
  var read = 0;
  for (final MapEntry(key: page, value: content) in guidePages.entries) {
    if (page.startsWith('id/') && locale != 'id') {
      continue;
    }
    var heading = page;
    final buffer = StringBuffer();
    void flush() {
      final text = buffer.toString().trim();
      buffer.clear();
      if (text.isEmpty) {
        return;
      }
      read++;
      final body = text.toLowerCase();
      final title = heading.toLowerCase();
      final counts = <String, int>{};
      for (final word in words) {
        final count =
            word.allMatches(body).length + 3 * word.allMatches(title).length;
        if (count > 0) {
          counts[word] = count;
        }
      }
      if (counts.isNotEmpty) {
        sections.add((
          page: page,
          heading: heading,
          text: text,
          counts: counts,
        ));
      }
    }

    var inCode = false;
    for (final line in const LineSplitter().convert(content)) {
      if (line.startsWith('```')) {
        inCode = !inCode;
      }
      if (!inCode && RegExp(r'^#{1,3} ').hasMatch(line)) {
        flush();
        heading = line.replaceFirst(RegExp(r'^#+ '), '');
        continue;
      }
      buffer.writeln(line);
    }
    flush();
  }
  int score(Map<String, int> counts) =>
      counts.values.fold(0, (sum, count) => sum + count);
  Map<String, Object?> hit(
    ({String page, String heading, String text, Map<String, int> counts})
    section, {
    List<String>? missing,
  }) => {
    'page': section.page,
    'section': section.heading,
    'text': _excerpt(section.text, section.counts),
    'missing': ?missing,
  };

  final complete = [
    for (final section in sections)
      if (section.counts.length == words.length) section,
  ]..sort((a, b) => score(b.counts).compareTo(score(a.counts)));
  if (complete.isNotEmpty) {
    return [for (final section in complete.take(limit)) hit(section)];
  }

  // No section has every word. What a word tells: 0 when every section has
  // it, close to 1 when one section has it.
  final holders = <String, int>{};
  for (final section in sections) {
    for (final word in section.counts.keys) {
      holders[word] = (holders[word] ?? 0) + 1;
    }
  }
  double tells(Map<String, int> counts) =>
      counts.keys.fold(0, (sum, word) => sum + 1 - holders[word]! / read);
  final partial =
      [
        for (final section in sections)
          (section: section, tells: tells(section.counts)),
      ]..sort((a, b) {
        final byTelling = b.tells.compareTo(a.tells);
        return byTelling != 0
            ? byTelling
            : score(b.section.counts).compareTo(score(a.section.counts));
      });
  if (partial.isEmpty || partial.first.tells <= 0) {
    return const [];
  }
  final least = partial.first.tells / 2;
  return [
    for (final entry in partial.where((e) => e.tells >= least).take(limit))
      hit(
        entry.section,
        missing: [
          for (final word in words)
            if (!entry.section.counts.containsKey(word)) word,
        ]..sort(),
      ),
  ];
}

/// At most [_excerptLength] characters of a section's [text]. A long section
/// is cut, and the cut shows what was asked for: when the word of the query
/// that the section has least often (in [counts]) first stands beyond the
/// start, the excerpt begins at the line of that word instead of at the top.
String _excerpt(String text, Map<String, int> counts) {
  if (text.length <= _excerptLength) {
    return text;
  }
  final lower = text.toLowerCase();
  // The word the section has least often; of two, the longer, then by name.
  final words = counts.keys.toList()
    ..sort((a, b) {
      final byCount = counts[a]!.compareTo(counts[b]!);
      if (byCount != 0) {
        return byCount;
      }
      final byLength = b.length.compareTo(a.length);
      return byLength != 0 ? byLength : a.compareTo(b);
    });
  var start = 0;
  for (final word in words) {
    final at = lower.indexOf(word);
    if (at < 0) {
      continue; // in the heading only
    }
    if (at + word.length > _excerptLength) {
      start = lower.lastIndexOf('\n', at) + 1;
    }
    break;
  }
  final end = start + _excerptLength < text.length
      ? start + _excerptLength
      : text.length;
  return '${start > 0 ? '[...]\n' : ''}${text.substring(start, end)}'
      '${end < text.length ? '\n[...]' : ''}';
}

const int _excerptLength = 4000;

/// `mcp:serve [--allow-write]`: a Model Context Protocol server on stdio
/// for AI coding agents (Claude Code, Cursor, ...), bound to this project.
///
/// stdout carries only protocol messages; application output (logs) goes to
/// stderr.
final class McpServeCommand extends DaravelCommand {
  /// The `dartisan mcp:serve` command.
  McpServeCommand(super.createApp) {
    argParser.addFlag(
      'allow-write',
      negatable: false,
      help:
          'Also offer run_command (make:*, migrate, test, ...); destructive '
          'commands stay refused in production.',
    );
    argParser.addMultiOption(
      'allow-command',
      splitCommas: false,
      valueHelp: 'name',
      help:
          'With --allow-write, also offer this command (a project command); '
          'repeat for more. Long-running commands, and in production the '
          'ones that change data, stay refused.',
    );
  }

  @override
  String get name => 'mcp:serve';

  @override
  String get description =>
      'Serve project context to AI agents over MCP (stdio).';

  @override
  Future<int> run() {
    final protocol = stdout;
    final allowWrite = argResults!['allow-write'] as bool;
    final allowed = (argResults!['allow-command'] as List<String>).toSet();
    if (allowed.isNotEmpty && !allowWrite) {
      usageException('--allow-command needs --allow-write.');
    }
    for (final name in allowed) {
      final command = runner?.commands[name];
      if (command == null || command.name != name) {
        usageException(
          '--allow-command=$name: no dartisan command has that name'
          '${command == null ? '' : ' (it is an alias of ${command.name})'}.',
        );
      }
      if (mcpNeverOffered.contains(name)) {
        usageException('--allow-command=$name: $name runs until stopped.');
      }
    }
    stderr.writeln('[mcp] Daravel MCP Server running on stdio (JSON-RPC 2.0).');
    stderr.writeln(
      '[mcp] Waiting for AI client messages (Cursor, Claude, Antigravity)...',
    );
    stderr.writeln('[mcp] (Press Ctrl+C to stop)');
    final buildLock = _holdBuildLock();
    return IOOverrides.runZoned(
      () => withApp((app) async {
        await McpServer(
          app,
          allowWrite: allowWrite,
          tools: mcpToolsOf(runner),
          runner: runner,
          allowedCommands: allowed,
        ).serve(stdin, protocol);
        return 0;
      }),
      stdout: () => stderr,
    ).whenComplete(() => _release(buildLock));
  }

  /// A shared lock (the launcher holds one too) on the build lock file the
  /// launcher names in [mcpBuildLockVariable], held while the server runs,
  /// so a later build keeps the build this server runs from even when the
  /// launcher has ended. Null without the variable or when the lock cannot
  /// be taken: the server starts all the same.
  RandomAccessFile? _holdBuildLock() {
    final path = runnerEnvironment(runner)[mcpBuildLockVariable];
    if (path == null || path.isEmpty) {
      return null;
    }
    RandomAccessFile? lock;
    try {
      lock = File(path).openSync();
      lock.lockSync(FileLock.shared);
      return lock;
    } on FileSystemException {
      _release(lock);
      return null;
    }
  }

  void _release(RandomAccessFile? lock) {
    try {
      lock?.closeSync();
    } on FileSystemException {
      // Released when the process ends.
    }
  }
}

/// The `daravel` entry `mcp:install` writes to `.mcp.json`: the
/// [mcpLauncherPath] launcher, which starts a compiled `dartisan`.
const Map<String, Object?> mcpServerEntry = {
  'command': 'dart',
  'args': [mcpLauncherPath],
};

/// The entry `mcp:install` wrote before the launcher. `dart run` compiles
/// the whole CLI and runs the build hooks on every start, past an MCP
/// client's connect timeout on Windows (#455), so `mcp:install` replaces it.
@visibleForTesting
const Map<String, Object?> mcpDartRunServerEntry = {
  'command': 'dart',
  'args': ['run', 'bin/dartisan.dart', 'mcp:serve'],
};

/// Where `mcp:install` writes [dartisanMcpLauncher] in a project.
@visibleForTesting
const String mcpLauncherPath = 'tool/dartisan_mcp.dart';

/// Whether the `.mcp.json` entry [entry] is [known], whatever the order of
/// its keys: compared as JSON, the form it has in the file.
bool _sameEntry(Object? entry, Map<String, Object?> known) =>
    entry is Map &&
    entry.length == known.length &&
    known.entries.every(
      (e) =>
          entry.containsKey(e.key) &&
          jsonEncode(entry[e.key]) == jsonEncode(e.value),
    );

/// The entry for a DDEV project: its packages are resolved inside the web
/// container, so the server runs there (`ddev dartisan`).
const Map<String, Object?> mcpDdevServerEntry = {
  'command': 'ddev',
  'args': ['dartisan', 'mcp:serve'],
};

/// `.ddev/commands/web/dartisan`: `ddev dartisan <command>` runs the
/// project's CLI in the web container.
const String ddevDartisanCommand = r"""#!/usr/bin/env bash

## Description: Run the project's dartisan (Daravel's artisan) in the web container
## Usage: dartisan [command] [arguments]
## Example: "ddev dartisan migrate" or "ddev dartisan route:list"

# The packages are resolved inside the container, so the project's CLI runs
# here, not with a dart on the host.
cd /var/www/html
exec dart run bin/dartisan.dart "$@"
""";

/// Whether [root] is a DDEV project (`.ddev/config.yaml`).
bool isDdevProject(String root) =>
    File(p.join(root, '.ddev', 'config.yaml')).existsSync();

/// The `.mcp.json` entry for the project at [root].
Map<String, Object?> mcpServerEntryFor(String root) =>
    isDdevProject(root) ? mcpDdevServerEntry : mcpServerEntry;

const String _guidelinesStart = '<!-- daravel:guidelines -->';
const String _guidelinesEnd = '<!-- /daravel:guidelines -->';

/// The Daravel section of the agent guidelines (`AGENTS.md`); [server] is
/// how the project's MCP server is started, null when it has none.
String agentGuidelines({String? server = 'dart $mcpLauncherPath'}) {
  final conventions = daravelConventions
      .replaceFirst(RegExp(r'^# .*\n\n'), '')
      .replaceAll(RegExp(r'^## ', multiLine: true), '### ');
  final tools = server == null
      ? '''
for Dart. Its guide is an MCP server, `https://mcp.daravel.dev/mcp`, and
Markdown, listed in https://daravel.dev/llms.txt. `dartisan mcp:install`
adds a server that also knows this project's routes, schema and models.'''
      : '''
for Dart. The `daravel` MCP server (`$server`)
answers with the application as it is: call `conventions` first, `routes`,
`models` and `schema` before changing code, `docs_search` for framework
APIs, and `db_query`, `read_logs` and `last_error` while debugging.''';
  return '''
$_guidelinesStart
## Daravel

This project uses Daravel $daravelVersion, a Laravel-style backend framework
$tools

$conventions$_guidelinesEnd
''';
}

/// Writes [section] ([agentGuidelines]) into [file]: in place of the
/// Daravel section when it has one, else at its end. Whether the file
/// changed.
bool _writeGuidelines(File file, String section) {
  final current = file.existsSync() ? file.readAsStringSync() : null;
  final String next;
  if (current == null) {
    next = '# Agent guidelines\n\n$section';
  } else {
    final start = current.indexOf(_guidelinesStart);
    final end = current.indexOf(_guidelinesEnd);
    next = start != -1 && end > start
        ? current.substring(0, start) +
              section.trimRight() +
              current.substring(end + _guidelinesEnd.length)
        : '${current.trimRight()}\n\n$section';
  }
  if (next == current) {
    return false;
  }
  file.writeAsStringSync(next);
  return true;
}

/// Writes the Daravel section of [root]`/AGENTS.md` for a project without
/// an MCP server (`dartisan new`); [installMcp] refreshes it with one.
@internal
void writeAgentGuidelines(String root) => _writeGuidelines(
  File(p.join(root, 'AGENTS.md')),
  agentGuidelines(server: null),
);

/// Registers the `daravel` MCP server in [root]`/.mcp.json` (other servers
/// are kept) and writes the Daravel section of [root]`/`[guidelines]
/// between markers, so running it again only refreshes that section.
///
/// The server starts through [mcpLauncherPath] ([dartisanMcpLauncher],
/// written when missing or with [force]), which runs a compiled `dartisan`
/// instead of `dart run`; an entry still at the earlier `dart run` default
/// ([mcpDartRunServerEntry]) is replaced.
///
/// In a DDEV project the server runs in the web container
/// (`ddev dartisan mcp:serve`, adding `.ddev/commands/web/dartisan` when
/// missing), and an existing entry still at a host default, which cannot
/// resolve the container's packages, is replaced. Returns the files it
/// changed.
List<String> installMcp(
  String root, {
  String guidelines = 'AGENTS.md',
  bool force = false,
}) {
  final changed = <String>[];
  final config = File(p.join(root, '.mcp.json'));
  final Map<String, Object?> json = config.existsSync()
      ? switch (jsonDecode(config.readAsStringSync())) {
          final Map<String, Object?> map => map,
          _ => throw const FormatException('.mcp.json is not a JSON object.'),
        }
      : {};
  final servers = switch (json['mcpServers']) {
    final Map<String, Object?> map => map,
    _ => <String, Object?>{},
  };
  final ddev = isDdevProject(root);
  final entry = mcpServerEntryFor(root);
  final existing = servers['daravel'];
  // Compared as JSON, the form it has in .mcp.json. An entry still at an
  // earlier default is replaced; a custom one is kept.
  final outdated = [
    mcpDartRunServerEntry,
    if (ddev) mcpServerEntry,
  ].any((old) => _sameEntry(existing, old));
  if (force || existing == null || outdated) {
    servers['daravel'] = entry;
    json['mcpServers'] = servers;
    config.writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(json)}\n',
    );
    changed.add(config.path);
  }

  if (ddev) {
    final command = File(p.join(root, '.ddev', 'commands', 'web', 'dartisan'));
    if (!command.existsSync()) {
      command
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(ddevDartisanCommand);
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['+x', command.path]);
      }
      changed.add(command.path);
    }
  } else {
    final launcher = File(p.join(root, mcpLauncherPath));
    final current = launcher.existsSync() ? launcher.readAsStringSync() : null;
    if (current == null || (force && current != dartisanMcpLauncher)) {
      launcher
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(dartisanMcpLauncher);
      changed.add(launcher.path);
    }
  }

  final file = File(p.join(root, guidelines));
  final server = ddev ? 'ddev dartisan mcp:serve' : 'dart $mcpLauncherPath';
  if (_writeGuidelines(file, agentGuidelines(server: server))) {
    changed.add(file.path);
  }
  return changed;
}

/// `mcp:install [--guidelines=AGENTS.md] [--force]`: registers the MCP
/// server for AI agents and writes their Daravel guidelines.
final class McpInstallCommand extends Command<int> {
  /// The `dartisan mcp:install` command.
  McpInstallCommand() {
    argParser
      ..addOption(
        'guidelines',
        defaultsTo: 'AGENTS.md',
        help: 'File for the agent guidelines (e.g. CLAUDE.md).',
      )
      ..addFlag(
        'force',
        negatable: false,
        help:
            'Replace an existing "daravel" entry in .mcp.json and '
            '$mcpLauncherPath.',
      )
      ..addFlag(
        'build',
        defaultsTo: true,
        help:
            'Compile the server once now, so an MCP client does not wait '
            'for the first build (--no-build: on its first start).',
      );
  }

  @override
  String get name => 'mcp:install';

  @override
  String get description =>
      'Register mcp:serve in .mcp.json and write agent guidelines.';

  @override
  Future<int> run() async {
    final root = ProjectPaths.locate().root;
    final changed = installMcp(
      root,
      guidelines: argResults!['guidelines'] as String,
      force: argResults!['force'] as bool,
    );
    for (final path in changed) {
      stdout.writeln('Wrote ${p.relative(path, from: root)}');
    }
    if (changed.isEmpty) {
      stdout.writeln('Already installed.');
    }
    final launcher = File(p.join(root, mcpLauncherPath));
    if (argResults!['build'] as bool &&
        !isDdevProject(root) &&
        launcher.existsSync()) {
      stdout.writeln(
        'Compiling the MCP server (dart $mcpLauncherPath --build)',
      );
      final process = await Process.start(
        dartExecutable(),
        [mcpLauncherPath, '--build'],
        workingDirectory: root,
        mode: ProcessStartMode.inheritStdio,
      );
      final code = await process.exitCode;
      if (code != 0) {
        stderr.writeln(
          'The build failed; the launcher builds again on its first start '
          'and serves with `dart run` until a build succeeds.',
        );
        return 1;
      }
    }
    return 0;
  }
}

/// `tool/dartisan_mcp.dart`, written by `mcp:install` ([mcpLauncherPath]):
/// starts `dartisan mcp:serve` from a binary `dart build cli` made of
/// `bin/dartisan.dart` in `.dart_tool/dartisan_mcp/`. When the code or
/// `pubspec.lock` is newer than that build, it serves the build at once
/// and makes a new one in the background for the next start; only the
/// first start waits for a build. It
/// imports `dart:io` only, so `dart` starts it in about a second, where
/// `dart run bin/dartisan.dart` takes minutes on Windows (#455).
@visibleForTesting
const String dartisanMcpLauncher = r"""
// Starts `dartisan mcp:serve` from a compiled binary. Written by
// `dartisan mcp:install`; `mcp:install --force` writes it again.
//
// `dart run bin/dartisan.dart` compiles the whole CLI and runs the build
// hooks on every start, which can take minutes (on Windows above all), past
// an MCP client's connect timeout. This script starts a binary that
// `dart build cli` made of bin/dartisan.dart in .dart_tool/dartisan_mcp/.
// It imports dart:io only, so `dart` starts it in about a second, on every
// operating system.
//
// When pubspec.yaml, pubspec.lock or a Dart file of the application changed
// since the last build started, that build still serves at once, since a
// build takes longer than a client waits, and a new one is made in the
// background (its output in .dart_tool/dartisan_mcp/build.log) for the next
// start. Only the first start, with no build at all, waits for one. One
// build runs at a time, however many clients start. A path dependency
// outside the project is not watched: after changing one, run
// `dart tool/dartisan_mcp.dart --build`.
//
//   dart tool/dartisan_mcp.dart            serve
//   dart tool/dartisan_mcp.dart --build    build now, and wait for it
//
// stdout is the JSON-RPC channel: build output goes to stderr.
import 'dart:io';

/// Directories whose Dart files are compiled into the server.
const List<String> sources = [
  'bin',
  'bootstrap',
  'config',
  'database',
  'lib',
  'routes',
];

/// Written last into a build's directory, holding the time the build
/// started (milliseconds since the epoch): a directory without it is a
/// build that failed, was cut short or is still being written.
const String completeMarker = '.complete';

/// Written into a build's directory before [completeMarker]. A launcher
/// serving the build and its server each hold a shared lock on it while
/// the server runs; a build removes an older one only when it gets an
/// exclusive lock.
const String lockName = '.lock';

/// Names [lockName] of the build to the server, which holds a shared lock
/// on it too once it has started: the build then stays while the server
/// runs, even when this launcher is ended without a chance to pass a
/// signal on.
const String lockVariable = 'DARTISAN_MCP_BUILD_LOCK';

/// Locked exclusive in .dart_tool/dartisan_mcp/ while a build runs, so
/// that one build runs at a time.
const String buildingName = '.building';

/// The output of the last build made in the background.
const String logName = 'build.log';

/// The flag of a build started in the background: it gives way to one
/// already running, and builds only when the last build is stale.
const String backgroundFlag = '--background';

/// A complete build held by this launcher: its executable, when it
/// started, and its [lockName] file, locked shared until it is closed (or
/// the launcher ends).
typedef Build = ({File binary, DateTime started, RandomAccessFile lock});

/// Where the launcher's own lines and a build's output go: stderr, or
/// [logName] for a build in the background, which has no stderr.
IOSink messages = stderr;

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent.path;
  final builds = Directory('$root/.dart_tool/dartisan_mcp');
  if (args.contains('--build')) {
    final code = await buildOnly(
      root,
      builds,
      background: args.contains(backgroundFlag),
    );
    await messages.flush();
    exit(code);
  }
  var latest = latestBuild(builds);
  if (latest == null) {
    // The first start: nothing to serve until a build is made.
    latest = await firstBuild(root, builds);
  } else if (isStale(root, latest.started)) {
    // A build takes longer than an MCP client waits for its server: this
    // one serves now, the next start the new one.
    stderr.writeln(
      '[dartisan_mcp] the code changed since this build; serving it while '
      'a new one is built in the background '
      '(.dart_tool/dartisan_mcp/$logName).',
    );
    await startBackgroundBuild(root);
  }
  final serveArgs = ['mcp:serve', ...args];
  if (latest == null) {
    exit(await serveWithDartRun(root, serveArgs));
  }
  final process = await Process.start(
    latest.binary.path,
    serveArgs,
    workingDirectory: root,
    environment: {lockVariable: latest.lock.path},
    mode: ProcessStartMode.inheritStdio,
  );
  forwardSignals(process);
  final code = await process.exitCode;
  latest.lock.closeSync();
  exit(code);
}

/// `--build`: builds now and returns the exit code. A build asked for in
/// the [background] gives way to one already running and builds only when
/// the last build is stale; otherwise it waits for one already running,
/// then builds.
Future<int> buildOnly(
  String root,
  Directory builds, {
  required bool background,
}) async {
  final guard = takeBuildGuard(builds, wait: !background);
  if (guard == null && background) {
    try {
      // Appended: the build running may be writing the log.
      File('${builds.path}/$logName').writeAsStringSync(
        '[dartisan_mcp] a build is already running; '
        'another was not needed.\n',
        mode: FileMode.append,
      );
    } on FileSystemException {
      // Nowhere to say it.
    }
    return 0;
  }
  try {
    if (background) {
      messages = File('${builds.path}/$logName').openWrite();
      // Let go at once: on POSIX a process does not conflict with its own
      // locks, so the cleanup of the build must not see it as held.
      final latest = latestBuild(builds)?..lock.closeSync();
      if (latest != null && !isStale(root, latest.started)) {
        messages.writeln('[dartisan_mcp] the last build is up to date.');
        return 0;
      }
    }
    final built = await build(root, builds);
    built?.lock.closeSync();
    messages.writeln(
      built == null ? '[dartisan_mcp] build failed.' : '[dartisan_mcp] built.',
    );
    return built == null ? 1 : 0;
  } finally {
    guard?.closeSync();
  }
}

/// The first build, when there is none: one that another launcher is
/// making is waited for rather than made again. Null when it fails.
Future<Build?> firstBuild(String root, Directory builds) async {
  final guard = takeBuildGuard(builds, wait: true);
  try {
    return latestBuild(builds) ?? await build(root, builds);
  } finally {
    guard?.closeSync();
  }
}

/// The [buildingName] file of [builds], locked exclusive: waiting for a
/// build running when [wait], else null when one runs. Null as well when
/// it cannot be locked at all.
RandomAccessFile? takeBuildGuard(Directory builds, {required bool wait}) {
  RandomAccessFile? file;
  try {
    builds.createSync(recursive: true);
    file = File('${builds.path}/$buildingName').openSync(mode: FileMode.append);
    file.lockSync(wait ? FileLock.blockingExclusive : FileLock.exclusive);
    return file;
  } on FileSystemException {
    try {
      file?.closeSync();
    } on FileSystemException {
      // Closed anyway.
    }
    return null;
  }
}

/// Starts `--build` in the background, detached: it goes on after this
/// launcher and its server end.
Future<void> startBackgroundBuild(String root) async {
  try {
    await Process.start(
      Platform.resolvedExecutable,
      [Platform.script.toFilePath(), '--build', backgroundFlag],
      workingDirectory: root,
      mode: ProcessStartMode.detached,
    );
  } on ProcessException catch (error) {
    stderr.writeln('[dartisan_mcp] cannot start a build: ${error.message}');
  }
}

/// Passes Ctrl+C (and on POSIX `SIGTERM`) on to the server; on Windows that
/// ends the server rather than interrupting it. The server also ends when
/// its client closes stdin.
void forwardSignals(Process process) {
  final signals = Platform.isWindows
      ? [ProcessSignal.sigint]
      : [ProcessSignal.sigint, ProcessSignal.sigterm];
  for (final signal in signals) {
    signal.watch().listen((_) => process.kill(signal));
  }
}

/// Serves with `dart run` when no build ever succeeded. `dart run` writes
/// its own progress to stdout before the server starts: until the first
/// line that is a JSON-RPC message, stdout lines go to stderr.
Future<int> serveWithDartRun(String root, List<String> serveArgs) async {
  final process = await Process.start(Platform.resolvedExecutable, [
    'run',
    'bin/dartisan.dart',
    ...serveArgs,
  ], workingDirectory: root);
  forwardSignals(process);
  stdin.listen(process.stdin.add, onDone: process.stdin.close);
  process.stderr.listen(stderr.add);
  var passing = false;
  final pending = <int>[];
  final copied = process.stdout.forEach((chunk) {
    if (passing) {
      stdout.add(chunk);
      return;
    }
    pending.addAll(chunk);
    var end = pending.indexOf(10);
    while (!passing && end >= 0) {
      final line = pending.sublist(0, end + 1);
      if (startsMessage(line)) {
        passing = true;
        stdout.add(pending);
        pending.clear();
      } else {
        stderr.add(line);
        pending.removeRange(0, end + 1);
        end = pending.indexOf(10);
      }
    }
  });
  final code = await process.exitCode;
  await copied;
  if (pending.isNotEmpty) {
    (passing ? stdout : stderr).add(pending);
  }
  await stdout.flush();
  return code;
}

/// Whether [line] starts with `{` after white space: a JSON-RPC message.
bool startsMessage(List<int> line) {
  for (final byte in line) {
    if (byte == 0x20 || byte == 0x09 || byte == 0x0d || byte == 0x0a) {
      continue;
    }
    return byte == 0x7b;
  }
  return false;
}

/// The newest complete build in [builds] that this launcher could hold,
/// if any. A build another launcher is removing is passed over.
Build? latestBuild(Directory builds) {
  final List<String> names;
  try {
    if (!builds.existsSync()) {
      return null;
    }
    names = [
      for (final dir in builds.listSync().whereType<Directory>())
        if (nameOf(dir).startsWith('build-')) nameOf(dir),
    ]..sort();
  } on FileSystemException {
    return null;
  }
  for (final name in names.reversed) {
    final found = holdBuild('${builds.path}/$name');
    if (found != null) {
      return found;
    }
  }
  return null;
}

/// The build in [output], held with a shared lock on its [lockName] file,
/// when it is complete and no launcher is removing it.
Build? holdBuild(String output) {
  if (startedAt(output) == null) {
    return null;
  }
  RandomAccessFile? lock;
  try {
    // Assigned before it is locked, so it is closed when the lock fails.
    lock = File('$output/$lockName').openSync();
    lock.lockSync(FileLock.shared);
    // Looked at again: it may have been unmarked before the lock was taken.
    final started = startedAt(output);
    if (started != null) {
      return (binary: executableIn(output), started: started, lock: lock);
    }
  } on FileSystemException {
    // Being removed by another launcher.
  }
  try {
    lock?.closeSync();
  } on FileSystemException {
    // Closed anyway.
  }
  return null;
}

/// When the build in [output] started, if it is complete: its marker,
/// written last, and its executable are there. Null as well when either
/// cannot be read: another launcher may be removing it.
DateTime? startedAt(String output) {
  try {
    if (!executableIn(output).existsSync()) {
      return null;
    }
    final marker = File('$output/$completeMarker').readAsStringSync();
    final started = int.tryParse(marker.trim());
    // Past what a DateTime holds: not a marker a build wrote.
    if (started == null ||
        started < -8640000000000000 ||
        started > 8640000000000000) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(started);
  } on FileSystemException {
    return null;
  }
}

/// The last segment of [dir]'s path, whatever its separators.
String nameOf(Directory dir) =>
    dir.uri.pathSegments.lastWhere((segment) => segment.isNotEmpty);

/// The `dartisan` executable `dart build cli` writes under [output].
File executableIn(String output) =>
    File('$output/bundle/bin/dartisan${Platform.isWindows ? '.exe' : ''}');

/// Whether pubspec.yaml, pubspec.lock or a Dart file of [sources] changed
/// since a build that started at [started]: a file saved while it ran
/// counts too. Each directory is listed on its own, and all of them are,
/// even once a change is found, so that one that cannot be listed is
/// named on stderr ([unscanned]) and the others still count. Until a
/// change is found, the Dart files of each are looked at as well, and a
/// directory with one that cannot be is named once, not each file. A
/// directory gone by its turn is skipped, as one the project does not
/// have.
bool isStale(String root, DateTime started) {
  var stale = false;
  bool changed(File file) => !file.lastModifiedSync().isBefore(started);
  for (final name in ['pubspec.lock', 'pubspec.yaml']) {
    final file = File('$root/$name');
    try {
      if (file.existsSync() && changed(file)) {
        stale = true;
      }
    } on FileSystemException catch (error) {
      unscanned(file.path, error);
    }
  }
  final pending = [for (final name in sources) Directory('$root/$name')];
  while (pending.isNotEmpty) {
    final dir = pending.removeLast();
    final List<FileSystemEntity> entries;
    try {
      if (!dir.existsSync()) {
        continue;
      }
      entries = dir.listSync(followLinks: false);
    } on FileSystemException catch (error) {
      unscanned(dir.path, error);
      continue;
    }
    FileSystemException? unread;
    for (final entry in entries) {
      if (entry is Directory) {
        pending.add(entry);
      } else if (entry is File && entry.path.endsWith('.dart')) {
        try {
          if (!stale && changed(entry)) {
            stale = true;
          }
        } on FileSystemException catch (error) {
          unread ??= error;
        }
      }
    }
    if (unread != null) {
      unscanned(dir.path, unread);
    }
  }
  return stale;
}

/// Says on stderr that [path] could not be looked at for changes.
void unscanned(String path, FileSystemException error) {
  // Trimmed: on Windows the system's message ends in a line break.
  final reason = (error.osError?.message ?? error.message).trim();
  messages.writeln(
    '[dartisan_mcp] cannot scan $path: $reason; '
    'changes there do not trigger a rebuild',
  );
}

/// Builds bin/dartisan.dart into a new directory of [builds] and returns it
/// held; null when it fails, and the directory is removed. A complete build
/// then removes the older builds ([removeOlder]).
Future<Build?> build(String root, Directory builds) async {
  final started = DateTime.now();
  // The time first, so names sort as the builds started; the process after
  // it, so two launchers in the same millisecond do not share a directory.
  final time = started.millisecondsSinceEpoch.toString().padLeft(16, '0');
  final own = 'build-$time-${pid.toString().padLeft(10, '0')}';
  final output = '${builds.path}/$own';
  messages.writeln('[dartisan_mcp] dart build cli -t bin/dartisan.dart ...');
  final process = await Process.start(Platform.resolvedExecutable, [
    'build',
    'cli',
    '-t',
    'bin/dartisan.dart',
    '-o',
    output,
  ], workingDirectory: root);
  await Future.wait([
    process.stdout.forEach(messages.add),
    process.stderr.forEach(messages.add),
  ]);
  final ok = await process.exitCode == 0 && executableIn(output).existsSync();
  final built = ok ? markComplete(output, started) : null;
  if (built == null) {
    try {
      Directory(output).deleteSync(recursive: true);
    } on FileSystemException {
      // Removed with the abandoned ones later.
    }
    return null;
  }
  removeOlder(builds, own, started);
  return built;
}

/// Marks the build in [output] complete and holds it: its [lockName] file,
/// locked shared before [completeMarker] (holding [started]) is written, so
/// no other launcher's cleanup removes it once it is marked.
Build? markComplete(String output, DateTime started) {
  RandomAccessFile? lock;
  try {
    lock = File('$output/$lockName').openSync(mode: FileMode.append);
    lock.lockSync(FileLock.shared);
    File('$output/$completeMarker')
        .writeAsStringSync('${started.millisecondsSinceEpoch}');
    return (binary: executableIn(output), started: started, lock: lock);
  } on FileSystemException catch (error) {
    messages.writeln('[dartisan_mcp] $error');
    lock?.closeSync();
    return null;
  }
}

/// Removes the directories of [builds] older than [own], a build that
/// started at [started]: a complete one unless a running server holds it
/// ([removeUnused]), one without the marker once it is an hour old (a
/// build cut short; a younger one may still be written). A newer one is
/// never removed. Whatever fails is left: another launcher is removing it,
/// or the next build will.
void removeOlder(Directory builds, String own, DateTime started) {
  final abandoned = started.subtract(const Duration(hours: 1));
  final List<Directory> dirs;
  try {
    dirs = builds.listSync().whereType<Directory>().toList();
  } on FileSystemException {
    return;
  }
  for (final dir in dirs) {
    final name = nameOf(dir);
    if (!name.startsWith('build-') || name.compareTo(own) >= 0) {
      continue;
    }
    try {
      if (File('${dir.path}/$completeMarker').existsSync()) {
        removeUnused(dir);
      } else if (dir.statSync().modified.isBefore(abandoned)) {
        dir.deleteSync(recursive: true);
      }
    } on FileSystemException {
      // In use, or removed by another launcher meanwhile.
    }
  }
}

/// Removes the complete build [dir] when an exclusive lock on its
/// [lockName] file can be taken, that is when no launcher or server holds
/// it; throws a [FileSystemException] otherwise. Its marker goes first,
/// so no launcher picks it while the rest is removed.
void removeUnused(Directory dir) {
  final lock = File('${dir.path}/$lockName').openSync(mode: FileMode.append);
  try {
    lock.lockSync(FileLock.exclusive);
    File('${dir.path}/$completeMarker').deleteSync();
  } finally {
    lock.closeSync();
  }
  dir.deleteSync(recursive: true);
}
""";
