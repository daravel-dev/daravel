import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// What the shared disk contract (`daravel_s3`'s `disk_contract.dart`)
/// cannot see: files left beside a local disk, and a read-through disk's
/// fallback.
void main() {
  late Directory parent;
  late LocalDisk disk;

  setUp(() {
    parent = Directory.systemTemp.createTempSync('root_self_');
    disk = LocalDisk('local', p.join(parent.path, 'root'));
  });
  tearDown(() => parent.deleteSync(recursive: true));

  List<String> beside() =>
      [for (final entity in parent.listSync()) p.basename(entity.path)]..sort();

  test("put('.') writes nothing, not even beside the root", () async {
    await disk.put('kept.txt', 'kept');
    for (final path in ['', '.', 'sub/..']) {
      await expectLater(
        disk.put(path, 'x'),
        throwsA(isA<StorageException>()),
        reason: '"$path"',
      );
    }
    // Before, `<root>.<µs>.tmp` was left next to the root.
    expect(beside(), ['root']);
    expect(await disk.allFiles(), ['kept.txt']);
  });

  test(
    'deleteDirectory() refuses a name that Windows reads as another one',
    () async {
      await disk.put('top.txt', 'x');
      await disk.put('keep/a.txt', 'x');
      for (final path in [
        ' ',
        '. ',
        '...',
        ' /',
        '.. ',
        'keep.',
        'keep ',
        'keep/...',
        r'keep\. ',
      ]) {
        await expectLater(
          disk.deleteDirectory(path),
          throwsA(isA<StorageException>()),
          reason: '"$path"',
        );
      }
      expect(await disk.allFiles(), ['keep/a.txt', 'top.txt']);
      await disk.makeDirectory('with. a dot .d');
      expect(await disk.deleteDirectory('with. a dot .d'), isTrue);
    },
    onPlatform: const {'!windows': Skip('ordinary names there')},
  );

  test('a put that cannot rename leaves no .tmp', () async {
    await disk.makeDirectory('taken');
    // A directory is where the file would go: the rename fails.
    await expectLater(disk.put('taken', 'x'), throwsA(isA<Exception>()));
    expect(Directory(disk.root).listSync().map((e) => p.basename(e.path)), [
      'taken',
    ]);
  });

  test(
    'a file whose name leaves no room for more is written and copied',
    () async {
      for (final name in ['${'a' * 251}.txt', '${'ü' * 125}.txt']) {
        await disk.put(name, 'x');
        await disk.putStream(name, Stream.value([0x79]));
        await disk.copy(name, 'b.txt');
        await disk.copy('b.txt', name);
        expect(await disk.get(name), 'y');
        await disk.delete(name);
      }
      expect(await disk.allFiles(), ['b.txt']);
    },
  );

  test(
    'a copy onto a file keeps its mode, and writes through a link',
    () async {
      await disk.put('new.txt', 'new');
      await disk.put('old.txt', 'old');
      final old = File(p.join(disk.root, 'old.txt'));
      expect(Process.runSync('chmod', ['600', old.path]).exitCode, 0);
      final mode = old.statSync().mode;
      await disk.copy('new.txt', 'old.txt');
      expect(old.readAsStringSync(), 'new');
      // The system's copy of macOS brings the mode of the source along.
      if (Platform.isLinux) {
        expect(old.statSync().mode, mode);
      }

      final shared = File(p.join(parent.path, 'shared.txt'))
        ..writeAsStringSync('old');
      final link = Link(p.join(disk.root, 'link.txt'))..createSync(shared.path);
      await disk.copy('new.txt', 'link.txt');
      expect(shared.readAsStringSync(), 'new');
      expect(FileSystemEntity.isLinkSync(link.path), isTrue);
      expect(await disk.allFiles(), isNot(contains(endsWith('.tmp'))));
    },
    testOn: '!windows',
  );

  test('ReadThroughDisk: moving a file onto itself keeps it on the '
      'fallback, and does not promote it', () async {
    final primary = MemoryDisk('primary');
    final fallback = MemoryDisk('fallback');
    final both = ReadThroughDisk(primary: primary, fallback: fallback);
    await fallback.put('old.txt', 'only there');
    await both.move('old.txt', 'old.txt');
    await both.copy('old.txt', './old.txt');
    expect(await fallback.get('old.txt'), 'only there');
    expect(await primary.exists('old.txt'), isFalse);
    await primary.put('two.txt', 'p');
    await fallback.put('two.txt', 'f');
    await both.move('two.txt', 'two.txt');
    expect(await primary.get('two.txt'), 'p');
    expect(await fallback.get('two.txt'), 'f');
  });
}
