import 'dart:convert';
import 'dart:typed_data';

import 'storage.dart';
import 'write_options.dart';

/// Laravel's `ReadThroughFilesystemAdapter`, for moving files to a new disk
/// without copying them all first: reads try [primary], then [fallback], and
/// a file found there moves up to [primary] unless [promote] is off. Writes
/// go to [primary]. Deletes reach both, or the file would come back.
///
/// A failed promotion does not fail the read, unless [throwOnPromotionFailure].
/// Listings show [primary] only, as in Laravel, and [url] is the primary's.
/// [DiskWriteOptions] reach the primary when it stores them.
///
/// A file that is written or deleted while a read copies it to [primary] stays
/// so: right before the copy is put in its place, [fallback] and then [primary]
/// are asked, and the copy is given up. The disks have no write that asks
/// first, so a file written after the answer of [primary] is still lost, for as
/// long as it takes to put the copy there (with [get] and [getBytes] to write
/// it), and one deleted after that of [fallback] comes back. Nothing asks
/// whether the file on [fallback] is still the one that was read: while files
/// move, nobody but this disk may write there, or the copy of an older version
/// hides the newer one. Both disks have to read a text alike: once a file is on
/// [primary], [get] reads it as that disk does.
final class ReadThroughDisk implements WriteOptionsDisk {
  /// Reads from [primary], then from [fallback]; [promote] copies a file
  /// found only in the fallback into the primary.
  ReadThroughDisk({
    required this.primary,
    required this.fallback,
    this.promote = true,
    this.throwOnPromotionFailure = false,
  });

  /// The disk read and written first.
  final Disk primary;

  /// The disk read when the primary lacks a file.
  final Disk fallback;

  /// Whether files read from the fallback are copied to the primary.
  final bool promote;

  /// Whether a failed copy throws; otherwise the read goes on without it, and
  /// the next read tries again.
  final bool throwOnPromotionFailure;

  @override
  String get name => primary.name;

  Future<Disk> _readerFor(String path) async =>
      await primary.exists(path) ? primary : fallback;

  /// Whether [path], read from [fallback] to be copied to [primary], was
  /// written or deleted meanwhile, by this process or another: the copy would
  /// replace the new file, or bring the deleted one back. A [delete] reaches
  /// [fallback] first. The primary is asked last, for a new file is the worse
  /// loss, and the fallback may be slow to answer.
  Future<bool> _isOutdated(String path) async =>
      !await fallback.exists(path) || await primary.exists(path);

  /// The file at [path] on [fallback], as a stream to write to [primary]. It
  /// fails with [_Outdated] in place of its end, so that nothing is written,
  /// when the file was written or deleted meanwhile.
  Stream<List<int>> _rising(String path) async* {
    yield* fallback.readStream(path);
    if (await _isOutdated(path)) {
      throw const _Outdated();
    }
  }

  /// Copies [path] from [fallback] to [primary], unless it came there
  /// meanwhile.
  Future<void> _moveUp(String path) async {
    try {
      await primary.putStream(path, _rising(path));
    } on _Outdated {
      // The caller goes on with what is on the primary now.
    }
  }

  /// Writes [bytes], those of [path] on [fallback], to [primary].
  Future<void> _put(String path, Uint8List bytes) async =>
      await _isOutdated(path)
      ? throw const _Outdated()
      : await primary.put(path, bytes);

  /// Writes to [primary], as well as that goes. Any failure counts: a local
  /// disk throws `FileSystemException`, S3 its own.
  Future<void> _promote(Future<void> Function() write) async {
    try {
      await write();
    } on _Outdated {
      // The caller goes on with what it has read.
    } on Exception {
      if (throwOnPromotionFailure) {
        rethrow;
      }
    }
  }

