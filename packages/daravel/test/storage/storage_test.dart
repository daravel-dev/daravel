import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

void main() {
  atomicStreamTests();
  moveTests();
  controlCharacterTests();
  test('normalizeDiskPath rejects traversal and absolute paths', () {
    expect(normalizeDiskPath('a/./b/../c.txt'), 'a/c.txt');
    expect(normalizeDiskPath(r'a\b.txt'), 'a/b.txt');
    expect(normalizeDiskPath(''), '');
    for (final bad in [
      '../x',
      'a/../../x',
      '/etc/passwd',
      r'C:\Windows',
      '..',
    ]) {
      expect(
        () => normalizeDiskPath(bad),
        throwsA(isA<StorageException>()),
        reason: bad,
      );
    }
  });

  group('LocalDisk', () {
    late Directory root;
    late LocalDisk disk;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('daravel_disk_');
      disk = LocalDisk(
        'local',
        root.path,
        baseUrl: 'https://cdn.test/storage/',
      );
    });

    tearDown(() => root.delete(recursive: true));

    test('put/get/append/copy/move/delete/size/lastModified', () async {
      await disk.put('docs/readme.txt', 'hello');
      await disk.put('bin/data.bin', [1, 2, 3]);
      expect(await disk.get('docs/readme.txt'), 'hello');
      expect(await disk.getBytes('bin/data.bin'), [1, 2, 3]);
      await disk.append('docs/readme.txt', 'world');
      expect(await disk.get('docs/readme.txt'), 'hello\nworld');
      expect(await disk.size('bin/data.bin'), 3);
      expect(
        (await disk.lastModified('bin/data.bin')).isAfter(DateTime.utc(2020)),
        isTrue,
      );
      await disk.copy('docs/readme.txt', 'copy/readme.txt');
      await disk.move('copy/readme.txt', 'moved/readme.txt');
      expect(await disk.exists('copy/readme.txt'), isFalse);
      expect(await disk.exists('moved/readme.txt'), isTrue);
      await disk.putStream(
        'stream.txt',
        Stream.fromIterable([utf8.encode('ab'), utf8.encode('c')]),
      );
      expect(await utf8.decodeStream(disk.readStream('stream.txt')), 'abc');
      expect(await disk.delete(['stream.txt', 'nope.txt']), isFalse);
      expect(await disk.missing('stream.txt'), isTrue);
      expect(() => disk.get('nope.txt'), throwsA(isA<StorageException>()));
      expect(
        File(p.join(root.path, 'docs', 'readme.txt')).existsSync(),
        isTrue,
      );
    });

    test('listing, directories, urls and traversal guard', () async {
      await disk.put('a/1.txt', '1');
      await disk.put('a/b/2.txt', '2');
      await disk.put('top.txt', 't');
      expect(await disk.files(), ['top.txt']);
      expect(await disk.files('a'), ['a/1.txt']);
      expect(await disk.allFiles('a'), ['a/1.txt', 'a/b/2.txt']);
      expect(await disk.directories(), ['a']);
      expect(await disk.directories('', true), ['a', 'a/b']);
      expect(
        disk.url('a/my file.txt'),
        'https://cdn.test/storage/a/my%20file.txt',
      );
      expect(
        () => disk.put('../escape.txt', 'x'),
        throwsA(isA<StorageException>()),
      );
      expect(() => disk.deleteDirectory(''), throwsA(isA<StorageException>()));
      expect(await disk.deleteDirectory('a'), isTrue);
      expect(root.listSync(recursive: true).map((e) => p.basename(e.path)), [
        'top.txt',
      ], reason: 'the directories in it as well');
      expect(
        () => LocalDisk('private', root.path).url('x'),
        throwsA(isA<StorageException>()),
      );
    });
  });

  test('MemoryDisk mirrors the API and offers assertions', () async {
    final disk = MemoryDisk('avatars', baseUrl: '/storage/avatars');
    await disk.put('u/1.png', [9]);
    await disk.put('u/2/thumb.png', [8]);
    await disk.makeDirectory('empty');
    disk.assertExists(['u/1.png', 'u/2/thumb.png']);
    disk.assertMissing('u/3.png');
    expect(await disk.files('u'), ['u/1.png']);
    expect(await disk.directories(), ['empty', 'u']);
    expect(disk.url('u/1.png'), '/storage/avatars/u/1.png');
    await disk.append('log.txt', 'a');
    await disk.append('log.txt', 'b');
    disk.assertExists('log.txt', 'a\nb');
    expect(() => disk.assertExists('u/3.png'), throwsStateError);
    expect(await disk.deleteDirectory('u'), isTrue);
    disk.assertDirectoryEmpty('u');
    // As LocalDisk: a fake must not accept what the real disk refuses.
    await expectLater(
      disk.deleteDirectory(''),
      throwsA(isA<StorageException>()),
    );
    await expectLater(
      disk.deleteDirectory('./'),
      throwsA(isA<StorageException>()),
    );
    disk.assertExists('log.txt');
  });

  test('manager, facade fake and storage:link', () async {
    final base = await Directory.systemTemp.createTemp('daravel_app_');
    addTearDown(() => base.delete(recursive: true));
    final app = Application.configure(basePath: base.path).withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
      'APP_URL': 'https://example.test',
    }).create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await Storage.put('private.txt', 'secret');
      expect(
        File(p.join(base.path, 'storage', 'app', 'private', 'private.txt'))
            .existsSync(),
        isTrue,
      );
      await Storage.disk('public').put('avatars/a.png', [1]);
      expect(
        Storage.disk('public').url('avatars/a.png'),
        'https://example.test/storage/avatars/a.png',
      );
      expect(() => Storage.disk('s3'), throwsA(isA<ConfigException>()));

      final fake = Storage.fake('public');
      await Storage.disk('public').put('x.txt', 'y');
      fake.assertExists('x.txt', 'y');
      expect(
        File(p.join(base.path, 'storage', 'app', 'public', 'x.txt'))
            .existsSync(),
        isFalse,
      );

      try {
        final created = await Storage.manager.link();
        expect(created, ['public/storage']);
        expect(
          await Link(p.join(base.path, 'public', 'storage')).exists(),
          isTrue,
        );
        expect(await Storage.manager.link(), isEmpty);
      } on FileSystemException catch (e) {
        // Windows without Developer Mode: a privilege is not held.
        if (!Platform.isWindows || e.osError?.errorCode != 1314) {
          rethrow;
        }
        markTestSkipped('Symlinks unavailable: ${e.message}');
      }
    });
  });
}

