import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart'
    show Application, commandFailureReport, daravelVersion;
import 'package:path/path.dart' as p;

import 'check_command.dart';
import 'console/console.dart';
import 'console/nudges.dart';
import 'console/runner_console.dart';
import 'e2e.dart';
import 'generator.dart';
import 'make_commands.dart';
import 'model_sync_entry.dart';
import 'new_project.dart';
import 'project_commands.dart';
import 'request_sync.dart';
import 'upgrade_command.dart';

/// Global `dartisan` (`dart pub global activate dartisan_cli`).
///
/// Outside a project it offers `new` and `key:generate --show`. Inside a
/// project every command is delegated to the project's `bin/dartisan.dart`,
/// so the project's own framework version runs (like `composer` vs
/// `artisan`; BLUEPRINT_V2 §8.1). The commands that only rewrite sources
/// ([runsFromSource]: `request:sync`, `model:sync`, `make:*`) run in the
/// project's own `dartisan_cli` instead, without compiling the
/// application: they are what brings a project that does not compile back
/// to one that does.
final class GlobalDartisanRunner extends CommandRunner<int>
    with DartisanConsole {
  /// The commands that work outside a project, such as `new`; [console]
  /// replaces the detected one (tests).
  GlobalDartisanRunner({
    Console? console,
    Nudges Function(Console console)? nudges,
  }) : super('dartisan', 'Daravel command-line interface (global).') {
    argParser.addFlag(
      'version',
      abbr: 'V',
      negatable: false,
      help: 'Display this application version.',
    );
    addCommand(NewCommand());
    addCommand(KeyGenerateCommand());
    addCommand(MakeModelCommand());
    addCommand(StubPublishCommand());
    addCommand(RequestSyncCommand());
    // Without the application: it reports code that does not compile.
    addCommand(CheckCommand());
    // Runs model:sync's program in the project (never --boot here: that
    // goes to the project's bin/dartisan.dart); no application is built.
    addCommand(ModelSyncCommand(_noApplication));
    addCommand(UpgradeCommand());
    addCommand(SelfUpdateCommand());
    setUpConsole(console: console, nudges: nudges);
  }

  @override
  Future<int?> runCommand(ArgResults topLevelResults) async {
    if (topLevelResults['version'] == true) {
      stdout.writeln('Dartisan CLI $daravelVersion');
      return 0;
    }
    return super.runCommand(topLevelResults);
  }

  /// Whether [args] run in the project's CLI rather than the global one:
  /// inside a project everything is delegated, including `dartisan`,
  /// `dartisan --help` and `dartisan <cmd> --help` (like `php artisan`),
  /// except creating a project (`new`) and upgrading (`upgrade`,
  /// `self-update`), which also work for projects whose CLI predates them.
  static bool delegates(List<String> args, {required bool inProject}) {
    if (!inProject) {
      return false;
    }
    final command = _command(args);
    return !_globalOnly.contains(command) &&
        !runsFromSource(args, inProject: true);
  }

  /// Whether [args] name a command that only reads and writes the
  /// project's sources (`request:sync`): inside a project it runs in the
  /// project's own `dartisan_cli` (`dart run dartisan_cli:dartisan`), so
  /// the project's framework version writes the code, and the application
  /// is not compiled. A request typed `FormRequest<StoreNoteRequestInput>`
  /// before `StoreNoteRequestInput` exists stops every command of the
  /// project's `bin/dartisan.dart` from compiling, the one that writes the
  /// type included.
  ///
  /// `model:sync` is one too (#329): it reads the models from their
  /// sources and the schema through a program that compiles only the
  /// framework, the CLI and the database drivers; `model:sync --boot`
  /// reads through the application, in its `bin/dartisan.dart`. `check`
  /// is one because it reports code that does not compile.
  ///
  /// So are the generators (`make:*`, `stub:publish`): they write files
  /// from templates and add registry entries, and need no application.
  /// `dart run bin/dartisan.dart` compiles the framework and the CLI with
  /// it each time (14 seconds for a `make:event`), while `dart run
  /// dartisan_cli:dartisan` keeps a compiled copy of the CLI (1 second).
  static bool runsFromSource(List<String> args, {required bool inProject}) {
    if (!inProject) {
      return false;
    }
    final command = _command(args);
    if (command == 'model:sync') {
      return !args.contains('--boot');
    }
    return _fromSource.contains(command) || _generators.contains(command);
  }

  /// The command that [args] name: `--no-color` and `--ansi` may stand before
  /// it.
  static String? _command(List<String> args) {
    Iterable<String> named(Iterable<String> args) =>
        args.skipWhile((arg) => arg.startsWith('-'));
    final names = named(args);
    final first = names.firstOrNull;
    return first == 'help' ? named(names.skip(1)).firstOrNull ?? first : first;
  }

  static const Set<String> _globalOnly = {'new', 'upgrade', 'self-update'};
  static const Set<String> _fromSource = {'request:sync', 'check'};
  static final Set<String> _generators = {
    for (final command in _makeCommands()) command.name,
  };

  static List<Command<int>> _makeCommands() => [
    MakeModelCommand(),
    MakeMigrationCommand(),
    MakeSeederCommand(),
    MakeFactoryCommand(),
    MakeControllerCommand(),
    MakeRequestCommand(),
    MakeMiddlewareCommand(),
    MakeJobCommand(),
    MakeE2eCommand(),
    ...extraMakeCommands(),
  ];

  /// Set in the environment of the project's `dartisan_cli` that runs a
  /// [runsFromSource] command, so it runs the command instead of handing
  /// it on again.
  static const String inProjectPackage = 'DARTISAN_IN_PROJECT_PACKAGE';

  /// Delegates to the project CLI (see [delegates]) when the current
  /// directory belongs to a Daravel project.
  ///
  /// [environment] replaces the process environment and [directory] the
  /// current one, where the project is looked for (tests).
  Future<int> execute(
    List<String> args, {
    Map<String, String>? environment,
    String? directory,
  }) async {
    final project = _projectCli(directory);
    final command = _command(args) ?? '';
    if (project != null &&
        delegates(args, inProject: true) &&
        command == 'model:sync') {
      return _modelSyncBooted(project, args);
    }
    if (project != null && delegates(args, inProject: true)) {
      final process = await Process.start(
        dartExecutable(),
        ['run', p.join('bin', 'dartisan.dart'), ...args],
        workingDirectory: project,
        mode: ProcessStartMode.inheritStdio,
      );
      final code = await process.exitCode;
      if (code == _doesNotCompile && command.startsWith('migrate')) {
        stderr.writeln(_migrateDoesNotCompile(command));
      }
      return code;
    }
    final env = environment ?? Platform.environment;
    if (project != null &&
        runsFromSource(args, inProject: true) &&
        env[inProjectPackage] != '1') {
      // The project's dartisan_cli, as its pubspec.lock resolves it: only
      // the CLI and the framework compile, never the application. A
      // project on a dartisan_cli older than this hands the command to
      // its bin/dartisan.dart, as before.
      final process = await Process.start(
        dartExecutable(),
        ['run', 'dartisan_cli:dartisan', ...args],
        workingDirectory: project,
        environment: {inProjectPackage: '1'},
        mode: ProcessStartMode.inheritStdio,
      );
      return process.exitCode;
    }
    if (project != null && _generators.contains(command)) {
      // Not among the commands outside a project, where they cannot run.
      for (final generator in _makeCommands()) {
        if (!commands.containsKey(generator.name)) {
          addCommand(generator);
        }
      }
    }
    try {
      return await run(args) ?? 0;
    } on UsageException catch (error) {
      stderr.writeln(error);
      return 64;
    } catch (error, stackTrace) {
      // A generator's or source command's refusal, as the project's
      // bin/dartisan.dart says it.
      final report =
          _generators.contains(command) ||
              _fromSource.contains(command) ||
              command == 'model:sync' ||
              command == 'key:generate'
          ? commandFailureReport(error, stackTrace, args, environment: env)
          : null;
      if (report == null) {
        rethrow;
      }
      stderr.writeln(report);
      return 1;
    }
  }

  /// `model:sync --boot` in the project's `bin/dartisan.dart`, its output
  /// passed on; when the application does not compile because of lines
  /// `model:sync` wrote, says so and how to get out.
  static Future<int> _modelSyncBooted(String project, List<String> args) async {
    final process = await Process.start(dartExecutable(), [
      'run',
      p.join('bin', 'dartisan.dart'),
      ...args,
    ], workingDirectory: project);
    final seen = StringBuffer();
    await Future.wait([
      process.stdout.forEach((bytes) {
        stdout.add(bytes);
        seen.write(utf8.decode(bytes, allowMalformed: true));
      }),
      process.stderr.forEach((bytes) {
        stderr.add(bytes);
        seen.write(utf8.decode(bytes, allowMalformed: true));
      }),
    ]);
    final code = await process.exitCode;
    if (code != 0) {
      bootFailureHints(seen.toString(), project).forEach(stderr.writeln);
    }
    return code;
  }

  /// What `dart run` exits with when the program does not compile.
  static const int _doesNotCompile = 254;

  /// The way out of code written before its first migration: the accessors
  /// it uses are written from the tables, and the tables by a [command]
  /// that compiles that code.
  static String _migrateDoesNotCompile(String command) =>
      '''

$command compiles the whole application, and it does not compile (the errors are above).
If they name accessors of a model that `dartisan model:sync` has yet to write, the tables have to come first:
  1. Comment out what leads to that code: its routes in routes/ and its entries in bootstrap/, with their imports.
  2. dartisan $command
  3. dartisan model:sync (it does not compile the application)
  4. Put the lines back.''';

  static String? _projectCli([String? directory]) {
    try {
      final root = ProjectPaths.locate(directory).root;
      return File(p.join(root, 'bin', 'dartisan.dart')).existsSync()
          ? root
          : null;
    } on StateError {
      return null;
    }
  }
}

/// The application of a global command that never builds one.
Application _noApplication() => throw StateError(
  'The global dartisan builds no application; model:sync --boot runs in '
  "the project's bin/dartisan.dart.",
);
