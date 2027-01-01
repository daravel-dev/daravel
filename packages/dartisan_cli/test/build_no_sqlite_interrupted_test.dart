import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/src/project_commands.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// Tells each line that a build prints.
final class _Lines implements Stdout {
  _Lines(this.onLine);

  final void Function(String line) onLine;

  @override
  void writeln([Object? object = '']) => onLine('$object');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `dartisan build --no-sqlite` writes into the project's pubspec.yaml while
/// it compiles: what becomes of the file when something comes between.
void main() {
  const pubspec = 'name: app\nenvironment:\n  sdk: ^3.14.0\n';
  late Directory root;
  late File file;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_interrupted');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    file = File(p.join(root.path, 'pubspec.yaml'))..writeAsStringSync(pubspec);
  });
  tearDown(() => deleteTempDirectory(root));

  test('a dependency added while it compiles stays', () {
    final restore = useSystemSqlite(root.path);
    file.writeAsStringSync(
      file.readAsStringSync().replaceFirst(
        'environment:',
        'dependencies:\n  crypto: any\nenvironment:',
      ),
    );
    restore();
    expect(
      file.readAsStringSync(),
      'name: app\ndependencies:\n  crypto: any\n'
      'environment:\n  sdk: ^3.14.0\n',
    );
  });

  for (final (what, kept) in [
    ('line ends of Windows', (String text) => text),
    ('no line end at the end', (String text) => text.trimRight()),
  ]) {
    test('the section goes also from a file saved with $what', () {
      final restore = useSystemSqlite(root.path);
      file.writeAsStringSync(
        kept(
          file
              .readAsStringSync()
              .replaceFirst('name: app', 'name: renamed')
              .replaceAll('\n', '\r\n'),
        ),
      );
      restore();
      expect(
        file.readAsStringSync(),
        pubspec
            .replaceFirst('name: app', 'name: renamed')
            .replaceAll('\n', '\r\n'),
      );
    });
  }

  test('the compiler has ended before the pubspec is given back', () async {
    final script = File(p.join(root.path, 'compiler.dart'))
      ..writeAsStringSync('''
import 'dart:async';
void main() {
  print('compiling');
  Timer(const Duration(minutes: 2), () {});
}
''');
    final compiler = await Process.start(Platform.resolvedExecutable, [
      script.path,
    ]);
    addTearDown(() => compiler.kill(ProcessSignal.sigkill));
    unawaited(compiler.stderr.drain<void>());
    await compiler.stdout.first;
    var ended = false;
    unawaited(compiler.exitCode.then((_) => ended = true));
    bool? endedBefore;
    await endBuild(compiler, () => endedBefore = ended);
    expect(endedBefore, isTrue);
    // Without one that runs, the file is given back at once.
    var restored = false;
    unawaited(endBuild(null, () => restored = true));
    expect(restored, isTrue);
  });

  test('a pubspec that no longer has the section is left as it is', () {
    final restore = useSystemSqlite(root.path);
    file.writeAsStringSync('name: other\n');
    restore();
    expect(file.readAsStringSync(), 'name: other\n');
  });

  test('the next build --no-sqlite takes out what a killed one left', () {
    useSystemSqlite(root.path); // Killed: nobody restores.
    final restore = useSystemSqlite(root.path);
    expect(systemSqliteConfigured(root.path), isTrue);
    restore();
    expect(file.readAsStringSync(), pubspec);
  });

  test('and a build with SQLite does so before it compiles', () async {
    useSystemSqlite(root.path);
    String? compiledWith;
    final runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(
        BuildCommand.withCompiler((arguments, project) async {
          compiledWith = file.readAsStringSync();
          return 3; // Far enough.
        }),
      );
    final code = await IOOverrides.runZoned(
      () => runner.run(['build']),
      getCurrentDirectory: () => root,
    );
    expect(code, 3);
    expect(compiledWith, pubspec);
  });

  group('beside another build of the project', () {
    /// Another process that has the lock of a build, until it is told to go.
    Future<Process> other(FileLock kind) async {
      final script = File(p.join(root.path, 'other.dart'))
        ..writeAsStringSync('''
import 'dart:io';
void main(List<String> arguments) {
  Directory('.dart_tool').createSync();
  final file = File('.dart_tool/dartisan_build.lock')
      .openSync(mode: FileMode.append)
    ..lockSync(${kind == FileLock.shared ? 'FileLock.shared' : 'FileLock.exclusive'});
  stdout.writeln('has it');
  stdin.readLineSync();
  file.closeSync();
}
''');
      final process = await Process.start(Platform.resolvedExecutable, [
        script.path,
      ], workingDirectory: root.path);
      addTearDown(() async {
        process.kill();
        await process.exitCode;
      });
      await process.stdout.transform(utf8.decoder).first;
      return process;
    }

    /// Runs `build` with [arguments]; [compiles] completes when it compiles.
    Future<int?> build(List<String> arguments, Completer<void> compiles) =>
        IOOverrides.runZoned(
          () =>
              (CommandRunner<int>('dartisan', 'test')..addCommand(
                    BuildCommand.withCompiler((_, _) async {
                      compiles.complete();
                      return 3; // Far enough.
                    }),
                  ))
                  .run(['build', ...arguments]),
          getCurrentDirectory: () => root,
        );

    for (final (arguments, kind) in [
      (['--no-sqlite', '--force'], FileLock.exclusive),
      (['--no-sqlite', '--force'], FileLock.shared),
      (<String>[], FileLock.exclusive),
    ]) {
      final theirs = kind == FileLock.shared ? 'with' : 'without';
      test('${arguments.isEmpty ? 'one with' : 'one without'} SQLite waits '
          'until the one $theirs it has ended', () async {
        final process = await other(kind);
        final compiles = Completer<void>();
        final code = build(arguments, compiles);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(compiles.isCompleted, isFalse);
        expect(file.readAsStringSync(), pubspec);
        process.stdin.writeln();
        expect(await code.timeout(const Duration(seconds: 20)), 3);
        expect(compiles.isCompleted, isTrue);
        expect(file.readAsStringSync(), pubspec);
      });
    }

    test('two that keep SQLite do not wait', () async {
      await other(FileLock.shared);
      expect(
        await build([], Completer()).timeout(const Duration(seconds: 20)),
        3,
      );
    });

    test('one that gets no lock says so, and builds', () async {
      // In place of the file, as nobody can open it.
      Directory(p.join(root.path, '.dart_tool', 'dartisan_build.lock'))
          .createSync(recursive: true);
      final said = <String>[];
      final code = await IOOverrides.runZoned(
        () => build(['--no-sqlite', '--force'], Completer()),
        stderr: () => _Lines(said.add),
      );
      expect(code, 3);
      expect(said, [allOf(contains('dartisan_build.lock'), contains('lock'))]);
    });

    test('the next one has the lock again', () async {
      for (var i = 0; i < 2; i++) {
        final code = build(['--no-sqlite', '--force'], Completer());
        expect(await code.timeout(const Duration(seconds: 20)), 3);
      }
    });
  });

  test('a section that the project wrote itself stays', () {
    final own = '$pubspec\n$systemSqliteHooks';
    file.writeAsStringSync(own);
    useSystemSqlite(root.path)();
    expect(file.readAsStringSync(), own);
  });

  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    test(
      '$signal ends the build and leaves the pubspec as it was',
      () async {
        final script = File(p.join(root.path, 'build.dart'))
          ..writeAsStringSync('''
import 'dart:async';
import 'dart:io';
import 'package:args/command_runner.dart';
import 'package:dartisan_cli/src/project_commands.dart';

Future<void> main() => (CommandRunner<int>('dartisan', 'test')..addCommand(
  BuildCommand.withCompiler((arguments, project) {
    print('compiling');
    return Completer<int>().future;
  }),
)).run(['build', '--no-sqlite', '--force']);
''');
        final packages = p.normalize(
          p.absolute('..', '..', '.dart_tool', 'package_config.json'),
        );
        final process = await Process.start(Platform.resolvedExecutable, [
          '--packages=$packages',
          script.path,
        ], workingDirectory: root.path);
        addTearDown(() => process.kill(ProcessSignal.sigkill));
        final errors = process.stderr.transform(utf8.decoder).join();
        final lines = process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter());
        if (!await lines.contains('compiling')) {
          fail(await errors);
        }
        expect(file.readAsStringSync(), contains('source: system'));
        process.kill(signal);
        expect(await process.exitCode, 128 + signal.signalNumber);
        expect(file.readAsStringSync(), pubspec);
      },
      // The program is compiled first.
      timeout: const Timeout(Duration(minutes: 2)),
      skip: Platform.isWindows ? 'Windows sends no signal to a process.' : null,
    );
  }
}