void controlCharacterTests() {
  test('a control character in a path is refused (NUL truncation)', () {
    for (final path in ['report.pdf\u0000.txt', 'a\nb', 'dir/\x7fx']) {
      expect(() => normalizeDiskPath(path), throwsA(isA<StorageException>()));
    }
    expect(normalizeDiskPath('report.pdf'), 'report.pdf');
  });
}

void atomicStreamTests() {
  test('a stream that fails leaves no file and no temporary', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_put_stream');
    addTearDown(() => dir.deleteSync(recursive: true));
    final disk = LocalDisk('local', dir.path);
    Stream<List<int>> failing() async* {
      yield [1, 2, 3];
      throw StateError('upload reset');
    }

    await expectLater(
      disk.putStream('up/file.bin', failing()),
      throwsStateError,
    );
    expect(
      await disk.exists('up/file.bin'),
      isFalse,
      reason: 'not half a file',
    );
    expect(
      dir.listSync(recursive: true).whereType<File>(),
      isEmpty,
      reason: 'no temporary left behind',
    );
    await disk.putStream('up/file.bin', Stream.value(utf8.encode('ok')));
    expect(await disk.get('up/file.bin'), 'ok');
  });

  test('two writers of one file in the same microsecond do not share a '
      'temporary file', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_put_names');
    addTearDown(() => dir.deleteSync(recursive: true));
    final disk = LocalDisk('local', dir.path);
    // Another process writes the file while this stream is on its way. Had
    // it started in the same microsecond, a temporary file named after the
    // time alone would be its file too: written over, then renamed away.
    Stream<List<int>> body() async* {
      yield utf8.encode('mine, ');
      for (final file in dir.listSync().whereType<File>()) {
        if (RegExp(r'^a\.txt\.\d+\.tmp$').hasMatch(p.basename(file.path))) {
          file
            ..writeAsStringSync('theirs')
            ..renameSync(p.join(dir.path, 'a.txt'));
        }
      }
      yield utf8.encode('whole');
    }

    await disk.putStream('a.txt', body());
    expect(await disk.get('a.txt'), 'mine, whole');

    final names = <String>[];
    await IOOverrides.runZoned(
      () async {
        await disk.put('b.txt', 'b');
        await disk.putStream('b.txt', Stream.value(utf8.encode('b')));
      },
      createFile: (path) {
        names.add(p.basename(path));
        return Zone.root.run(() => File(path));
      },
    );
    final temporary = names.where((name) => name.endsWith('.tmp')).toList();
    expect(temporary, hasLength(2));
    expect(temporary, everyElement(isNot(matches(r'^b\.txt\.\d+\.tmp$'))));
    expect(await disk.files(), ['a.txt', 'b.txt']);
  });

  group('a write that fails while its temporary file cannot be deleted yet, '
      'as on Windows', () {
    late Directory dir;
    late LocalDisk disk;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('daravel_put_held');
      disk = LocalDisk('local', dir.path);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    List<String> left() => [
      for (final file in dir.listSync(recursive: true).whereType<File>())
        file.path,
    ];

    /// Runs [body] with temporary files whose first [refusals] deletes fail.
    Future<List<_HeldFile>> held(
      int refusals,
      Future<void> Function() body,
    ) async {
      final files = <_HeldFile>[];
      final outside = Zone.current;
      await IOOverrides.runZoned(
        body,
        createFile: (path) {
          final file = outside.run(() => File(path));
          if (!path.endsWith('.tmp')) {
            return file;
          }
          files.add(_HeldFile(file, refusals));
          return files.last;
        },
      );
      return files;
    }

    Stream<List<int>> failing() async* {
      yield [1, 2, 3];
      throw StateError('upload reset');
    }

    test('putStream: closed first, then deleted, and the first error comes '
        'out', () async {
      final files = await held(
        2,
        () => expectLater(
          disk.putStream('up/file.bin', failing()),
          throwsStateError,
        ),
      );
      expect(files.single.deletedOpen, isFalse);
      expect(files.single.refusals, 0);
      expect(left(), isEmpty);
    });

    test('put: the same', () async {
      // A directory in the way: the rename fails.
      Directory(p.join(dir.path, 'taken')).createSync();
      final files = await held(
        2,
        () => expectLater(
          disk.put('taken', 'x'),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              isNot('held'),
            ),
          ),
        ),
      );
      expect(files.single.refusals, 0);
      expect(left(), isEmpty);
    });

    test('one that is never let go: the first error still', () async {
      await held(1000, () async {
        await expectLater(
          disk.putStream('up/file.bin', failing()),
          throwsStateError,
        );
        await expectLater(
          disk.put('up/file.bin', Object()),
          throwsA(isNot(isA<FileSystemException>())),
        );
      });
      expect(await disk.exists('up/file.bin'), isFalse);
    });

    test('a write that fails ends the stream, without waiting for its '
        'cancel', () async {
      var cancelled = false;
      // ignore: close_sinks (cancelled, which is what is tested)
      final chunks = StreamController<List<int>>(
        onCancel: () {
          cancelled = true;
          return Completer<void>().future;
        },
      )..add([1]);
      _HeldFile.full = true;
      addTearDown(() => _HeldFile.full = false);
      await held(
        0,
        () => expectLater(
          disk
              .putStream('a.bin', chunks.stream)
              .timeout(const Duration(seconds: 10)),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              'disk full',
            ),
          ),
        ),
      );
      expect(cancelled, isTrue);
      expect(left(), isEmpty);
    });
  });
}

