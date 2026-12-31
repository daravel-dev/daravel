import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A disk that cannot be written: full, read-only, or out of reach.
final class _ReadOnly implements Disk {
  @override
  Future<bool> exists(String path) async => false;

  @override
  Future<void> put(String path, Object contents) async =>
      throw const FileSystemException('read-only');

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) async =>
      throw const FileSystemException('read-only');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A disk that answers once, that it has no such file, and then goes down.
final class _Down implements Disk {
  int asked = 0;

  @override
  Future<bool> exists(String path) async =>
      asked++ > 0 ? throw const SocketException('down') : false;

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) async =>
      throw const SocketException('down');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A disk whose texts are not in UTF-8.
final class _Latin1 implements Disk {
  _Latin1(this._disk);
  final Disk _disk;

  @override
  Future<String> get(String path) async =>
      latin1.decode(await _disk.getBytes(path));

  @override
  Future<Uint8List> getBytes(String path) => _disk.getBytes(path);

  @override
  Future<bool> exists(String path) => _disk.exists(path);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A disk that has read a file and does not hand it over yet.
final class _Paused implements Disk {
  _Paused(this._disk) {
    pause();
  }

  final Disk _disk;
  late Completer<void> reached;
  late Completer<void> goOn;

  void pause() {
    reached = Completer<void>();
    goOn = Completer<void>();
  }

  Future<T> _after<T>(Future<T> reading) async {
    final read = await reading;
    if (!reached.isCompleted) {
      reached.complete();
    }
    await goOn.future;
    return read;
  }

  @override
  Future<String> get(String path) => _after(_disk.get(path));

  @override
  Future<Uint8List> getBytes(String path) => _after(_disk.getBytes(path));

  @override
  Stream<List<int>> readStream(String path) async* {
    yield await _after(_disk.getBytes(path));
  }

  /// Runs before an answer whether a file exists: a slow disk.
  Future<void> Function() beforeExists = () async {};

  @override
  Future<bool> exists(String path) async {
    final exists = await _disk.exists(path);
    await beforeExists();
    return exists;
  }

  @override
  Future<bool> delete(Object paths) => _disk.delete(paths);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late MemoryDisk primary;
  late MemoryDisk fallback;
  late ReadThroughDisk disk;

  setUp(() async {
    primary = MemoryDisk('new');
    fallback = MemoryDisk('old');
    disk = ReadThroughDisk(primary: primary, fallback: fallback);
    await fallback.put('old.txt', 'from the old disk');
  });

  test('a read falls back, then the file is on the primary', () async {
    expect(await disk.get('old.txt'), 'from the old disk');
    expect(await primary.get('old.txt'), 'from the old disk');
  });

  test('bytes and streams promote too', () async {
    expect(utf8.decode(await disk.getBytes('old.txt')), 'from the old disk');
    await fallback.put('s.txt', 'stream');
    final bytes = await disk.readStream('s.txt').expand((c) => c).toList();
    expect(utf8.decode(bytes), 'stream');
    expect(await primary.exists('s.txt'), isTrue);
  });

  test('a failed promotion does not fail the read', () async {
    final broken = ReadThroughDisk(primary: _ReadOnly(), fallback: fallback);
    expect(await broken.get('old.txt'), 'from the old disk');
    expect(utf8.decode(await broken.getBytes('old.txt')), 'from the old disk');
    final bytes = await broken.readStream('old.txt').expand((c) => c).toList();
    expect(utf8.decode(bytes), 'from the old disk');
  });

  test('a primary that goes down does not fail the stream either', () async {
    final down = _Down();
    for (final promote in [true, false]) {
      down.asked = 0;
      final disk = ReadThroughDisk(
        primary: down,
        fallback: fallback,
        promote: promote,
      );
      final bytes = await disk.readStream('old.txt').expand((c) => c).toList();
      expect(
        utf8.decode(bytes),
        'from the old disk',
        reason: 'promote: $promote',
      );
    }
  });

  test('unless it should', () {
    final strict = ReadThroughDisk(
      primary: _ReadOnly(),
      fallback: fallback,
      throwOnPromotionFailure: true,
    );
    expect(strict.get('old.txt'), throwsA(isA<FileSystemException>()));
  });

  test('the primary wins', () async {
    await primary.put('old.txt', 'newer');
    expect(await disk.get('old.txt'), 'newer');
    expect(await fallback.get('old.txt'), 'from the old disk');
  });

  test('without promotion the primary stays empty', () async {
    final plain = ReadThroughDisk(
      primary: primary,
      fallback: fallback,
      promote: false,
    );
    expect(await plain.get('old.txt'), 'from the old disk');
    expect(await primary.exists('old.txt'), isFalse);
  });

  test('existence and metadata see both disks', () async {
    expect(await disk.exists('old.txt'), isTrue);
    expect(await disk.missing('nope.txt'), isTrue);
    expect(await disk.size('old.txt'), 17);
    expect(await primary.exists('old.txt'), isFalse, reason: 'no read yet');
  });