  @override
  Future<void> put(String path, Object contents) => primary.put(path, contents);

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) =>
      primary.putStream(path, stream);

  @override
  Future<void> putWithOptions(
    String path,
    Object contents,
    DiskWriteOptions options,
  ) => primary.putWithOptions(path, contents, options);

  @override
  Future<void> putStreamWithOptions(
    String path,
    Stream<List<int>> stream,
    DiskWriteOptions options,
  ) => primary.putStreamWithOptions(path, stream, options);

  @override
  Future<void> append(String path, String contents) async {
    if (!await primary.exists(path) && await fallback.exists(path)) {
      await _moveUp(path);
    }
    await primary.append(path, contents);
  }

  @override
  Future<String> get(String path) async {
    if (await primary.exists(path)) {
      return primary.get(path);
    }
    final fallback = this.fallback;
    if (promote && fallback is Utf8Disk) {
      final bytes = await fallback.getBytes(path);
      final String text;
      try {
        text = utf8.decode(bytes);
      } on FormatException {
        // It does not go up, and the disk says so in its own way.
        return fallback.get(path);
      }
      await _promote(() => _put(path, bytes));
      return text;
    }
    // First, and by the fallback: what is no text to it does not go up.
    final text = await fallback.get(path);
    if (promote) {
      // Its bytes go up, not the text: without a byte order mark, say, it
      // would be another file.
      await _promote(() async => _put(path, await fallback.getBytes(path)));
    }
    return text;
  }

  @override
  Future<Uint8List> getBytes(String path) async {
    if (await primary.exists(path)) {
      return primary.getBytes(path);
    }
    final bytes = await fallback.getBytes(path);
    if (promote) {
      await _promote(() => _put(path, bytes));
    }
    return bytes;
  }

  @override
  Stream<List<int>> readStream(String path) async* {
    if (await primary.exists(path)) {
      yield* primary.readStream(path);
      return;
    }
    // Also when the copy fails: the primary may not answer at all now.
    var reader = fallback;
    if (promote) {
      await _promote(() async {
        try {
          await primary.putStream(path, _rising(path));
          reader = primary;
        } on _Outdated {
          reader = await _readerFor(path);
        }
      });
    }
    yield* reader.readStream(path);
  }

  @override
  Future<bool> exists(String path) async =>
      await primary.exists(path) || await fallback.exists(path);

  @override
  Future<bool> missing(String path) async => !await exists(path);

  @override
  Future<bool> delete(Object paths) async {
    final list = paths is List ? paths.cast<String>() : [paths as String];
    var deleted = true;
    for (final path in list) {
      final onFallback = await fallback.exists(path);
      if (onFallback) {
        await fallback.delete(path);
      }
      final onPrimary = await primary.exists(path);
      if (onPrimary) {
        await primary.delete(path);
      }
      deleted = deleted && (onFallback || onPrimary);
    }
    return deleted;
  }

  Future<void> _ensureOnPrimary(String path) async {
    if (!await primary.exists(path)) {
      await _moveUp(path);
    }
  }

  /// Whether [from] and [to] are one file: copying or moving it onto itself
  /// does nothing, on either disk (moving it deleted it from the fallback).
  Future<bool> _ontoItself(String from, String to) async {
    if (normalizeFilePath(from) != normalizeFilePath(to)) {
      return false;
    }
    if (!await exists(from)) {
      throw StorageException('File not found at path: $from');
    }
    return true;
  }

  @override
  Future<void> copy(String from, String to) async {
    if (await _ontoItself(from, to)) {
      return;
    }
    await _ensureOnPrimary(from);
    await primary.copy(from, to);
  }

  /// [copy] with [options] for the copy on [primary]; a file only on
  /// [fallback] moves up first, as for [copy].
  @override
  Future<void> copyWithOptions(
    String from,
    String to,
    DiskWriteOptions options,
  ) async {
    if (await _ontoItself(from, to) && !primary.storesWriteOptions) {
      return;
    }
    await _ensureOnPrimary(from);
    await primary.copyWithOptions(from, to, options);
  }

  @override
  Future<void> move(String from, String to) async {
    if (await _ontoItself(from, to)) {
      return;
    }
    await _ensureOnPrimary(from);
    await primary.move(from, to);
    if (await fallback.exists(from)) {
      await fallback.delete(from);
    }
  }

  @override
  Future<int> size(String path) async => (await _readerFor(path)).size(path);

  @override
  Future<DateTime> lastModified(String path) async =>
      (await _readerFor(path)).lastModified(path);

  @override
  String url(String path) => primary.url(path);

  @override
  Future<List<String>> files([String directory = '', bool recursive = false]) =>
      primary.files(directory, recursive);

  @override
  Future<List<String>> allFiles([String directory = '']) =>
      primary.allFiles(directory);

  @override
  Future<List<String>> directories([
    String directory = '',
    bool recursive = false,
  ]) => primary.directories(directory, recursive);

  @override
  Future<void> makeDirectory(String path) => primary.makeDirectory(path);

  @override
  Future<bool> deleteDirectory(String path) async {
    final onFallback = await fallback.deleteDirectory(path);
    return await primary.deleteDirectory(path) || onFallback;
  }
}

/// The file changed while it was copied to the primary disk.
final class _Outdated implements Exception {
  const _Outdated();
}