/// `LocalDisk.move` where a plain rename does not do: an error leaves both
/// files as they were.
void moveTests() {
  group('LocalDisk.move without a rename', () {
    late Directory dir;
    late LocalDisk disk;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('daravel_move');
      disk = LocalDisk('local', dir.path);
      for (final (path, text) in [('in/a.txt', 'new'), ('out/b.txt', 'old')]) {
        File(p.join(dir.path, path))
          ..createSync(recursive: true)
          ..writeAsStringSync(text);
      }
    });
    tearDown(() => deleteTempDirectory(dir));

    /// Every file of the disk, temporary ones too, with its text.
    Map<String, String> all() => {
      for (final file in dir.listSync(recursive: true).whereType<File>())
        p.posix.joinAll(p.split(p.relative(file.path, from: dir.path))): file
            .readAsStringSync(),
    };
    const before = {'in/a.txt': 'new', 'out/b.txt': 'old'};

    /// Moves `in/a.txt` to [to], with [refuse] asked before each step.
    Future<void> move(String to, _Refuse refuse) {
      final outside = Zone.current;
      return IOOverrides.runZoned(
        () => disk.move('in/a.txt', to),
        createFile: (path) =>
            _RefusingFile(outside.run(() => File(path)), refuse, dir.path),
      );
    }

    const denied = PathAccessException('', OSError('denied', 13), 'denied');
    const elsewhere = FileSystemException('', '', OSError('other device', 18));
    const full = FileSystemException('', '', OSError('no space left', 28));

    for (final to in ['out/b.txt', 'out/none.txt']) {
      test('to another file system, onto $to: moved', () async {
        await move(
          to,
          (step, from, onto) =>
              step == 'rename' && p.dirname(from) != p.dirname(onto)
              ? elsewhere
              : null,
        );
        expect(all(), {...before, to: 'new'}..remove('in/a.txt'));
      });

      test('a source that can be read and not deleted, onto $to: the error, '
          'and both as they were', () async {
        await expectLater(
          move(
            to,
            (step, from, _) =>
                step != 'copy' && from == 'in/a.txt' ? denied : null,
          ),
          throwsA(same(denied)),
        );
        expect(all(), before);
      });

      test('a disk that is full, onto $to: the error, and both as they '
          'were', () async {
        await expectLater(
          move(
            to,
            (step, from, onto) => step == 'copy'
                ? full
                : p.dirname(from) != p.dirname(onto)
                ? elsewhere
                : null,
          ),
          throwsA(same(full)),
        );
        expect(all(), before);
      });
    }

    test('a target that can be written and not replaced, as that of '
        'another user in a sticky directory: written', () async {
      await move(
        'out/b.txt',
        (step, _, onto) =>
            step == 'rename' && onto == 'out/b.txt' ? denied : null,
      );
      expect(all(), {'out/b.txt': 'new'});
    });

    test('a target beside which no file can be made: written', () async {
      await move(
        'out/b.txt',
        (step, _, onto) =>
            step == 'rename' && onto == 'out/b.txt' ||
                step == 'copy' && onto != 'out/b.txt'
            ? denied
            : null,
      );
      expect(all(), {'out/b.txt': 'new'});
    });

    test('a target that can be neither replaced nor written: the error, and '
        'both as they were', () async {
      await expectLater(
        move(
          'out/b.txt',
          (step, _, onto) =>
              step != 'delete' && onto == 'out/b.txt' ? denied : null,
        ),
        throwsA(same(denied)),
      );
      expect(all(), before);
    });

    test('a directory as the target: the error, and both as they '
        'were', () async {
      await expectLater(
        disk.move('in/a.txt', 'out'),
        throwsA(isA<FileSystemException>()),
      );
      expect(all(), before);
    });

    test('between two real file systems', () async {
      final other = Directory('/dev/shm').createTempSync('daravel_move');
      addTearDown(() => deleteTempDirectory(other));
      Link(p.join(dir.path, 'far')).createSync(other.path);
      final far = File(p.join(other.path, 'c.txt'))..writeAsStringSync('old');
      try {
        File(p.join(dir.path, 'probe'))
          ..createSync()
          ..renameSync(p.join(other.path, 'probe'));
        markTestSkipped('/dev/shm and ${dir.path} are one file system');
        return;
      } on FileSystemException {
        File(p.join(dir.path, 'probe')).deleteSync();
      }
      await disk.move('in/a.txt', 'far/c.txt');
      expect(far.readAsStringSync(), 'new');
      expect(other.listSync(), hasLength(1), reason: 'nothing temporary');
      expect(all(), {'out/b.txt': 'old', 'far/c.txt': 'new'});
    }, testOn: 'linux');

    test('a source that is open: the error, and both as they were', () async {
      final open = File(p.join(dir.path, 'in', 'a.txt')).openSync();
      addTearDown(open.closeSync);
      for (final to in ['out/b.txt', 'out/none.txt']) {
        await expectLater(
          disk.move('in/a.txt', to),
          throwsA(isA<FileSystemException>()),
        );
        expect(all(), before);
      }
    }, testOn: 'windows');

    test('onto a file that is open: the error, and both as they '
        'were', () async {
      final open = File(p.join(dir.path, 'out', 'b.txt')).openSync();
      addTearDown(open.closeSync);
      await expectLater(
        disk.move('in/a.txt', 'out/b.txt'),
        throwsA(isA<FileSystemException>()),
      );
      expect(all(), before);
    }, testOn: 'windows');

    /// Copies `in/a.txt` onto `out/b.txt`, with [refuse] asked before each
    /// step.
    Future<void> copy(_Refuse refuse) {
      final outside = Zone.current;
      return IOOverrides.runZoned(
        () => disk.copy('in/a.txt', 'out/b.txt'),
        createFile: (path) =>
            _RefusingFile(outside.run(() => File(path)), refuse, dir.path),
      );
    }

    const copied = {'in/a.txt': 'new', 'out/b.txt': 'new'};

    test('a copy onto a file does not write into it, where a process that '
        'is killed leaves half of one', () async {
      await copy(
        (step, _, onto) => step == 'copy' && onto == 'out/b.txt' ? full : null,
      );
      expect(all(), copied);
    });

    test(
      'a copy to a disk that is full: the error, and the old file',
      () async {
        await expectLater(
          copy((step, _, _) => step == 'copy' ? full : null),
          throwsA(same(full)),
        );
        expect(all(), before);
      },
    );

    test('a copy onto a file that can be written and not replaced, or beside '
        'which no file can be made: written', () async {
      for (final refused in ['rename', 'copy']) {
        File(p.join(dir.path, 'out', 'b.txt')).writeAsStringSync('old');
        await copy(
          (step, _, onto) =>
              step == refused && (step == 'rename' || onto != 'out/b.txt')
              ? denied
              : null,
        );
        expect(all(), copied, reason: refused);
      }
    });

    test('who reads a file while another is copied onto it reads the old '
        'one to its end', () async {
      final open = File(p.join(dir.path, 'out', 'b.txt')).openSync();
      addTearDown(open.closeSync);
      await disk.copy('in/a.txt', 'out/b.txt');
      expect(utf8.decode(open.readSync(10)), 'old');
      expect(all(), copied);
    }, testOn: '!windows');
  });
}

