import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

  /// Appends while the disk takes half of it; [meanwhile] comes before the
  /// error of that.
  Future<void> appendOnFullDisk(
    String path,
    String contents, {
    void Function()? meanwhile,
  }) {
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
      createFile: (path) => _FullFile(
        outside.run(() => File(path)),
        meanwhile == null ? null : () => outside.run(meanwhile),
      ),
    );
  }

  test('leaves the file as it was, and the next one is whole', () async {
    await disk.put('log.csv', '1;one');
    await appendOnFullDisk('log.csv', '2;two and more');
    expect(await disk.get('log.csv'), '1;one');

    await disk.append('log.csv', '2;two and more');
    expect(await disk.get('log.csv'), '1;one\n2;two and more');
  });

  test('cuts nothing off the file that has its name by then', () async {
    await disk.put('log.csv', '1;one');
    final log = File(p.join(directory.path, 'log.csv'));
    await appendOnFullDisk(
      'log.csv',
      '2;two and more',
      meanwhile: () {
        log.renameSync('${log.path}.1');
        log.writeAsStringSync('written by another');
      },
    );
    expect(log.readAsStringSync(), 'written by another');
    expect(File('${log.path}.1').readAsStringSync(), '1;one');
  }, testOn: '!windows');

  test('cuts nothing off that another wrote behind it', () async {
    await disk.put('log.csv', '1;one');
    await appendOnFullDisk(
      'log.csv',
      '2;two and more',
      meanwhile: () =>
          File(p.join(directory.path, 'log.csv'))
              .writeAsStringSync('\n3;three', mode: FileMode.append),
    );
    expect(await disk.get('log.csv'), '1;one\n2;two \n3;three');
  });

  test('adds nothing to a file that was emptied meanwhile', () async {
    await disk.put('log.csv', '1;one');
    await appendOnFullDisk(
      'log.csv',
      '2;two and more',
      meanwhile: () =>
          File(p.join(directory.path, 'log.csv')).writeAsStringSync(''),
    );
    expect(await disk.get('log.csv'), isEmpty);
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
  _FullFile(this._file, this._meanwhile);

  final File _file;
  final void Function()? _meanwhile;

  @override
  String get path => _file.path;

  @override
  Directory get parent => _file.parent;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<int> length() => _file.length();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _FullHandle(await _file.open(mode: mode), _meanwhile);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    final half = contents.substring(0, contents.length ~/ 2);
    await _file.writeAsString(half, mode: mode, flush: flush);
    _meanwhile?.call();
    throw FileSystemException('disk full', path);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FullHandle implements RandomAccessFile {
  _FullHandle(this._handle, this._meanwhile);

  final RandomAccessFile _handle;
  final void Function()? _meanwhile;

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async {
    await _handle.writeFrom(buffer, 0, buffer.length ~/ 2);
    _meanwhile?.call();
    throw FileSystemException('disk full', _handle.path);
  }

  @override
  Future<int> length() => _handle.length();

  @override
  Future<RandomAccessFile> setPosition(int position) =>
      _handle.setPosition(position);

  @override
  Future<Uint8List> read(int count) => _handle.read(count);

  @override
  Future<RandomAccessFile> truncate(int length) => _handle.truncate(length);

  @override
  Future<RandomAccessFile> flush() => _handle.flush();

  @override
  Future<void> close() => _handle.close();

  @override
  Future<RandomAccessFile> lock([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) => _handle.lock(mode, start, end);

  @override
  Future<RandomAccessFile> unlock([int start = 0, int end = -1]) =>
      _handle.unlock(start, end);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
