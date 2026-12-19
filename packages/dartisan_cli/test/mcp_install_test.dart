import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart' show daravelVersion;
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('mcp_install_'));
  tearDown(() => root.deleteSync(recursive: true));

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
        '    strict-inference: true\n    strict-raw-types: true\n',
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

  /// A build directory [name] under [builds] with an executable, and the
  /// completion marker holding [started] when it is given.
  Directory fakeBuild(String builds, String name, {DateTime? started}) {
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
    if (started != null) {
      File(p.join(dir.path, '.complete'))
          .writeAsStringSync('${started.millisecondsSinceEpoch}');
    }
    return dir;
  }

  const e2e = 'set DARAVEL_E2E=1 to run (dart build cli of a small script)';

  test(
    'a build marks itself complete; it removes the older complete builds '
    'and cut-short ones an hour old, and keeps one still being written',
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
      // Named after every stamp of this one: started later.
      final newer = Directory(p.join(builds, 'build-9999999999999999'))
        ..createSync(recursive: true);
      final before = DateTime.now();
      final run = await Process.run(Platform.resolvedExecutable, [
        mcpLauncherPath,
        '--build',
      ], workingDirectory: root.path);
      expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
      expect(run.stdout, isEmpty, reason: 'stdout is the JSON-RPC channel');
      expect(complete.existsSync(), isFalse);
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
      final started = DateTime.fromMillisecondsSinceEpoch(
        int.parse(marker.readAsStringSync()),
      );
      expect(
        started.isBefore(before.subtract(const Duration(seconds: 1))),
        isFalse,
      );
      expect(
        File(
          p.join(
            made.single,
            'bundle',
            'bin',
            Platform.isWindows ? 'dartisan.exe' : 'dartisan',
          ),
        ).existsSync(),
        isTrue,
      );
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
      expect(Directory(builds).listSync().map((e) => e.path), [last.path]);
    },
  );

  test(
    'the launcher serves the newest complete build, not a newer directory '
    'without the marker',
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
      for (final (dir, says) in [(good, 'complete'), (cut, 'cut short')]) {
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
    'a file saved while the last build ran makes the launcher build again',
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
      // The build fails here (no bin/dartisan.dart): the last one serves.
      expect(run.stderr, contains('dart build cli'));
      expect(run.stdout, 'last mcp:serve\n');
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
