import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/src/http/multipart.dart';
import 'package:test/test.dart';

const _boundary = 'XX';
const _chunk = 64 * 1024;

/// A disk slower than the network: it takes a chunk each turn of the event
/// loop, where the body brings many.
final class _SlowDisk implements StreamConsumer<List<int>> {
  int written = 0;
  Object? fails;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      await Future<void>.delayed(const Duration(microseconds: 100));
      if (fails case final error?) {
        throw error;
      }
      written += chunk.length;
    }
  }

  @override
  Future<void> close() async {}
}

final class _SlowFile implements File {
  _SlowFile(this.path, this._disk);

  final _SlowDisk _disk;

  @override
  final String path;

  @override
  IOSink openWrite({
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
  }) => IOSink(_disk);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async => this;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _SlowDisk disk;
  late int read;
  late int ahead;

  setUp(() {
    disk = _SlowDisk();
    read = ahead = 0;
  });

  /// An upload of [chunks] chunks; [ahead] is the most that was read of it
  /// and not written yet.
  Stream<List<int>> upload(int chunks) async* {
    yield utf8.encode(
      '--$_boundary\r\n'
      'content-disposition: form-data; name="f"; filename="big.bin"\r\n'
      'content-type: application/octet-stream\r\n\r\n',
    );
    final chunk = List.filled(_chunk, 0x61);
    for (var i = 0; i < chunks; i++) {
      read += _chunk;
      ahead = max(ahead, read - disk.written);
      yield chunk;
    }
    yield utf8.encode('\r\n--$_boundary--\r\n');
  }

  Future<MultipartBody> parse(Stream<List<int>> body) => IOOverrides.runZoned(
    () => parseMultipart(body, _boundary, tempDirectory: Directory('/none')),
    createFile: (path) => _SlowFile(path, disk),
  );

  test('an upload waits for the disk', () async {
    final body = await parse(upload(400));
    expect(body.files.single.size, 400 * _chunk);
    expect(disk.written, 400 * _chunk);
    expect(ahead, lessThan(4 * 1024 * 1024));
  });

  test('a disk that fails while the upload waits for it fails it', () async {
    disk.fails = const FileSystemException('No space left on device');
    await expectLater(
      parse(upload(400)),
      throwsA(isA<FileSystemException>()),
    ).timeout(const Duration(seconds: 20));
    expect(read, lessThan(4 * 1024 * 1024));
  });

  test('a disk that has failed before the upload waits for it', () async {
    disk.fails = const FileSystemException('No space left on device');
    Stream<List<int>> slow() async* {
      await for (final chunk in upload(400)) {
        yield chunk;
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    await expectLater(
      parse(slow()),
      throwsA(isA<FileSystemException>()),
    ).timeout(const Duration(seconds: 10));
    expect(read, lessThan(4 * 1024 * 1024));
  });

  test('a body that fails while the upload waits for the disk', () async {
    const lost = SocketException('Connection reset');
    Stream<List<int>> cut() async* {
      yield* upload(100).take(90);
      throw lost;
    }

    await expectLater(
      parse(cut()),
      throwsA(isA<Exception>()),
    ).timeout(const Duration(seconds: 20));
  });
}