  test('writes go to the primary only', () async {
    await disk.put('new.txt', 'x');
    expect(await primary.exists('new.txt'), isTrue);
    expect(await fallback.exists('new.txt'), isFalse);
  });

  test('a deleted file does not come back from the fallback', () async {
    await disk.get('old.txt');
    expect(await disk.delete('old.txt'), isTrue);
    expect(await disk.exists('old.txt'), isFalse);
    expect(await disk.delete('nope.txt'), isFalse);
  });

  test('delete takes a list', () async {
    await primary.put('a.txt', 'a');
    expect(await disk.delete(['a.txt', 'old.txt']), isTrue);
    expect(await disk.exists('a.txt'), isFalse);
    expect(await disk.exists('old.txt'), isFalse);
  });

  test('deleteDirectory answers for either disk', () async {
    await fallback.put('dir/a.txt', 'a');
    expect(await disk.deleteDirectory('dir'), isTrue);
    expect(await disk.exists('dir/a.txt'), isFalse);
    await primary.put('dir/b.txt', 'b');
    expect(await disk.deleteDirectory('dir'), isTrue);
    expect(await disk.exists('dir/b.txt'), isFalse);
    expect(await disk.deleteDirectory('dir'), isFalse);
  });

  test('move leaves nothing on the fallback', () async {
    await disk.move('old.txt', 'moved.txt');
    expect(await disk.exists('old.txt'), isFalse);
    expect(await primary.get('moved.txt'), 'from the old disk');
  });

  test('copy and append reach a file still on the fallback', () async {
    await disk.copy('old.txt', 'copy.txt');
    expect(await primary.get('copy.txt'), 'from the old disk');
    await fallback.put('log.txt', 'one');
    await disk.append('log.txt', 'two');
    expect(await primary.get('log.txt'), contains('two'));
    expect(await primary.get('log.txt'), startsWith('one'));
  });

  test('a read of a file on neither disk fails', () {
    expect(disk.get('nope.txt'), throwsA(isA<StorageException>()));
  });

  group('while a file is on its way up', () {
    late _Paused paused;

    setUp(() {
      paused = _Paused(fallback);
      disk = ReadThroughDisk(primary: primary, fallback: paused);
    });

    final reads = <String, Future<Object?> Function()>{
      'get': () => disk.get('old.txt'),
      'getBytes': () => disk.getBytes('old.txt'),
      'readStream': () => disk.readStream('old.txt').toList(),
    };
    for (final MapEntry(key: name, value: read) in reads.entries) {
      test('$name leaves what is written meanwhile', () async {
        final reading = read();
        await paused.reached.future;
        await disk.put('old.txt', 'new');
        paused.goOn.complete();
        await reading;
        expect(await disk.get('old.txt'), 'new');
      });

      test('$name does not bring back what is deleted meanwhile', () async {
        final reading = read();
        await paused.reached.future;
        await disk.delete('old.txt');
        paused.goOn.complete();
        try {
          await reading;
        } on StorageException {
          // The stream was given up before it had answered anything.
        }
        expect(await disk.exists('old.txt'), isFalse);
      });
    }
    test('what is written while the fallback is asked again stays', () async {
      paused.goOn.complete();
      for (final MapEntry(key: name, value: read) in reads.entries) {
        await primary.delete('old.txt');
        paused.beforeExists = () => primary.put('old.txt', 'new');
        await read();
        expect(await primary.get('old.txt'), 'new', reason: name);
      }
    });

    test('an append and a copy take what is written meanwhile', () async {
      final appending = disk.append('old.txt', 'line');
      await paused.reached.future;
      await disk.put('old.txt', 'new');
      paused.goOn.complete();
      await appending;
      expect(await disk.get('old.txt'), 'new\nline');

      await fallback.put('b.txt', 'old');
      paused.pause();
      final copying = disk.copy('b.txt', 'c.txt');
      await paused.reached.future;
      await disk.put('b.txt', 'new');
      paused.goOn.complete();
      await copying;
      expect(await disk.get('c.txt'), 'new');
      expect(await disk.get('b.txt'), 'new');
    });
  });
  test('what is no text for the fallback does not move up as one', () async {
    await fallback.put('report.csv', [0xff, 0x41]);
    await expectLater(disk.get('report.csv'), throwsFormatException);
    expect(await primary.exists('report.csv'), isFalse);
    await fallback.put('report.csv', 'mended');
    expect(await disk.get('report.csv'), 'mended');
  });

  test('the fallback reads its own text', () async {
    final old = _Latin1(fallback);
    await fallback.put('report.csv', [0xe9, 0x41]);
    final disk = ReadThroughDisk(primary: primary, fallback: old);
    expect(await disk.get('report.csv'), 'éA');
    expect(await primary.getBytes('report.csv'), [0xe9, 0x41]);
  });

  test('a text read from the fallback moves up byte for byte', () async {
    // With a byte order mark, which the text does not have.
    final bytes = [0xef, 0xbb, 0xbf, 0x41];
    await fallback.put('report.csv', bytes);
    expect(await disk.get('report.csv'), 'A');
    expect(await primary.getBytes('report.csv'), bytes);
    expect(await disk.get('report.csv'), 'A');
  });
}
