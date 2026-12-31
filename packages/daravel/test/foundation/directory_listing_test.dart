import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/src/foundation/directory_listing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// What a listing says: each entry with its kind, each error.
Future<List<String>> said(Stream<FileSystemEntity> listing) async {
  final lines = <String>[];
  await listing
      .map(
        (entry) => switch (entry) {
          Directory() => 'directory ${entry.path}',
          Link() => 'link ${entry.path}',
          _ => 'file ${entry.path}',
        },
      )
      .handleError((Object error) {
        final FileSystemException(:message, :path, :osError) =
            error as FileSystemException;
        lines.add(
          '${error.runtimeType} $message ${p.normalize(path!)} $osError',
        );
      })
      .forEach(lines.add);
  return lines;
}

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_listing'));
  tearDown(() => deleteTempDirectory(dir));

  void file(String name) =>
      File(p.join(dir.path, name)).createSync(recursive: true);

  /// The listing of [path] is the one of `dart:io`; gives the last one.
  Future<List<String>> same(String path) async {
    var last = <String>[];
    for (final recursive in [false, true]) {
      for (final followLinks in [false, true]) {
        final folder = Directory(path);
        last = await said(
          listDirectory(folder, recursive: recursive, followLinks: followLinks),
        );
        expect(
          last,
          await said(
            folder.list(recursive: recursive, followLinks: followLinks),
          ),
          reason: '$path, recursive: $recursive, followLinks: $followLinks',
        );
      }
    }
    return last;
  }

  test('a listing is the one of dart:io: the same entries in the same order, '
      'also of a folder of several parts', () async {
    for (var i = 0; i < 300; i++) {
      file('many/$i');
    }
    file('a/b/c/deep');
    file('.hidden');
    if (!Platform.isWindows) file('...');
    file('with space é');
    Directory(p.join(dir.path, 'empty')).createSync();
    expect(await same(dir.path), hasLength(Platform.isWindows ? 308 : 309));
    await same('${dir.path}/');
    await same(p.join(dir.path, 'empty'));
    await same(p.relative(dir.path));
  });

  test('links are followed or not as dart:io does, and a loop ends', () async {
    file('a/b/file');
    void link(String name, String target) =>
        Link(p.join(dir.path, name)).createSync(target);
    link('to-folder', 'a');
    link('to-file', 'a/b/file');
    link('to-nothing', 'gone');
    link('a/b/up', '../..');
    link('itself', 'itself');
    final all = await same(dir.path);
    expect(all, contains('link ${dir.path}/to-nothing'));
    expect(all, contains('file ${dir.path}/to-folder/b/file'));
    expect(all, contains('link ${dir.path}/a/b/up/a/b/up'));
  }, testOn: '!windows');

  test('where a link leads is asked of the system, whatever a zone makes of '
      'it', () async {
    file('folder/file');
    Link(p.join(dir.path, 'link')).createSync('folder');
    final all = await IOOverrides.runZoned(
      () => said(listDirectory(dir)),
      fseGetTypeSync: (path, followLinks) => FileSystemEntityType.notFound,
    );
    expect(all, contains('directory ${dir.path}/link'));
  }, testOn: '!windows');

  test('a folder that begins with a byte order mark is no other', () async {
    file('folder/file');
    file('loop/file');
    Directory(p.join(dir.path, '\ufeffdata')).createSync();
    Link(p.join(dir.path, '\ufeffdata', 'link')).createSync('../folder');
    Link(p.join(dir.path, '\ufeffloop')).createSync('\ufeffloop');
    // Only from the folder above does the path begin with it.
    for (final (name, said) in [
      ('\ufeffdata', 'directory\n'),
      ('\ufeffloop', 'error\n'),
    ]) {
      final result = await Process.run(Platform.resolvedExecutable, [
        p.absolute('test', 'foundation', 'fixtures', 'listing_here.dart'),
        name,
      ], workingDirectory: dir.path);
      expect(result.stdout, said, reason: '${result.stderr}');
    }
  }, testOn: '!windows');

  test('a name that is no UTF-8 can be opened all the same', () async {
    final raw = Uint8List.fromList([...utf8.encode('${dir.path}/x'), 0xff]);
    File.fromRawPath(raw).writeAsStringSync('here');
    final entry = await listDirectory(dir).single;
    expect(await (entry as File).readAsString(), 'here');
  }, testOn: 'linux');

  test(
    'what a link leads to does not depend on the names on the way',
    () async {
      Uint8List raw(String name) => Uint8List.fromList([
        ...utf8.encode('${dir.path}/'),
        // `?` stands for a byte that is no UTF-8.
        for (final byte in utf8.encode(name)) byte == 0x3f ? 0xff : byte,
      ]);
      void link(String name, String target) =>
          Link.fromRawPath(raw(name)).createSync(target);
      file('folder/file');
      Directory.fromRawPath(raw('x?')).createSync();
      link('device', '/dev/null');
      link('to-folder?', 'folder');
      link('to-file?', 'folder/file');
      link('to-nothing?', 'gone');
      link('x?/up', '..');
      link('x?/to-folder', '../folder');
      // Its own name is UTF-8, where it leads is not.
      // Link takes no such target.
      await Process.run('sh', [
        '-c',
        r"ln -s $(printf 'x\377') to-x",
      ], workingDirectory: dir.path);
      final all = await same(dir.path);
      expect(all, contains('file ${dir.path}/device'));
      expect(all, contains('file ${dir.path}/to-folder\u{fffd}/file'));
      expect(all, contains('link ${dir.path}/to-nothing\u{fffd}'));
      expect(all, contains('file ${dir.path}/x\u{fffd}/to-folder/file'));
      expect(all, contains('link ${dir.path}/x\u{fffd}/up/x\u{fffd}/up'));
      expect(all, contains('file ${dir.path}/to-x/to-folder/file'));
    },
    testOn: 'linux',
  );

  test('a folder that is gone, and one that is a file, are the errors of '
      'dart:io', () async {
    file('file');
    expect(await same(p.join(dir.path, 'gone')), [startsWith('PathNotFound')]);
    expect(await same(p.join(dir.path, 'file')), hasLength(1));
    await expectLater(
      listDirectory(Directory(p.join(dir.path, 'gone'))).toList(),
      throwsA(isA<PathNotFoundException>()),
    );
  });

  test(
    'a listing goes on after a folder that it may not read',
    () async {
      for (final name in ['a', 'b', 'c', 'd']) {
        file('$name/file');
      }
      final closed = p.join(dir.path, 'b');
      Process.runSync('chmod', ['000', closed]);
      addTearDown(() => Process.runSync('chmod', ['700', closed]));
      final all = await same(dir.path);
      expect(all.where((line) => line.startsWith('file ')), hasLength(3));
      expect(all, contains(startsWith('PathAccessException')));
    },
    testOn: '!windows',
    skip: _isRoot ? 'root may read everything' : null,
  );

  test(
    'a listing that is left early closes its folders',
    () async {
      for (var i = 0; i < 400; i++) {
        file('a/b/$i');
      }
      // Other suites run in this process and close files of theirs meanwhile:
      // a listing that goes behind the links would look for one that is gone.
      int open() => [
        for (final entry in Directory(
          '/proc/self/fd',
        ).listSync(followLinks: false))
          if (_target(entry.path).startsWith(dir.path)) entry,
      ].length;
      var seen = 0;
      await for (final _ in listDirectory(dir, recursive: true)) {
        if (++seen == 10) {
          expect(open(), 3);
          break;
        }
      }
      expect(open(), 0);
    },
    testOn: 'linux',
    skip: listsUnsafely ? null : 'the listing is of dart:io',
  );

  test('the event loop runs between the parts', () async {
    for (var i = 0; i < 1000; i++) {
      file('$i');
    }
    var turns = 0;
    var listing = true;
    void turn() {
      turns++;
      if (listing) {
        Future<void>(turn);
      }
    }

    unawaited(Future<void>(turn));
    await listDirectory(dir).drain<void>();
    listing = false;
    expect(turns, greaterThan(5));
  });

  test('a directory of somebody else lists itself', () async {
    await IOOverrides.runZoned(() async {
      expect(await said(listDirectory(Directory('anywhere'))), ['file theirs']);
    }, createDirectory: _Theirs.new);
  });
}

final bool _isRoot =
    !Platform.isWindows &&
    '${Process.runSync('id', ['-u']).stdout}'.trim() == '0';

String _target(String path) {
  try {
    return Link(path).targetSync();
  } on FileSystemException {
    return '';
  }
}

final class _Theirs implements Directory {
  _Theirs(this.path);

  @override
  final String path;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => Stream.value(File('theirs'));

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
