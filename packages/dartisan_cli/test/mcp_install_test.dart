import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart' show daravelVersion;
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/runner_environment.dart'
    show mcpBuildLockVariable;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

void main() {
  late Directory root;

  // Resolved, as the launcher sees it: on macOS the temporary directory
  // is under /var, a link to /private/var.
  setUp(
    () => root = Directory(
      Directory.systemTemp
          .createTempSync('mcp_install_')
          .resolveSymbolicLinksSync(),
    ),
  );
  tearDown(() => deleteTempDirectory(root));

  File file(String name) => File(p.join(root.path, name));

  test('writes .mcp.json, the launcher and AGENTS.md; a second run changes '
      'nothing', () {
    final changed = installMcp(root.path);
    expect(changed.map(p.basename), [
      '.mcp.json',
      'dartisan_mcp.dart',
      'AGENTS.md',
    ]);
    expect(jsonDecode(file('.mcp.json').readAsStringSync()), {
      'mcpServers': {
        'daravel': {
          'command': 'dart',
          'args': ['tool/dartisan_mcp.dart'],
        },
      },
    });
    expect(file(mcpLauncherPath).readAsStringSync(), dartisanMcpLauncher);
    final guide = file('AGENTS.md').readAsStringSync();
    expect(guide, startsWith('# Agent guidelines'));
    expect(guide, contains('Daravel $daravelVersion'));
    expect(guide, contains('(`dart tool/dartisan_mcp.dart`)'));
    expect(guide, contains('### Models'));
    expect(guide, isNot(contains('# Daravel conventions')));
    expect(installMcp(root.path), isEmpty);
  });

  test('the earlier `dart run` entry is replaced, a custom one kept', () {
    file('.mcp.json').writeAsStringSync(
      jsonEncode({
        'mcpServers': {'daravel': mcpDartRunServerEntry},
      }),
    );
    installMcp(root.path);
    Object? daravel() =>
        ((jsonDecode(file('.mcp.json').readAsStringSync()) as Map)['mcpServers']
            as Map)['daravel'];
    expect(daravel(), mcpServerEntry);

    file('.mcp.json').writeAsStringSync(
      jsonEncode({
        'mcpServers': {
          'daravel': {'command': 'custom'},
        },
      }),
    );
    installMcp(root.path);
    expect(daravel(), {'command': 'custom'});
  });

  test('an edited launcher is kept unless --force', () {
    final launcher = file(mcpLauncherPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('// mine\n');
    installMcp(root.path);
    expect(launcher.readAsStringSync(), '// mine\n');
    installMcp(root.path, force: true);
    expect(launcher.readAsStringSync(), dartisanMcpLauncher);
  });

  test(
    'the launcher imports dart:io only and passes format and strict analysis',
    timeout: const Timeout(Duration(minutes: 3)),
    () async {
      expect(
        RegExp(
          r"^import '([^']+)';",
          multiLine: true,
        ).allMatches(dartisanMcpLauncher).map((m) => m.group(1)),
        ['dart:io'],
      );
      file('pubspec.yaml').writeAsStringSync(
        'name: launcher_check\nenvironment:\n  sdk: ^3.13.0\n',
      );
      file('analysis_options.yaml').writeAsStringSync(
        'analyzer:\n  language:\n    strict-casts: true\n'
        '    strict-inference: true\n    strict-raw-types: true\n'
        // Not something the formatter wraps in comments.
        'linter:\n  rules:\n    - lines_longer_than_80_chars\n',
      );
      installMcp(root.path);
      final format = await Process.run(Platform.resolvedExecutable, [
        'format',
        '--output=none',
        '--set-exit-if-changed',
        mcpLauncherPath,
      ], workingDirectory: root.path);
      expect(format.exitCode, 0, reason: '${format.stdout}');
      final analyze = await Process.run(Platform.resolvedExecutable, [
        'analyze',
        '--fatal-infos',
        mcpLauncherPath,
      ], workingDirectory: root.path);
      expect(analyze.exitCode, 0, reason: '${analyze.stdout}');
    },
  );

  /// A project whose bin/dartisan.dart is [main], resolved offline, with
  /// the launcher; the directory of its builds.
  Future<String> launcherProject(String main) async {
    file(
      'pubspec.yaml',
    ).writeAsStringSync('name: launcher_build\nenvironment:\n  sdk: ^3.13.0\n');
    file('bin/dartisan.dart')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(main);
    installMcp(root.path);
    final get = await Process.run(Platform.resolvedExecutable, [
      'pub',
      'get',
      '--offline',
    ], workingDirectory: root.path);
    expect(get.exitCode, 0, reason: '${get.stdout}${get.stderr}');
    return p.join(root.path, '.dart_tool', 'dartisan_mcp');
  }

  /// A build directory [name] under [builds] with an executable and, when
  /// [started] or [marker] is given, its lock file and the completion marker
  /// holding [started] (or the bytes [marker]).
  Directory fakeBuild(
    String builds,
    String name, {
    DateTime? started,
    List<int>? marker,
  }) {
    final dir = Directory(p.join(builds, name));
    File(
        p.join(
          dir.path,
          'bundle',
          'bin',
          Platform.isWindows ? 'dartisan.exe' : 'dartisan',
        ),
      )
      ..createSync(recursive: true)
      ..writeAsStringSync('');
    if (started != null || marker != null) {
      File(p.join(dir.path, '.lock')).createSync();
      File(p.join(dir.path, '.complete')).writeAsBytesSync(
        marker ?? utf8.encode('${started!.millisecondsSinceEpoch}'),
      );
    }
    return dir;
  }

  /// Starts a process that takes a [kind] (`shared` or `exclusive`) lock on
  /// [path] and says whether it got it: `locked`, held until its stdin is
  /// closed, or `busy`. A separate process: on POSIX a process does not
  /// conflict with its own locks.
  Future<(Process, String)> lockFile(String path, String kind) async {
    final probe = file('lock_probe.dart');
    if (!probe.existsSync()) {
      probe.writeAsStringSync('''
import 'dart:io';

void main(List<String> args) {
  final exclusive = args[1] == 'exclusive';
  final file = File(args[0])
      .openSync(mode: exclusive ? FileMode.append : FileMode.read);
  try {
    file.lockSync(exclusive ? FileLock.exclusive : FileLock.shared);
  } on FileSystemException {
    stdout.writeln('busy');
    return;
  }
  stdout.writeln('locked');
  stdin.listen(null, onDone: file.closeSync);
}
''');
    }
    final process = await Process.start(Platform.resolvedExecutable, [
      probe.path,
      path,
      kind,
    ]);
    addTearDown(process.kill);
    unawaited(process.stderr.drain<void>());
    final said = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    return (process, said);
  }

  /// The stderr of [process] as it arrives; the process is killed at the
  /// end of the test should it still run.
  StringBuffer collect(Process process) {
    addTearDown(process.kill);
    final text = StringBuffer();
    process.stderr.transform(utf8.decoder).listen(text.write);
    return text;
  }

  /// Ends a process [lockFile] started, releasing its lock.
  Future<void> release(Process process) async {
    await process.stdin.close();
    expect(await process.exitCode, 0);
  }

  /// Whether another process could take an exclusive lock on [path] now.
  Future<bool> unlocked(String path) async {
    final (probe, said) = await lockFile(path, 'exclusive');
    await release(probe);
    return said == 'locked';
  }

  const e2e = 'set DARAVEL_E2E=1 to run (dart build cli of a small script)';

  /// The log of a build in the background under [builds], once it has
  /// ended (its last line says how): it must not outlive the test's
  /// directory.
  Future<String> backgroundLog(String builds) async {
    final log = File(p.join(builds, 'build.log'));
    final deadline = DateTime.now().add(const Duration(minutes: 1));
    final ended = RegExp(
      r'\[dartisan_mcp\] (build failed|built|the last build is up to date'
      r'|a build is already running; another was not needed)\.\n$',
    );
    while (DateTime.now().isBefore(deadline)) {
      if (log.existsSync()) {
        final text = log.readAsStringSync();
        if (ended.hasMatch(text)) {
          return text;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fail('no background build ended within a minute');
  }

  /// A launcher project with a complete build, older than a Dart file of
  /// the project (stale when [stale]), whose binary echoes `served`; the
  /// directory of its builds.
  Future<String> servedBuild({required bool stale}) async {
    file('pubspec.yaml').writeAsStringSync('name: launcher_once\n');
    installMcp(root.path);
    final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
    final now = DateTime.now();
    final build = fakeBuild(
      builds,
      'build-0000000000000001-0000000001',
      started: stale
          ? now.subtract(const Duration(minutes: 1))
          : now.add(const Duration(minutes: 1)),
    );
    final binary = p.join(build.path, 'bundle', 'bin', 'dartisan');
    File(binary).writeAsStringSync('#!/bin/sh\necho "served \$1"\n');
    expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
    for (final name in ['pubspec.yaml', mcpLauncherPath]) {
      file(name).setLastModifiedSync(now.subtract(const Duration(minutes: 2)));
    }
    file('lib/app.dart')
      ..createSync(recursive: true)
      ..writeAsStringSync('// app\n')
      ..setLastModifiedSync(now.subtract(const Duration(seconds: 30)));
    return builds;
  }

  /// Holds the build guard of [builds] from another process, as a
  /// launcher building does.
  Future<Process> holdGuard(String builds) async {
    final guard = File(p.join(builds, '.building'))
      ..createSync(recursive: true);
    final (process, said) = await lockFile(guard.path, 'exclusive');
    expect(said, 'locked');
    return process;
  }

  group(
    'one build at a time',
    skip: Platform.isWindows ? 'the fake builds are shell scripts' : false,
    () {
      test('a build in the background gives way to one running', () async {
        final builds = await servedBuild(stale: true);
        final guard = await holdGuard(builds);
        final run = await Process.run(Platform.resolvedExecutable, [
          mcpLauncherPath,
        ], workingDirectory: root.path);
        expect(run.stdout, 'served mcp:serve\n');
        final log = await backgroundLog(builds);
        expect(log, contains('a build is already running'));
        expect(log, isNot(contains('dart build cli')));
        await release(guard);
      });

      test('a build in the background builds nothing when the last build is '
          'up to date', () async {
        final builds = await servedBuild(stale: false);
        final run = await Process.run(Platform.resolvedExecutable, [
          mcpLauncherPath,
          '--build',
          '--background',
        ], workingDirectory: root.path);
        expect(run.exitCode, 0);
        expect(run.stdout, isEmpty);
        final log = await backgroundLog(builds);
        expect(log, '[dartisan_mcp] the last build is up to date.\n');
        // Not stale: the launcher serves without starting one.
        File(p.join(builds, 'build.log')).deleteSync();
        final serve = await Process.run(Platform.resolvedExecutable, [
          mcpLauncherPath,
        ], workingDirectory: root.path);
        expect(serve.stdout, 'served mcp:serve\n');
        expect(serve.stderr, isNot(contains(_inTheBackground)));
      });

      test('the first start waits for a build another launcher is making, '
          'and serves it', () async {
        file('pubspec.yaml').writeAsStringSync('name: launcher_first\n');
        installMcp(root.path);
        final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
        final guard = await holdGuard(builds);
        final launcher = await Process.start(Platform.resolvedExecutable, [
          mcpLauncherPath,
        ], workingDirectory: root.path);
        final errors = collect(launcher);
        final out = launcher.stdout.transform(utf8.decoder).join();
        var ended = false;
        unawaited(launcher.exitCode.then((_) => ended = true));
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(ended, isFalse, reason: '$errors');
        // The other launcher's build, complete; then it lets go.
        final made = fakeBuild(
          builds,
          'build-0000000000000001-0000000001',
          started: DateTime.now().add(const Duration(minutes: 1)),
        );
        final binary = p.join(made.path, 'bundle', 'bin', 'dartisan');
        File(binary).writeAsStringSync('#!/bin/sh\necho "made \$1"\n');
        expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
        await release(guard);
        expect(await launcher.exitCode, 0, reason: '$errors');
        expect(await out, 'made mcp:serve\n');
        expect('$errors', isNot(contains('dart build cli')));
      });

      test('--build waits for a build running, then builds', () async {
        final builds = await servedBuild(stale: false);
        final guard = await holdGuard(builds);
        final launcher = await Process.start(Platform.resolvedExecutable, [
          mcpLauncherPath,
          '--build',
        ], workingDirectory: root.path);
        final errors = collect(launcher);
        var ended = false;
        unawaited(launcher.exitCode.then((_) => ended = true));
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(ended, isFalse, reason: '$errors');
        expect('$errors', isNot(contains('dart build cli')));
        await release(guard);
        // It builds, and fails here: no bin/dartisan.dart.
        expect(await launcher.exitCode, 1);
        expect('$errors', contains('dart build cli'));
      });
    },
  );

  test(
    'a build marks itself complete with the time it started; it removes the '
    'older complete builds and cut-short ones an hour old, and keeps one '
    'still being written',
    timeout: const Timeout(Duration(minutes: 5)),
    skip: Platform.environment['DARAVEL_E2E'] == '1' ? false : e2e,
    () async {
      final builds = await launcherProject('void main() {}\n');
      final complete = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: DateTime(2020),
      );
      // Older and without the marker: a build another launcher started
      // earlier and still writes.
      final writing = fakeBuild(builds, 'build-0000000000000002-0000000001');
      final cutShort = fakeBuild(builds, 'build-0000000000000003-0000000001');
      if (!Platform.isWindows) {
        final touch = await Process.run('touch', [
          '-d',
          '2 hours ago',
          cutShort.path,
        ]);
        expect(touch.exitCode, 0, reason: '${touch.stderr}');
      }
      // A marker that cannot be read (not UTF-8) does not stop the cleanup.
      final unreadable = fakeBuild(
        builds,
        'build-0000000000000004-0000000001',
        marker: [0xff, 0xfe, 0xfd],
      );
      // Named after every stamp of this one: started later.
      final newer = Directory(p.join(builds, 'build-9999999999999999'))
        ..createSync(recursive: true);
      final before = DateTime.now();
      final launcher = await Process.start(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      final stdoutText = launcher.stdout.transform(utf8.decoder).join();
      final stderrText = launcher.stderr.transform(utf8.decoder).join();
      final code = await launcher.exitCode;
      expect(code, 0, reason: '${await stdoutText}${await stderrText}');
      expect(
        await stdoutText,
        isEmpty,
        reason: 'stdout is the JSON-RPC channel',
      );
      expect(complete.existsSync(), isFalse);
      expect(unreadable.existsSync(), isFalse);
      expect(writing.existsSync(), isTrue);
      if (!Platform.isWindows) {
        expect(cutShort.existsSync(), isFalse);
      }
      expect(newer.existsSync(), isTrue);
      final made = [
        for (final dir in Directory(builds).listSync().whereType<Directory>())
          if (![writing.path, cutShort.path, newer.path].contains(dir.path))
            dir.path,
      ];
      expect(made, hasLength(1));
      final marker = File(p.join(made.single, '.complete'));
      expect(marker.existsSync(), isTrue);
      final stamp = marker.readAsStringSync();
      expect(stamp, matches(RegExp(r'^\d+$')));
      // Named after the time the build started and the launcher's process.
      final pid = launcher.pid.toString().padLeft(10, '0');
      expect(p.basename(made.single), 'build-${stamp.padLeft(16, '0')}-$pid');
      expect(
        p.basename(made.single),
        matches(RegExp(r'^build-\d{16}-\d{10}$')),
      );
      final started = DateTime.fromMillisecondsSinceEpoch(int.parse(stamp));
      expect(
        started.isBefore(before.subtract(const Duration(seconds: 1))),
        isFalse,
      );
      final executable = File(
        p.join(
          made.single,
          'bundle',
          'bin',
          Platform.isWindows ? 'dartisan.exe' : 'dartisan',
        ),
      );
      expect(executable.existsSync(), isTrue);
      // The start of the build, not its end: before the executable was
      // written.
      expect(
        started.isBefore(executable.lastModifiedSync()),
        isTrue,
        reason: 'marker $started, executable ${executable.lastModifiedSync()}',
      );
    },
  );

  test(
    'a build keeps an older build a running server holds and removes it '
    'once that server has ended; a launcher holds the build it serves',
    timeout: const Timeout(Duration(minutes: 8)),
    skip: Platform.environment['DARAVEL_E2E'] == '1'
        ? (Platform.isWindows ? 'the lock probe runs on POSIX' : false)
        : e2e,
    () async {
      final builds = await launcherProject('''
import 'dart:io';

void main(List<String> args) {
  stdout.writeln('ready \${args.join(' ')}');
  stdout.writeln('bye \${stdin.readLineSync()}');
}
''');
      // Complete and served by another launcher: it holds the lock.
      final held = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: DateTime(2020),
      );
      final (holder, said) = await lockFile(
        p.join(held.path, '.lock'),
        'shared',
      );
      expect(said, 'locked');

      List<String> complete() => [
        for (final dir in Directory(builds).listSync().whereType<Directory>())
          if (File(p.join(dir.path, '.complete')).existsSync()) dir.path,
      ]..sort();

      // Built first: a stale build would serve at once, the new one built
      // in the background.
      final built = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(built.exitCode, 0, reason: '${built.stderr}');
      final serving = await Process.start(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      final servingErr = collect(serving);
      final served = StreamIterator(
        serving.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await served.moveNext(), isTrue, reason: '$servingErr');
      expect(served.current, 'ready mcp:serve');
      expect(held.existsSync(), isTrue, reason: 'a server holds it');
      expect(File(p.join(held.path, '.complete')).existsSync(), isTrue);
      final fresh = complete().last;
      expect(fresh, isNot(held.path));
      expect(
        await unlocked(p.join(fresh, '.lock')),
        isFalse,
        reason: 'the launcher holds the build it serves',
      );

      // Its server ended: the next build removes it, not the one served.
      await release(holder);
      final second = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(second.exitCode, 0, reason: '${second.stderr}');
      expect(held.existsSync(), isFalse);
      expect(Directory(fresh).existsSync(), isTrue);
      expect(complete(), hasLength(2));
      expect(complete().first, fresh);

      serving.stdin.writeln('now');
      await serving.stdin.close();
      expect(await served.moveNext(), isTrue);
      expect(served.current, 'bye now');
      expect(await serving.exitCode, 0, reason: '$servingErr');
      expect(await unlocked(p.join(fresh, '.lock')), isTrue);

      final third = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(third.exitCode, 0, reason: '${third.stderr}');
      expect(Directory(fresh).existsSync(), isFalse);
      expect(complete(), hasLength(1));
    },
  );

  test(
    'a build stays while its server runs, even after its launcher was '
    'killed',
    timeout: const Timeout(Duration(minutes: 8)),
    skip: Platform.environment['DARAVEL_E2E'] == '1'
        ? (Platform.isWindows ? 'SIGKILL and the lock probe are POSIX' : false)
        : e2e,
    () async {
      // A fake server that holds the lock file the launcher names, as
      // mcp:serve does, until a file `stop` appears (or the project goes).
      // Not its input: that closes when the launcher's process ends. This
      // tests the launcher and the lock protocol; that mcp:serve itself
      // holds the lock, shared, is tested in mcp_run_command_test.dart.
      final builds = await launcherProject('''
import 'dart:io';

void main(List<String> args) {
  final path = Platform.environment['$mcpBuildLockVariable'];
  final lock = path == null ? null : File(path).openSync();
  lock?.lockSync(FileLock.shared);
  stdout.writeln('ready');
  while (!File('stop').existsSync() && File('pubspec.yaml').existsSync()) {
    sleep(const Duration(milliseconds: 50));
  }
  stdout.writeln('bye');
  lock?.closeSync();
}
''');
      final serving = await Process.start(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      final errors = collect(serving);
      final served = StreamIterator(
        serving.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await served.moveNext(), isTrue, reason: '$errors');
      expect(served.current, 'ready');
      // The build's folder (beside the file .building).
      final build = Directory(builds)
          .listSync()
          .whereType<Directory>()
          .single
          .path;
      final lock = p.join(build, '.lock');

      // Ended without a chance to pass anything on: its server runs on.
      expect(serving.kill(ProcessSignal.sigkill), isTrue);
      await serving.exitCode;
      expect(
        await unlocked(lock),
        isFalse,
        reason: 'the server holds its build',
      );
      final next = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(next.exitCode, 0, reason: '${next.stderr}');
      expect(File(p.join(build, '.complete')).existsSync(), isTrue);

      file('stop').createSync();
      expect(await served.moveNext(), isTrue);
      expect(served.current, 'bye');
      expect(await served.moveNext(), isFalse, reason: 'the server ended');
      expect(await unlocked(lock), isTrue);
      final last = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(last.exitCode, 0, reason: '${last.stderr}');
      expect(Directory(build).existsSync(), isFalse);
    },
  );

  test(
    'after a change the last build serves at once, and the next start '
    'serves the build made in the background',
    timeout: const Timeout(Duration(minutes: 8)),
    skip: Platform.environment['DARAVEL_E2E'] == '1' ? false : e2e,
    () async {
      final builds = await launcherProject(
        "void main(List<String> args) => print('v1 \${args.join(' ')}');\n",
      );
      final first = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(first.exitCode, 0, reason: '${first.stderr}');
      file('bin/dartisan.dart').writeAsStringSync(
        "void main(List<String> args) => print('v2 \${args.join(' ')}');\n",
      );
      final stale = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      expect(stale.stdout, 'v1 mcp:serve\n');
      expect(stale.stderr, contains(_inTheBackground));
      expect(stale.stderr, isNot(contains('dart build cli')));
      final log = await backgroundLog(builds);
      expect(log, endsWith('[dartisan_mcp] built.\n'));
      final next = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      expect(next.stdout, 'v2 mcp:serve\n');
      expect(next.stderr, isNot(contains(_inTheBackground)));
    },
  );

  test(
    'a failed build exits 1, leaves no directory and keeps the last build',
    timeout: const Timeout(Duration(minutes: 5)),
    skip: Platform.environment['DARAVEL_E2E'] == '1' ? false : e2e,
    () async {
      final builds = await launcherProject('void main() { nope }\n');
      final last = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: DateTime(2020),
      );
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(run.exitCode, 1, reason: '${run.stdout}${run.stderr}');
      expect(run.stdout, isEmpty);
      expect(
        Directory(builds).listSync().whereType<Directory>().map((e) => e.path),
        [last.path],
      );
    },
  );

  test(
    'the launcher serves the newest complete build, not a newer directory '
    'without the marker or whose marker cannot be read or is out of range',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isWindows ? 'the fake builds are shell scripts' : false,
    () async {
      file('pubspec.yaml').writeAsStringSync('name: launcher_serve\n');
      installMcp(root.path);
      final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
      // Started after every file here, so nothing is stale.
      final later = DateTime.now().add(const Duration(minutes: 1));
      final good = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: later,
      );
      final cut = fakeBuild(builds, 'build-0000000000000002-0000000001');
      // A marker that cannot be read (not UTF-8): passed over.
      final unreadable = fakeBuild(
        builds,
        'build-0000000000000003-0000000001',
        marker: [0xff, 0xfe, 0xfd],
      );
      // A number past what a DateTime holds.
      final outOfRange = fakeBuild(
        builds,
        'build-0000000000000004-0000000001',
        marker: utf8.encode('9000000000000000000'),
      );
      // Below it, down to the smallest int, whose abs() stays negative.
      final belowRange = fakeBuild(
        builds,
        'build-0000000000000005-0000000001',
        marker: utf8.encode('-8640000000000001'),
      );
      final smallest = fakeBuild(
        builds,
        'build-0000000000000006-0000000001',
        marker: utf8.encode('-9223372036854775808'),
      );
      for (final (dir, says) in [
        (good, 'complete'),
        (cut, 'cut short'),
        (unreadable, 'unreadable'),
        (outOfRange, 'out of range'),
        (belowRange, 'below range'),
        (smallest, 'smallest'),
      ]) {
        final binary = p.join(dir.path, 'bundle', 'bin', 'dartisan');
        File(binary).writeAsStringSync('#!/bin/sh\necho "$says \$1"\n');
        expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
      }
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      expect(run.exitCode, 0, reason: '${run.stderr}');
      expect(run.stdout, 'complete mcp:serve\n');
      expect(run.stderr, isNot(contains('dart build cli')));
    },
  );

  test(
    'a launcher holds the build it serves until its server ends, and '
    'names its lock file to the server',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isWindows ? 'the fake build is a shell script' : false,
    () async {
      file('pubspec.yaml').writeAsStringSync('name: launcher_hold\n');
      installMcp(root.path);
      final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
      final build = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: DateTime.now().add(const Duration(minutes: 1)),
      );
      final binary = p.join(build.path, 'bundle', 'bin', 'dartisan');
      File(binary).writeAsStringSync(
        '#!/bin/sh\necho "\$$mcpBuildLockVariable"\nread line\n'
        'echo "bye \$line"\n',
      );
      expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
      final lock = p.join(build.path, '.lock');
      final launcher = await Process.start(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      final errors = collect(launcher);
      final out = StreamIterator(
        launcher.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await out.moveNext(), isTrue, reason: '$errors');
      // The server is told its build's lock file, to hold it too.
      expect(p.equals(out.current, lock), isTrue, reason: out.current);
      expect(await unlocked(lock), isFalse, reason: 'held while it serves');
      launcher.stdin.writeln('now');
      await launcher.stdin.close();
      expect(await out.moveNext(), isTrue);
      expect(out.current, 'bye now');
      expect(await launcher.exitCode, 0, reason: '$errors');
      expect(await unlocked(lock), isTrue, reason: 'released at its end');
    },
  );

  /// Nests directories under lib/ until a path is too long to list, so
  /// listing that part of lib throws, as it does for a directory the user
  /// cannot read or one removed while it is scanned. The path of its top.
  Future<String> unlistableTree() async {
    Directory(p.join(root.path, 'lib')).createSync(recursive: true);
    final top = 'd${'0' * 200}';
    final nest = await Process.run('sh', [
      '-c',
      'cd lib && for i in \$(seq 1 40); do mkdir $top && cd $top || break; '
          'done',
    ], workingDirectory: root.path);
    // The tree outgrows what a recursive delete in Dart can remove.
    addTearDown(
      () => Process.run('rm', [
        '-rf',
        p.join('lib', top),
      ], workingDirectory: root.path),
    );
    expect(
      () =>
          Directory(p.join(root.path, 'lib'))
              .listSync(recursive: true, followLinks: false),
      throwsA(isA<FileSystemException>()),
      reason: '${nest.stderr}',
    );
    return p.join(root.path, 'lib', top);
  }

  /// The line the launcher writes for a part of the sources under [path]
  /// it cannot scan.
  Matcher cannotScan(String path) => matches(
    RegExp(
      '\\[dartisan_mcp\\] cannot scan ${RegExp.escape(path)}[^\\n]*: '
      '[^\\n]*; changes there do not trigger a rebuild\\n',
    ),
  );

  test(
    'a source tree that cannot be scanned does not stop the launcher: the '
    'build it holds serves, and stderr names what was not scanned',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isWindows ? 'the fake build is a shell script' : false,
    () async {
      file('pubspec.yaml').writeAsStringSync('name: launcher_scan\n');
      installMcp(root.path);
      final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
      final build = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: DateTime.now().add(const Duration(minutes: 1)),
      );
      final binary = p.join(build.path, 'bundle', 'bin', 'dartisan');
      File(binary).writeAsStringSync('#!/bin/sh\necho "served \$1"\n');
      expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
      final top = await unlistableTree();
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      expect(run.exitCode, 0, reason: '${run.stderr}');
      expect(run.stdout, 'served mcp:serve\n');
      expect(
        run.stderr,
        isNot(contains('dart build cli')),
        reason: 'not stale',
      );
      expect(run.stderr, cannotScan(top));
    },
  );

  test(
    'a folder that can be listed but whose files cannot be looked at is '
    'named once, not once per file',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isWindows ? 'the fake build is a shell script' : false,
    () async {
      file('pubspec.yaml').writeAsStringSync('name: launcher_scan\n');
      installMcp(root.path);
      final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
      final build = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: DateTime.now().add(const Duration(minutes: 1)),
      );
      final binary = p.join(build.path, 'bundle', 'bin', 'dartisan');
      File(binary).writeAsStringSync('#!/bin/sh\necho "served \$1"\n');
      expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
      // Readable but not searchable: listed, its files not looked at.
      final locked = p.join(root.path, 'lib', 'locked');
      for (final name in ['a.dart', 'b.dart']) {
        File(p.join(locked, name)).createSync(recursive: true);
      }
      final mode = await Process.run('chmod', ['444', locked]);
      addTearDown(() => Process.runSync('chmod', ['755', locked]));
      try {
        File(p.join(locked, 'a.dart')).lastModifiedSync();
        markTestSkipped('this user can look at any file');
        return;
      } on FileSystemException {
        expect(mode.exitCode, 0);
      }
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      expect(run.exitCode, 0, reason: '${run.stderr}');
      expect(run.stdout, 'served mcp:serve\n');
      final lines = '${run.stderr}'
          .split('\n')
          .where((line) => line.contains('cannot scan'))
          .toList();
      expect(lines, [
        allOf(
          startsWith('[dartisan_mcp] cannot scan $locked: '),
          endsWith('; changes there do not trigger a rebuild'),
        ),
      ], reason: '${run.stderr}');
    },
  );

  test(
    'a part of the sources that cannot be scanned does not hide a change '
    'beside it',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isWindows ? 'the fake build is a shell script' : false,
    () async {
      file('pubspec.yaml').writeAsStringSync('name: launcher_scan\n');
      installMcp(root.path);
      final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
      final now = DateTime.now();
      final build = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: now.subtract(const Duration(minutes: 1)),
      );
      final binary = p.join(build.path, 'bundle', 'bin', 'dartisan');
      File(binary).writeAsStringSync('#!/bin/sh\necho "served \$1"\n');
      expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
      file('pubspec.yaml')
          .setLastModifiedSync(now.subtract(const Duration(minutes: 2)));
      final top = await unlistableTree();
      // Changed since that build, in a directory beside the tree.
      file('lib/zz/changed.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('// changed\n');
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      // Stale: the last build serves at once, and a new one is tried in
      // the background (it fails here: no bin/dartisan.dart).
      expect(run.stderr, contains(_inTheBackground));
      expect(run.stdout, 'served mcp:serve\n');
      expect(run.stderr, cannotScan(top));
      expect(await backgroundLog(builds), contains('dart build cli'));
    },
  );

  test(
    'a build another launcher is removing is passed over',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isWindows ? 'the fake builds are shell scripts' : false,
    () async {
      file('pubspec.yaml').writeAsStringSync('name: launcher_removing\n');
      installMcp(root.path);
      final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
      final later = DateTime.now().add(const Duration(minutes: 1));
      final older = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: later,
      );
      final removing = fakeBuild(
        builds,
        'build-0000000000000002-0000000001',
        started: later,
      );
      for (final (dir, says) in [(older, 'older'), (removing, 'removing')]) {
        final binary = p.join(dir.path, 'bundle', 'bin', 'dartisan');
        File(binary).writeAsStringSync('#!/bin/sh\necho "$says \$1"\n');
        expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
      }
      // The exclusive lock a cleanup takes before it unmarks the build.
      final (cleanup, said) = await lockFile(
        p.join(removing.path, '.lock'),
        'exclusive',
      );
      expect(said, 'locked');
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      await release(cleanup);
      expect(run.exitCode, 0, reason: '${run.stderr}');
      expect(run.stdout, 'older mcp:serve\n');
    },
  );

  test(
    'a file saved while the last build ran makes the launcher build again, '
    'in the background while the last build serves',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isWindows ? 'the fake build is a shell script' : false,
    () async {
      file('pubspec.yaml').writeAsStringSync('name: launcher_stale\n');
      installMcp(root.path);
      final builds = p.join(root.path, '.dart_tool', 'dartisan_mcp');
      final now = DateTime.now();
      // Started a minute ago; its executable is written now.
      final last = fakeBuild(
        builds,
        'build-0000000000000001-0000000001',
        started: now.subtract(const Duration(minutes: 1)),
      );
      final binary = p.join(last.path, 'bundle', 'bin', 'dartisan');
      File(binary).writeAsStringSync('#!/bin/sh\necho "last \$1"\n');
      expect((await Process.run('chmod', ['+x', binary])).exitCode, 0);
      // Saved while that build ran: older than its executable.
      for (final name in ['pubspec.yaml', mcpLauncherPath]) {
        file(name)
            .setLastModifiedSync(now.subtract(const Duration(minutes: 2)));
      }
      file('lib/saved.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('// saved\n')
        ..setLastModifiedSync(now.subtract(const Duration(seconds: 30)));
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
      ], workingDirectory: root.path);
      // Served at once, not after a build longer than a client waits.
      expect(run.stdout, 'last mcp:serve\n');
      expect(run.stderr, contains(_inTheBackground));
      expect(run.stderr, isNot(contains('dart build cli')));
      // The build goes on in the background (and fails here: no
      // bin/dartisan.dart), its output in the log.
      final log = await backgroundLog(builds);
      expect(log, contains('dart build cli'));
      expect(log, endsWith('[dartisan_mcp] build failed.\n'));
    },
  );

  test('an earlier `dart run` entry with its keys in another order is '
      'replaced', () {
    file('.mcp.json').writeAsStringSync(
      jsonEncode({
        'mcpServers': {
          'daravel': {
            'args': mcpDartRunServerEntry['args'],
            'command': mcpDartRunServerEntry['command'],
          },
        },
      }),
    );
    installMcp(root.path);
    final json = jsonDecode(
      file('.mcp.json').readAsStringSync(),
    ) as Map<String, Object?>;
    final servers = json['mcpServers'] as Map<String, Object?>;
    expect(jsonEncode(servers['daravel']), jsonEncode(mcpServerEntry));
  });

  group('in a DDEV project', () {
    setUp(() {
      Directory(p.join(root.path, '.ddev')).createSync();
      file('.ddev/config.yaml').writeAsStringSync('name: shop\n');
    });

    Map<Object?, Object?> servers() =>
        (jsonDecode(file('.mcp.json').readAsStringSync()) as Map)['mcpServers']
            as Map;

    test('the server runs in the web container', () {
      final changed = installMcp(root.path);
      expect(changed.map(p.basename), ['.mcp.json', 'dartisan', 'AGENTS.md']);
      expect(servers()['daravel'], mcpDdevServerEntry);
      expect(servers()['daravel'], {
        'command': 'ddev',
        'args': ['dartisan', 'mcp:serve'],
      });
      final command = file('.ddev/commands/web/dartisan');
      expect(command.readAsStringSync(), ddevDartisanCommand);
      expect(
        command.readAsStringSync(),
        contains('dart run bin/dartisan.dart "\$@"'),
      );
      if (!Platform.isWindows) {
        expect(command.statSync().modeString(), startsWith('rwx'));
      }
      expect(
        file('AGENTS.md').readAsStringSync(),
        contains('(`ddev dartisan mcp:serve`)'),
      );
      expect(installMcp(root.path), isEmpty);
    });

    test('an entry left at the host default is fixed, a custom one kept', () {
      file('.mcp.json').writeAsStringSync(
        jsonEncode({
          'mcpServers': {'daravel': mcpServerEntry},
        }),
      );
      installMcp(root.path);
      expect(servers()['daravel'], mcpDdevServerEntry);

      file('.mcp.json').writeAsStringSync(
        jsonEncode({
          'mcpServers': {
            'daravel': {'command': 'custom'},
          },
        }),
      );
      installMcp(root.path);
      expect(servers()['daravel'], {'command': 'custom'});
    });

    test('an existing ddev command is not replaced', () {
      final command = file('.ddev/commands/web/dartisan')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('# mine\n');
      installMcp(root.path);
      expect(command.readAsStringSync(), '# mine\n');
    });
  });

  test('keeps other servers and the rest of the guidelines file', () {
    file('.mcp.json').writeAsStringSync(
      jsonEncode({
        'mcpServers': {
          'other': {'command': 'x'},
          'daravel': {'command': 'custom'},
        },
      }),
    );
    file('CLAUDE.md').writeAsStringSync('# My project\n\nOwn notes.\n');
    installMcp(root.path, guidelines: 'CLAUDE.md');
    final servers =
        (jsonDecode(file('.mcp.json').readAsStringSync()) as Map)['mcpServers']
            as Map;
    expect(servers['other'], {'command': 'x'});
    expect(servers['daravel'], {'command': 'custom'}, reason: 'not forced');
    installMcp(root.path, guidelines: 'CLAUDE.md', force: true);
    expect(
      ((jsonDecode(file('.mcp.json').readAsStringSync()) as Map)['mcpServers']
          as Map)['daravel'],
      mcpServerEntry,
    );

    // An outdated section is replaced in place; text around it stays.
    final claude = file('CLAUDE.md');
    final outdated = claude.readAsStringSync().replaceFirst(
      'This project uses',
      'OUTDATED. This project uses',
    );
    claude.writeAsStringSync('$outdated\nAfter.\n');
    expect(installMcp(root.path, guidelines: 'CLAUDE.md'), [claude.path]);
    final text = claude.readAsStringSync();
    expect(text, startsWith('# My project\n\nOwn notes.\n'));
    expect(text, isNot(contains('OUTDATED')));
    expect(text, endsWith('\nAfter.\n'));
    expect('<!-- daravel:guidelines -->'.allMatches(text), hasLength(1));
  });
}

/// What the launcher says when it serves a stale build.
const String _inTheBackground = 'a new one is built in the background';
