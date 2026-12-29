import 'dart:io';

import 'package:daravel/src/server/release_directory.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Where a process of a release runs, as text: on the paths of Linux and
/// macOS, and on those of Windows.
void main() {
  final posix = p.Context(style: p.Style.posix, current: '/');
  final windows = p.Context(style: p.Style.windows, current: r'C:\');

  void check(
    String what, {
    required p.Context context,
    required String startedIn,
    required String startedFrom,
    required String program,
    required String expected,
  }) => test('$what (${context.style})', () {
    expect(
      releaseDirectory(
        startedIn: startedIn,
        startedFrom: startedFrom,
        program: program,
        context: context,
      ),
      expected,
    );
  });

  check(
    'the release of the program',
    context: posix,
    startedIn: '/srv/app/releases/1',
    startedFrom: '/srv/app/releases/1/bin/server',
    program: '/srv/app/releases/2/bin/server',
    expected: '/srv/app/releases/2',
  );
  check(
    'the release of the program',
    context: windows,
    startedIn: r'C:\srv\app\releases\1',
    startedFrom: r'C:\srv\app\releases\1\bin\server.exe',
    program: r'c:\srv\app\releases\2\BIN\server.exe',
    expected: r'c:\srv\app\releases\2',
  );
  check(
    'the same program',
    context: posix,
    startedIn: '/private/tmp/app',
    startedFrom: '/private/tmp/app/bin/server',
    program: '/private/tmp/app/bin/server',
    expected: '/private/tmp/app',
  );
  check(
    'a program in the directory itself',
    context: posix,
    startedIn: '/srv/releases/1',
    startedFrom: '/srv/releases/1/server',
    program: '/srv/releases/2/server',
    expected: '/srv/releases/2',
  );
  check(
    'a bundle deeper in the release',
    context: posix,
    startedIn: '/srv/releases/1',
    startedFrom: '/srv/releases/1/build/server/bundle/bin/server',
    program: '/srv/releases/2/build/server/bundle/bin/server',
    expected: '/srv/releases/2',
  );
  check(
    'a server started in the directory of its program',
    context: posix,
    startedIn: '/srv/releases/1/bin',
    startedFrom: '/srv/releases/1/bin/server',
    program: '/srv/releases/2/bin/server',
    expected: '/srv/releases/2/bin',
  );
  check(
    'a directory above every release stays',
    context: posix,
    startedIn: '/srv/app',
    startedFrom: '/srv/app/releases/1/bin/server',
    program: '/srv/app/releases/2/bin/server',
    expected: '/srv/app',
  );
  check(
    'a directory elsewhere stays',
    context: posix,
    startedIn: '/var/lib/app',
    startedFrom: '/srv/releases/1/bin/server',
    program: '/srv/releases/2/bin/server',
    expected: '/var/lib/app',
  );
  check(
    'a directory on another drive stays',
    context: windows,
    startedIn: r'D:\data',
    startedFrom: r'C:\releases\1\bin\server.exe',
    program: r'C:\releases\2\bin\server.exe',
    expected: r'D:\data',
  );
  check(
    'a name that only begins like the release is no release',
    context: posix,
    startedIn: '/srv/releases/1',
    startedFrom: '/srv/releases/10/bin/server',
    program: '/srv/releases/2/bin/server',
    expected: '/srv/releases/1',
  );
  check(
    'a release laid out in another way: its bundle',
    context: posix,
    startedIn: '/srv/releases/1',
    startedFrom: '/srv/releases/1/build/bundle/bin/server',
    program: '/srv/releases/2/bin/server',
    expected: '/srv/releases/2',
  );
  check(
    'a program near the root: its directory',
    context: posix,
    startedIn: '/srv/releases/1',
    startedFrom: '/srv/releases/1/a/b/bin/server',
    program: '/app/server',
    expected: '/app',
  );
  test('started in a directory that a shell reached through a link, a program '
      'is found through it: cd current && ./bin/server', () {
    final root = Directory.systemTemp
        .createTempSync('daravel_launch_')
        .resolveSymbolicLinksSync();
    addTearDown(() => deleteTempDirectory(Directory(root)));
    for (final name in ['release-1', 'release-2']) {
      Directory(p.join(root, name, 'bin')).createSync(recursive: true);
      File(p.join(root, name, 'bin', 'server')).createSync();
    }
    final current = Link(p.join(root, 'current'))
      ..createSync(p.join(root, 'release-1'));
    final here = p.join(root, 'release-1');
    final through = [
      for (final launchedAs in ['./bin/server', 'bin/server'])
        launchPath(launchedAs, here: here, shell: current.path),
    ];
    // What the shell says of another place counts for nothing.
    final direct = [
      for (final shell in [
        null,
        here,
        p.join(root, 'release-2'),
        p.join(root, 'gone'),
        'current',
      ])
        launchPath('bin/server', here: here, shell: shell),
    ];
    current.updateSync(p.join(root, 'release-2'));
    String release(String path) =>
        p.basename(p.dirname(p.dirname(withoutLinks(path))));
    expect(through.map(release).toSet(), {'release-2'});
    expect(direct.map(release).toSet(), {'release-1'});
  }, testOn: '!windows');
}
