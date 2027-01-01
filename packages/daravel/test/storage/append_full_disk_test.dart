import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// `Storage.append` on a disk that takes the half of it.
void main() {
  late Directory directory;
  late LocalDisk disk;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('daravel_append_full_');
    disk = LocalDisk('local', directory.path);
  });
  tearDown(() => deleteTempDirectory(directory));

  Future<void> appendOnFullDisk(String path, String contents) {
    final outside = Zone.current;
    return IOOverrides.runZoned(
      () => expectLater(
        disk.append(path, contents),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            'disk full',
          ),
        ),
      ),
      createFile: (path) => _FullFile(outside.run(() => File(path))),
    );
  }

  test('leaves the file as it was, and the next one is whole', () async {
    await disk.put('log.csv', '1;one');
    await appendOnFullDisk('log.csv', '2;two and more');
    expect(await disk.get('log.csv'), '1;one');

    await disk.append('log.csv', '2;two and more');
    expect(await disk.get('log.csv'), '1;one\n2;two and more');
  });

  test('of a new file leaves nothing of it', () async {
    await appendOnFullDisk('new.csv', '1;one and more');
    await disk.append('new.csv', '1;one and more');
    expect(
      File(p.join(directory.path, 'new.csv')).readAsStringSync(),
      '1;one and more',
    );
  });
}

/// A file on a disk that has room for half of each text.
final class _FullFile implements File {
  _FullFile(this._file);

  final File _file;

  @override
  String get path => _file.path;

  @override
  Directory get parent => _file.parent;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<int> length() => _file.length();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _file.open(mode: mode);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    final half = contents.substring(0, contents.length ~/ 2);
    await _file.writeAsString(half, mode: mode, flush: flush);
    throw FileSystemException('disk full', path);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
