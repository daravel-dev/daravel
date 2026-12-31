import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/src/project_commands.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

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
  tearDown(() => root.deleteSync(recursive: true));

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
      skip: Platform.isWindows ? 'Windows sends no signal to a process.' : null,
    );
  }
}