/// The error of [step] (`rename`, `copy` or `delete`) of [from], onto [onto]
/// for the first two; null lets it happen. Paths are those on the disk.
typedef _Refuse = FileSystemException? Function(
  String step,
  String from,
  String onto,
);

/// A file of the disk in [root] some of whose steps fail, as [refuse] says.
final class _RefusingFile implements File {
  _RefusingFile(this.file, this.refuse, this.root);

  final File file;
  final _Refuse refuse;
  final String root;

  FileSystemException? _error(String step, [String? onto]) =>
      refuse(step, _onDisk(path), onto == null ? '' : _onDisk(onto));

  String _onDisk(String path) =>
      p.posix.joinAll(p.split(p.relative(path, from: root)));

  @override
  String get path => file.path;

  @override
  Directory get parent => file.parent;

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileStat> stat() => file.stat();

  @override
  Future<File> rename(String newPath) async =>
      switch (_error('rename', newPath)) {
        final error? => throw error,
        null => await file.rename(newPath),
      };

  @override
  Future<File> copy(String newPath) async {
    final error = _error('copy', newPath);
    if (error == null) {
      return file.copy(newPath);
    }
    if (error is! PathAccessException) {
      // As `File.copy` does when it fails half way.
      final half = Zone.root.run(() => File(newPath));
      if (half.existsSync()) {
        half.deleteSync();
      }
    }
    throw error;
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      switch (_error('delete')) {
        final error? => throw error,
        null => await file.delete(recursive: recursive),
      };

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A temporary file that another handle holds: it cannot be deleted while
/// it is open, nor the first [refusals] times after that.
final class _HeldFile implements File {
  _HeldFile(this._file, this.refusals);

  /// Whether nothing can be written.
  static bool full = false;

  final File _file;
  int refusals;
  bool _open = false;

  /// Whether a delete came before the file was closed.
  bool deletedOpen = false;

  @override
  String get path => _file.path;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<File> rename(String newPath) => _file.rename(newPath);

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => _file.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  IOSink openWrite({
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
  }) => _file.openWrite(mode: mode, encoding: encoding);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final handle = await _file.open(mode: mode);
    _open = true;
    return _HeldHandle(this, handle);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    deletedOpen = deletedOpen || _open;
    if (_open || refusals > 0) {
      refusals--;
      throw FileSystemException('held', path, const OSError('in use', 32));
    }
    return _file.delete();
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A handle that takes a moment to close.
final class _HeldHandle implements RandomAccessFile {
  _HeldHandle(this._of, this._handle);

  final _HeldFile _of;
  final RandomAccessFile _handle;

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async => _HeldFile.full
      ? throw FileSystemException('disk full', _of.path)
      : await _handle.writeFrom(buffer, start, end);

  @override
  Future<void> close() async {
    await _handle.close();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _of._open = false;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
