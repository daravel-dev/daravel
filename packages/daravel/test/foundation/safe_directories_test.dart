import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/concurrency/compute_pool.dart';
import 'package:daravel/src/foundation/directory_listing.dart';
import 'package:daravel/src/foundation/safe_directories.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

bool _isSafe(FileSystemEntity entry) =>
    entry is Directory && '${entry.runtimeType}' == '_SafeDirectory';

/// What [read] gives in an isolate with the overrides, and in one without.
Future<(T, T)> _both<T>(T Function() read) async => (
  await Isolate.run(() {
    SafeDirectories.install();
    return read();
  }),
  await Isolate.run(read),
);

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_safe'));
  tearDown(() => deleteTempDirectory(dir));

  test('the Dart that has the mend of Directory.list() keeps its own', () {
    expect(listsSafely('3.14.5 (stable) (Mon Nov 30 2026) on "x"'), isFalse);
    expect(listsSafely('3.15.0-235.0.dev (beta) on "linux_x64"'), isTrue);
    expect(listsSafely('4.0.0 (stable) on "linux_x64"'), isTrue);
  });

  test('every directory lists safely, however it was made', () async {
    final path = dir.path;
    final unsafe = await Isolate.run(() async {
      SafeDirectories.install();
      final made = Directory(path);
      final sub = await Directory(p.join(path, 'a', 'b'))
          .create(recursive: true);
      final directories = <String, FileSystemEntity>{
        'made': made,
        'fromUri': Directory.fromUri(made.uri),
        'current': Directory.current,
        'systemTemp': Directory.systemTemp,
        'parent': made.parent,
        'parent of a file': File(p.join(path, 'x')).parent,
        'absolute': made.absolute,
        'create': sub,
        'createTemp': await made.createTemp('t'),
        'createTempSync': made.createTempSync('t'),
        'rename': await sub.rename(p.join(path, 'a', 'c')),
        'list': await made.list().first,
        'listSync': made.listSync().first,
        'in a zone with overrides': IOOverrides.runZoned(
          () => Directory(path),
          stdout: () => stdout,
        ),
      };
      return [
        for (final MapEntry(:key, :value) in directories.entries)
          if (!_isSafe(value)) key,
      ];
    });
    expect(unsafe, isEmpty);
  }, skip: listsUnsafely ? null : 'Directory.list() is safe here');

  test('nothing else of a directory is different', () async {
    final path = dir.path;
    File(p.join(path, 'a', 'file')).createSync(recursive: true);
    final (safe, own) = await _both(() {
      final made = Directory(p.join(path, 'a'));
      final gone = Directory(p.join(path, 'gone'));
      String failure(void Function() body) {
        try {
          body();
          return 'none';
        } on FileSystemException catch (error) {
          return '$error';
        }
      }

      return [
        '$made',
        made.path,
        '${made.uri}',
        '${made.isAbsolute}',
        '${made.absolute}',
        '${made.parent}',
        '${Directory('x/../y').absolute}',
        '${made.existsSync()} ${gone.existsSync()}',
        '${made.statSync().type} ${made.statSync().modified}',
        made.resolveSymbolicLinksSync(),
        '${made.listSync()} ${made.parent.listSync(recursive: true)}',
        failure(gone.listSync),
        failure(gone.deleteSync),
        failure(() => gone.renameSync(p.join(path, 'other'))),
        '${Directory.current} ${Directory.systemTemp}',
        '${Uri.base}',
      ];
    });
    expect(safe, own);
  });

  test('sockets and logs do not take the isolate for one with overrides of '
      'somebody else', () async {
    expect(await _both(() => overridesIo), (false, false));
    expect(await _both(() => ClientSockets.overridden), (false, false));
    final (safe, own) = await _both(
      () => IOOverrides.runZoned(() => overridesIo, stdout: () => stdout),
    );
    expect((safe, own), (true, true));
  });

  test('overrides that are there already stay', () async {
    expect(
      await Isolate.run(() {
        IOOverrides.global = _Others();
        SafeDirectories.install();
        return IOOverrides.current is _Others;
      }),
      isTrue,
    );
  });

  test('a task of the compute pool has them', () async {
    final pool = ComputePool(() => 1);
    addTearDown(pool.shutdown);
    expect(await pool.run(_listsSafely), isTrue);
  }, skip: listsUnsafely ? null : 'Directory.list() is safe here');
}

bool _listsSafely() => _isSafe(Directory('.'));

final class _Others extends IOOverrides {}
