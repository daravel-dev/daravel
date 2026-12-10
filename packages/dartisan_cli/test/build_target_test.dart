import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/src/project_commands.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('buildCliArguments', () {
    test('the host build passes no target', () {
      expect(
        buildCliArguments(target: 'bin/server.dart', output: 'build/server'),
        ['build', 'cli', '-t', 'bin/server.dart', '-o', 'build/server'],
      );
    });

    test('another OS on the same architecture: --target-os only', () {
      expect(
        buildCliArguments(
          target: 'bin/server.dart',
          output: 'build/server',
          targetOs: 'linux',
        ),
        [
          'build',
          'cli',
          '-t',
          'bin/server.dart',
          '-o',
          'build/server',
          '--target-os=linux',
        ],
      );
    });

    test('another architecture stays on dart build cli (hooks run for it; '
        'dart compile exe refuses packages with build hooks)', () {
      final args = buildCliArguments(
        target: 'bin/server.dart',
        output: 'build/server',
        targetOs: 'linux',
        targetArch: 'arm64',
      );
      expect(args.take(2), ['build', 'cli']);
      expect(
        args,
        containsAllInOrder(['--target-os=linux', '--target-arch=arm64']),
      );
      expect(args, isNot(contains('compile')));
    });

    test('--target-arch alone keeps the host OS', () {
      expect(
        buildCliArguments(
          target: 'bin/dartisan.dart',
          output: 'build/dartisan',
          targetArch: 'arm64',
        ),
        [
          'build',
          'cli',
          '-t',
          'bin/dartisan.dart',
          '-o',
          'build/dartisan',
          '--target-arch=arm64',
        ],
      );
    });
  });

  test('bundleExecutableName has .exe only for a Windows target', () {
    expect(bundleExecutableName('server', 'linux'), 'server');
    expect(bundleExecutableName('server', 'macos'), 'server');
    expect(bundleExecutableName('dartisan', 'windows'), 'dartisan.exe');
    expect(
      bundleExecutableName('server', null),
      Platform.isWindows ? 'server.exe' : 'server',
    );
  });

  group('addCliToBundle (build --with-cli)', () {
    late Directory root;

    setUp(() => root = Directory.systemTemp.createTempSync('dartisan_cli'));
    tearDown(() => root.deleteSync(recursive: true));

    /// Writes [files] (path: contents) under [root].
    void write(Map<String, String> files) {
      for (final MapEntry(key: path, value: contents) in files.entries) {
        File(p.join(root.path, path))
          ..createSync(recursive: true)
          ..writeAsStringSync(contents);
      }
    }

    String read(String path) =>
        File(p.join(root.path, path)).readAsStringSync();

    /// The files under [directory] of [root], relative to it, sorted.
    List<String> filesIn(String directory) {
      final dir = Directory(p.join(root.path, directory));
      return [
        for (final f in dir.listSync(recursive: true).whereType<File>())
          p.relative(f.path, from: dir.path).replaceAll(r'\', '/'),
      ]..sort();
    }

    test('adds the launcher and its compiled program', () {
      // What `dart build cli` writes on a Linux host for each program: the
      // same launcher in bin/, the compiled program and SQLite in lib/.
      write({
        'server/bundle/bin/server': 'launcher',
        'server/bundle/lib/libdartaotserver.so': 'server program',
        'server/bundle/lib/libsqlite3.so': 'sqlite (server build)',
        'dartisan/bundle/bin/dartisan': 'launcher',
        'dartisan/bundle/lib/libdartaotdartisan.so': 'dartisan program',
        'dartisan/bundle/lib/libsqlite3.so': 'sqlite (dartisan build)',
      });
      addCliToBundle(
        cliBundle: p.join(root.path, 'dartisan', 'bundle'),
        bundle: p.join(root.path, 'server', 'bundle'),
        executable: 'dartisan',
      );
      expect(filesIn('server/bundle'), [
        'bin/dartisan',
        'bin/server',
        'lib/libdartaotdartisan.so',
        'lib/libdartaotserver.so',
        'lib/libsqlite3.so',
      ]);
      expect(
        read('server/bundle/lib/libdartaotdartisan.so'),
        'dartisan program',
        reason: 'the launcher alone runs nothing',
      );
      expect(read('server/bundle/bin/dartisan'), 'launcher');
      expect(
        read('server/bundle/lib/libsqlite3.so'),
        'sqlite (server build)',
        reason: "a file the server's bundle has stays the server's",
      );
      expect(read('server/bundle/lib/libdartaotserver.so'), 'server program');
      expect(read('server/bundle/bin/server'), 'launcher');
    });

    test('names the executable for the target (Windows: .exe)', () {
      write({
        'server/bundle/bin/server.exe': 'server program',
        'dartisan/bundle/bin/dartisan.exe': 'dartisan program',
        // A name the code does not depend on: on Windows the .exe is the
        // whole program, and lib/ holds only native assets.
        'dartisan/bundle/lib/program': 'native asset',
      });
      addCliToBundle(
        cliBundle: p.join(root.path, 'dartisan', 'bundle'),
        bundle: p.join(root.path, 'server', 'bundle'),
        executable: bundleExecutableName('dartisan', 'windows'),
      );
      expect(filesIn('server/bundle'), [
        'bin/dartisan.exe',
        'bin/server.exe',
        'lib/program',
      ]);
    });
  });

  group('sqliteDownloadHint', () {
    test('explains the hash mismatch and offers --no-sqlite', () {
      const output =
          'Running build hooks...Unhandled exception:\n'
          'Bad state: Hash of downloaded file libsqlite3.x64.linux.so is '
          'bef140a1a96994029153dca8c00b1750b9a5a764fb9db2dc68d7bb40e8a29e8a, '
          'expected d3d1eac2a4e0eb84f4e8d94d820e5963fddfd11aa95179ea215ddc3bc7bd1078.\n'
          '  Building assets for package:sqlite3 failed.';
      final hint = sqliteDownloadHint(output);
      expect(hint, isNotNull);
      expect(hint, contains('libsqlite3.x64.linux.so'));
      expect(hint, contains('package:sqlite3 3.8.0'));
      expect(hint, contains('run the build again'));
      expect(hint, contains('--no-sqlite --force'));
    });

    // #534: package:sqlite3 prints this for a failed connection, and from
    // 3.9.1 also for an HTTP error status ("attepted" is its spelling).
    // The status is the one of the issue.
    test('explains a failed download (sqlite3 3.9.1+)', () {
      const url =
          'https://github.com/simolus3/sqlite3.dart/releases/download/'
          'sqlite3-3.9.2/libsqlite3.x64.linux.so';
      const output =
          'Running build hooks...Unhandled exception:\n'
          'By default, this package downloads a pre-compiled SQLite library.\n'
          'This failed (attepted to download $url).\n'
          'For alternatives to downloading SQLite, see '
          'https://pub.dev/documentation/sqlite3/latest/topics/hook-topic.html\n'
          'Original cause: Unexpected response code: 618 jwt:expired\n';
      final hint = sqliteDownloadHint(output);
      expect(hint, isNotNull);
      expect(hint, contains(url));
      expect(hint, isNot(contains('3.8.0')));
      expect(hint, isNot(contains('hash')));
      expect(hint, contains('run the build again'));
      expect(hint, contains('--no-sqlite --force'));
    });

    test('says nothing about other failures', () {
      expect(sqliteDownloadHint('Error: compilation failed.'), isNull);
      expect(sqliteDownloadHint(''), isNull);
    });
  });

  group('dartisan build options', () {
    ({String? os, String? arch}) parse(List<String> args) {
      final command = BuildCommand();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(command);
      final results = runner.parse(['build', ...args]).command!;
      return (
        os: results['target-os'] as String?,
        arch: results['target-arch'] as String?,
      );
    }

    test('accept the supported targets', () {
      final r = parse(['--target-os=linux', '--target-arch=arm64']);
      expect(r.os, 'linux');
      expect(r.arch, 'arm64');
      expect(parse([]).os, isNull);
      expect(buildTargetOses, ['linux', 'macos', 'windows']);
      expect(buildTargetArchitectures, ['x64', 'arm64']);
    });

    test('reject anything else', () {
      expect(
        () => parse(['--target-os=android']),
        throwsA(isA<UsageException>()),
      );
      expect(
        () => parse(['--target-arch=ia32']),
        throwsA(isA<UsageException>()),
      );
    });
  });
}
