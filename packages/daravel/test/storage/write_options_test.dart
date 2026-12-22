import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A memory disk that stores the content type of each write with options.
final class _TypedDisk implements WriteOptionsDisk {
  _TypedDisk(this._inner);

  final MemoryDisk _inner;

  /// The content type of each path written with options.
  final Map<String, String?> types = {};

  @override
  Future<void> putWithOptions(
    String path,
    Object contents,
    DiskWriteOptions options,
  ) async {
    types[path] = options.contentType;
    await _inner.put(path, contents);
  }

  @override
  Future<void> putStreamWithOptions(
    String path,
    Stream<List<int>> stream,
    DiskWriteOptions options,
  ) async {
    types[path] = options.contentType;
    await _inner.putStream(path, stream);
  }

  @override
  Future<void> copyWithOptions(
    String from,
    String to,
    DiskWriteOptions options,
  ) async {
    types[to] = options.contentType;
    await _inner.copy(from, to);
  }

  @override
  Future<void> copy(String from, String to) => _inner.copy(from, to);

  @override
  Future<bool> exists(String path) => _inner.exists(path);

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) =>
      _inner.putStream(path, stream);

  @override
  Future<String> get(String path) => _inner.get(path);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const png = DiskWriteOptions(contentType: 'image/png');

  test('a disk that stores no options writes the bytes', () async {
    final temp = Directory.systemTemp.createTempSync('daravel_options_');
    addTearDown(() => temp.deleteSync(recursive: true));
    for (final Disk disk in [MemoryDisk('m'), LocalDisk('l', temp.path)]) {
      expect(disk.storesWriteOptions, isFalse);
      await disk.putWithOptions('a.html', 'a', png);
      await disk.putStreamWithOptions('b.html', Stream.value([98]), png);
      await disk.copyWithOptions('a.html', 'c.html', png);
      expect(await disk.get('a.html'), 'a', reason: disk.name);
      expect(await disk.get('b.html'), 'b', reason: disk.name);
      expect(await disk.get('c.html'), 'a', reason: disk.name);
    }
  });

  test('through a Disk, the options reach a WriteOptionsDisk', () async {
    final typed = _TypedDisk(MemoryDisk('t'));
    final Disk disk = typed;
    expect(disk.storesWriteOptions, isTrue);
    await disk.putWithOptions('a.html', 'a', png);
    await disk.putStreamWithOptions('b.html', Stream.value([98]), png);
    await disk.copyWithOptions('a.html', 'c.html', png);
    expect(typed.types, {
      'a.html': 'image/png',
      'b.html': 'image/png',
      'c.html': 'image/png',
    });
  });

  test('ReadThroughDisk gives them to its primary', () async {
    final typed = _TypedDisk(MemoryDisk('new'));
    final fallback = MemoryDisk('old');
    await fallback.put('old.bin', 'from the old disk');
    final Disk disk = ReadThroughDisk(primary: typed, fallback: fallback);
    expect(disk.storesWriteOptions, isTrue);
    await disk.putWithOptions('a.html', 'a', png);
    await disk.putStreamWithOptions('b.html', Stream.value([98]), png);
    // A file on the fallback only moves up first, as for copy.
    await disk.copyWithOptions('old.bin', 'c.html', png);
    expect(await typed.get('c.html'), 'from the old disk');
    // Onto itself: the primary changes the type in place.
    await disk.copyWithOptions('a.html', 'a.html', png);
    expect(typed.types, {
      'a.html': 'image/png',
      'b.html': 'image/png',
      'c.html': 'image/png',
    });

    // Over a primary that stores none, onto itself is nothing to do.
    final plain = ReadThroughDisk(primary: MemoryDisk('p'), fallback: fallback);
    await plain.copyWithOptions('old.bin', 'old.bin', png);
    expect(utf8.decode(await plain.getBytes('old.bin')), 'from the old disk');
  });
}
