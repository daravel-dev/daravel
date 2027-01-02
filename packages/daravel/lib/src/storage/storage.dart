import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../foundation/config.dart';
import '../foundation/directory_listing.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/file_mutex.dart';
import 'temporary_urls.dart';

/// Raised for paths escaping the disk root or missing files.
final class StorageException extends DaravelException {
  /// A storage failure.
  const StorageException(super.message);
}

/// A disk whose [get] is its [getBytes] read as UTF-8, so that one read gives
/// both.
@internal
abstract interface class Utf8Disk implements Disk {}

/// A filesystem abstraction (Laravel `Filesystem`; BLUEPRINT_V2 §7.10.1).
/// Paths are relative, `/`-separated and never escape the disk root.
abstract interface class Disk {
  /// The disk's name.
  String get name;

  /// Writes [contents] (`String` as UTF-8 or `List<int>`).
  Future<void> put(String path, Object contents);

  /// Writes [stream] to [path] without holding it in memory.
  Future<void> putStream(String path, Stream<List<int>> stream);

  /// Appends a line (adds a newline when the file is not empty).
  Future<void> append(String path, String contents);

  /// The text at [path].
  Future<String> get(String path);

  /// The bytes at [path].
  Future<Uint8List> getBytes(String path);

  /// The bytes at [path], streamed.
  Stream<List<int>> readStream(String path);

  /// Whether [path] exists.
  Future<bool> exists(String path);

  /// Whether [path] does not exist.
  Future<bool> missing(String path);

  /// Deletes files; returns `true` when every one existed.
  Future<bool> delete(Object paths);

  /// Copies [from] to [to].
  Future<void> copy(String from, String to);

  /// Moves [from] to [to].
  Future<void> move(String from, String to);

  /// The size of [path] in bytes.
  Future<int> size(String path);

  /// When [path] was last changed.
  Future<DateTime> lastModified(String path);

  /// Public URL (only for disks with a `url`).
  String url(String path);

  /// Files directly inside [directory] (or recursively).
  Future<List<String>> files([String directory = '', bool recursive = false]);

  /// Every file under [directory], recursively.
  Future<List<String>> allFiles([String directory = '']);

  /// The directories directly in a directory.
  Future<List<String>> directories([
    String directory = '',
    bool recursive = false,
  ]);

  /// Creates the directory [path].
  Future<void> makeDirectory(String path);

  /// Deletes the directory [path] and its contents.
  Future<bool> deleteDirectory(String path);
}

/// Normalises a disk-relative path, rejecting traversal and absolute paths.
String normalizeDiskPath(String path) {
  if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)) {
    // Windows truncates a name at a NUL (`report.pdf\0.txt` lands as
    // `report.pdf`, past any extension check made on the full name), and no
    // file name needs a control character.
    throw StorageException('Path contains a control character: [$path].');
  }
  final unified = path.replaceAll(r'\', '/');
  if (unified.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
    throw StorageException('Absolute paths are not allowed: [$path].');
  }
  final normalized = p.posix.normalize(unified);
  if (normalized == '..' || normalized.startsWith('../')) {
    throw StorageException('Path [$path] escapes the disk root.');
  }
  return normalized == '.' ? '' : normalized;
}

/// [normalizeDiskPath] for an operation on a file: a path that names the
/// disk root itself (`''`, `'.'`, `'dir/..'`) is refused, since no file is
/// there. A read answers "not found" for it instead (see each disk).
String normalizeFilePath(String path) {
  final normalized = normalizeDiskPath(path);
  if (normalized.isEmpty) {
    throw StorageException('Path [$path] names the disk root, not a file.');
  }
  return normalized;
}

/// Whether [path] names the disk root: no file can be there.
bool _isRoot(String path) => normalizeDiskPath(path).isEmpty;

List<int> _bytesOf(Object contents) => switch (contents) {
  String() => utf8.encode(contents),
  List<int>() => contents,
  _ => throw ArgumentError.value(
    contents,
    'contents',
    'Expected a String or List<int>.',
  ),
};

/// Local filesystem disk rooted at [root].
final class LocalDisk implements Utf8Disk {
  /// A disk named [name] in the directory root, with public URLs under
  /// [baseUrl].
  LocalDisk(this.name, String root, {this.baseUrl})
    : root = p.normalize(p.absolute(root));

  @override
  final String name;

  /// The directory holding the files.
  final String root;

  /// Public URL prefix (`APP_URL/storage` for the public disk).
  final String? baseUrl;

  /// A name in a path that Windows shortens.
  static final RegExp _endsInDotOrSpace = RegExp(r'[. ](?:/|$)');

  /// Absolute filesystem path for [path] (guarded against traversal).
  String path(String path) {
    final relative = normalizeDiskPath(path);
    final full = p.normalize(p.join(root, relative));
    if (full != root && !p.isWithin(root, full)) {
      throw StorageException('Path [$path] escapes the disk root.');
    }
    return full;
  }

  /// The file at [relative]; the disk root is not a file.
  File _file(String relative) => File(path(normalizeFilePath(relative)));

  Future<File> _existing(String relative) async {
    if (_isRoot(relative)) {
      throw StorageException('File not found at path: $relative');
    }
    final file = _file(relative);
    if (!await file.exists()) {
      throw StorageException('File not found at path: $relative');
    }
    return file;
  }

  @override
  Future<void> put(String path, Object contents) async {
    final file = _file(path);
    await file.parent.create(recursive: true);
    final temp = _temporary(file);
    try {
      await temp.writeAsBytes(_bytesOf(contents), flush: true);
      await temp.rename(file.path);
    } on Object {
      // As putStream: a write or rename that fails leaves no `.tmp`.
      await _discard(temp);
      rethrow;
    }
  }

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) async {
    final file = _file(path);
    await file.parent.create(recursive: true);
    // Through a temporary file and a rename, like put: a stream that fails
    // half way used to leave a truncated file that exists() reported.
    final temp = _temporary(file);
    // Not openWrite(): after a failure its sink says it is closed while the
    // file still is not, and Windows does not delete an open file.
    final out = await temp.open(mode: FileMode.write);
    final chunks = StreamIterator(stream);
    try {
      while (await chunks.moveNext()) {
        await out.writeFrom(chunks.current);
      }
      await out.close();
      await temp.rename(file.path);
    } on Object {
      // Not waited for: a source that is slow to stop holds up no error.
      chunks.cancel().ignore();
      try {
        await out.close();
      } on Object {
        // Closed already, or it cannot be.
      }
      await _discard(temp);
      rethrow;
    }
  }

  /// The file a write to [file] goes through. Random, not the time: two
  /// writers of one file, in this or another process, may start in the same
  /// microsecond, and would write over and rename each other's.
  static File _temporary(File file) {
    const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final random = Random.secure();
    final name = String.fromCharCodes(
      List<int>.generate(
        16,
        (_) => alphabet.codeUnitAt(random.nextInt(alphabet.length)),
      ),
    );
    final own = p.basename(file.path);
    if (utf8.encode(own).length <= _longestName) {
      return File('${file.path}.$name.tmp');
    }
    // As much of the name as fits, for who finds the file after a crash.
    final part = String.fromCharCodes(own.runes.take(_longestName ~/ 4));
    return File(p.join(file.parent.path, '$part.$name.tmp'));
  }

  /// How many bytes a name may have for [_temporary] to add its own 21: file
  /// systems take 255.
  static const int _longestName = 234;

  /// Deletes [temp] after a failure. Never throws: the caller rethrows that
  /// failure. Windows refuses for a moment while another handle, such as a
  /// virus scanner's, has the file open, so it is tried again.
  static Future<void> _discard(File temp) async {
    for (var pause = 50; ; pause *= 2) {
      try {
        if (await temp.exists()) {
          await temp.delete();
        }
        return;
      } on Object {
        if (pause > 400) {
          return;
        }
      }
      await Future<void>.delayed(Duration(milliseconds: pause));
    }
  }

  @override
  Future<void> append(String path, String contents) async {
    final file = _file(path);
    await file.parent.create(recursive: true);
    // `FileMode.append` looks for the end once, as it opens the file: of two
    // that write at the same time one is overwritten. So they take turns,
    // also with other isolates and processes.
    final turns = await _appendTurn(file);
    try {
      final out = await file.open(mode: FileMode.append);
      try {
        final end = await out.length();
        final bytes = utf8.encode(end > 0 ? '\n$contents' : contents);
        try {
          await out.setPosition(end);
          await out.writeFrom(bytes);
          await out.flush();
        } on FileSystemException {
          // Without a turn somebody else may have written behind it.
          if (turns != null) {
            await _cutBack(out, end, bytes);
          }
          rethrow;
        }
      } finally {
        await out.close();
      }
    } finally {
      await turns?.close();
    }
  }

  /// Takes away what a full disk let through of [bytes], written to [out],
  /// which ended at [end] before. On that handle: a log rotator may have given
  /// the path to another file. And only if nothing else is there: who waited
  /// too long for a turn writes without one. Never throws: the caller rethrows
  /// that failure.
  static Future<void> _cutBack(
    RandomAccessFile out,
    int end,
    List<int> bytes,
  ) async {
    try {
      await out.setPosition(end);
      final tail = await out.read(bytes.length + 1);
      // None: it was emptied meanwhile, and a cut would fill it up with zeros.
      if (tail.isEmpty || tail.length > bytes.length) {
        return;
      }
      for (var i = 0; i < tail.length; i++) {
        if (tail[i] != bytes[i]) {
          return;
        }
      }
      await out.truncate(end);
    } on FileSystemException {
      // As it is, then.
    }
  }

  /// The turn to append to [file], or null where the system gives no locks,
  /// or when whoever has it was stopped in the middle: then without one.
  static Future<FileMutex?> _appendTurn(File file) async {
    FileMutex? turns;
    try {
      turns = await FileMutex.open(file, slot: _appendByte);
      if (await turns.lock(const Duration(seconds: 30))) {
        return turns;
      }
    } on FileSystemException {
      // The write tells what is wrong with the file, if anything is.
    }
    await turns?.close();
    return null;
  }

  /// The byte that is locked for a turn: behind the end of any file, and the
  /// one that the daily log takes.
  static const int _appendByte = 1 << 40;

  @override
  Future<String> get(String path) async =>
      (await _existing(path)).readAsString();

  @override
  Future<Uint8List> getBytes(String path) async =>
      (await _existing(path)).readAsBytes();

  @override
  Stream<List<int>> readStream(String path) async* {
    yield* (await _existing(path)).openRead();
  }

  @override
  Future<bool> exists(String path) async =>
      !_isRoot(path) && await _file(path).exists();

  @override
  Future<bool> missing(String path) async => !await exists(path);

  @override
  Future<bool> delete(Object paths) async {
    final list = paths is String
        ? <String>[paths]
        : (paths as List<Object?>).cast<String>();
    var all = true;
    for (final item in list) {
      if (_isRoot(item)) {
        all = false;
        continue;
      }
      final file = _file(item);
      if (await file.exists()) {
        await file.delete();
      } else {
        all = false;
      }
    }
    return all;
  }

  /// Whether [from] and [to] are one file: copying or moving onto itself
  /// does nothing (as Flysystem's local adapter). `File.copy` onto itself
  /// empties the file on Linux.
  static bool _same(String from, String to) =>
      normalizeFilePath(from) == normalizeFilePath(to);

  @override
  Future<void> copy(String from, String to) async {
    final source = await _existing(from);
    if (_same(from, to)) {
      return;
    }
    final target = _file(to);
    await target.parent.create(recursive: true);
    // Beside the target and then in its place, like put: `File.copy` writes
    // into a file that is there, which a killed process leaves half written,
    // and deletes it when the disk is full.
    final copy = _temporary(target);
    try {
      await source.copy(copy.path);
      if (await _standsFor(copy, target) && await _replaced(target, copy)) {
        return;
      }
    } on PathAccessException {
      // No write rights on the directory; the target may still have them.
    } on Object {
      await _discard(copy);
      rethrow;
    }
    await _discard(copy);
    await source.copy(target.path);
  }

  @override
  Future<void> move(String from, String to) async {
    final source = await _existing(from);
    if (_same(from, to)) {
      return;
    }
    final target = _file(to);
    await target.parent.create(recursive: true);
    try {
      await source.rename(target.path);
    } on FileSystemException {
      await _moveByCopy(source, target);
    }
  }

  /// Moves [source] to [target] where a rename cannot, as onto another file
  /// system. On an error both are as they were; on Windows that is the end
  /// of it while somebody has one of the two open.
  ///
  /// The source gets another name before the target is touched: where that
  /// works it can be deleted as well, and where it does not, nothing has
  /// happened yet. The copy is made beside the target, since `File.copy`
  /// deletes a file it was to replace when it fails half way. A process
  /// killed between the two renames leaves the source under its `.tmp`
  /// name: accepted, since replacing the target first could lose the old
  /// one when the source then cannot be deleted.
  ///
  /// The target is written in place, without that safety, only where its
  /// directory takes no new file or does not let it be replaced, while the
  /// file itself may be written.
  static Future<void> _moveByCopy(File source, File target) async {
    final copy = _temporary(target);
    final aside = _temporary(source);
    try {
      var copied = true;
      try {
        await source.copy(copy.path);
      } on PathAccessException {
        // No write rights on the directory; the target may still have them.
        copied = false;
      }
      await source.rename(aside.path);
      try {
        if (!copied || !await _replaced(target, copy)) {
          await aside.copy(target.path);
        }
      } on Object {
        await aside.rename(source.path);
        rethrow;
      }
    } on Object {
      await _discard(copy);
      rethrow;
    }
    await _discard(copy);
    await _discard(aside);
  }

  /// Whether [copy] in the place of [target] would change its contents alone.
  /// A link would be gone, and with another mode others could read or write
  /// it than before: `File.copy` keeps both, and nothing here can set a mode.
  static Future<bool> _standsFor(File copy, File target) async {
    if (Platform.isWindows) {
      return true;
    }
    if (await FileSystemEntity.isLink(target.path)) {
      return false;
    }
    final old = await target.stat();
    return old.type == FileSystemEntityType.notFound ||
        old.mode == (await copy.stat()).mode;
  }

  /// Renames [copy] over [target]; false where access is denied.
  static Future<bool> _replaced(File target, File copy) async {
    try {
      await copy.rename(target.path);
      return true;
    } on PathAccessException {
      return false;
    }
  }

  @override
  Future<int> size(String path) async => (await _existing(path)).length();

  @override
  Future<DateTime> lastModified(String path) async =>
      (await (await _existing(path)).lastModified()).toUtc();

  @override
  String url(String path) {
    final base = baseUrl;
    if (base == null) {
      throw StorageException('Disk [$name] has no public URL.');
    }
    final relative = normalizeFilePath(path);
    final encoded = relative.split('/').map(Uri.encodeComponent).join('/');
    return '${base.endsWith('/') ? base.substring(0, base.length - 1) : base}/$encoded';
  }

  Future<List<String>> _list(
    String directory,
    bool recursive, {
    required bool dirs,
  }) async {
    final dir = Directory(path(directory));
    if (!await dir.exists()) {
      return const <String>[];
    }
    final result = <String>[];
    await for (final entity in listDirectory(
      dir,
      recursive: recursive,
      followLinks: false,
    )) {
      if (entity.path.endsWith('.tmp')) {
        continue;
      }
      if ((dirs && entity is Directory) || (!dirs && entity is File)) {
        result.add(p.relative(entity.path, from: root).replaceAll(r'\', '/'));
      }
    }
    return result..sort();
  }

  @override
  Future<List<String>> files([String directory = '', bool recursive = false]) =>
      _list(directory, recursive, dirs: false);

  @override
  Future<List<String>> allFiles([String directory = '']) =>
      files(directory, true);

  @override
  Future<List<String>> directories([
    String directory = '',
    bool recursive = false,
  ]) => _list(directory, recursive, dirs: true);

  @override
  Future<void> makeDirectory(String path) =>
      Directory(this.path(path)).create(recursive: true);

  @override
  Future<bool> deleteDirectory(String path) async {
    final dir = Directory(this.path(path));
    final relative = normalizeDiskPath(path);
    if (relative.isEmpty) {
      throw const StorageException('Refusing to delete the disk root.');
    }
    if (Platform.isWindows && _endsInDotOrSpace.hasMatch(relative)) {
      // `...` is the disk root there, and `reports.` is `reports`.
      throw StorageException(
        'Refusing to delete [$path]: Windows drops a dot or a space at the '
        'end of a name, so this is another directory.',
      );
    }
    if (!await dir.exists()) {
      return false;
    }
    await dir.delete(recursive: true);
    return true;
  }
}

/// In-memory disk (`Storage.fake()`), with assertions.
///
/// Like Laravel's `Storage::fake()`, it answers [temporaryUrl],
/// [temporaryUploadUrl] and [temporaryUploadForm] with a placeholder
/// (`<url>?expiration=<unix time>`), so code that hands them out can be
/// tested; nothing is signed and nothing checks the upload: a test writes
/// the file itself with [put].
final class MemoryDisk
    implements Utf8Disk, TemporaryUrlDisk, TemporaryUploadDisk {
  /// A disk in memory named [name], for tests.
  MemoryDisk(this.name, {this.baseUrl});

  @override
  final String name;

  /// The base of public URLs.
  final String? baseUrl;

  final Map<String, ({Uint8List bytes, DateTime modified})> _files = {};
  final Set<String> _dirs = <String>{};

  @override
  Future<void> put(String path, Object contents) async {
    final key = normalizeFilePath(path);
    _files[key] = (
      bytes: Uint8List.fromList(_bytesOf(contents)),
      modified: DateTime.now().toUtc(),
    );
  }

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    await put(path, builder.takeBytes());
  }

  @override
  Future<void> append(String path, String contents) async {
    final key = normalizeFilePath(path);
    final existing = _files[key];
    final current = existing == null ? '' : utf8.decode(existing.bytes);
    await put(key, current.isEmpty ? contents : '$current\n$contents');
  }

  ({Uint8List bytes, DateTime modified}) _existing(String path) {
    final entry = _files[normalizeDiskPath(path)];
    if (entry == null) {
      throw StorageException('File not found at path: $path');
    }
    return entry;
  }

  @override
  Future<String> get(String path) async => utf8.decode(_existing(path).bytes);

  @override
  Future<Uint8List> getBytes(String path) async =>
      Uint8List.fromList(_existing(path).bytes);

  @override
  Stream<List<int>> readStream(String path) async* {
    yield _existing(path).bytes;
  }

  @override
  Future<bool> exists(String path) async =>
      _files.containsKey(normalizeDiskPath(path));

  @override
  Future<bool> missing(String path) async => !await exists(path);

  @override
  Future<bool> delete(Object paths) async {
    final list = paths is String
        ? <String>[paths]
        : (paths as List<Object?>).cast<String>();
    var all = true;
    for (final item in list) {
      all = _files.remove(normalizeDiskPath(item)) != null && all;
    }
    return all;
  }

  @override
  Future<void> copy(String from, String to) async =>
      _files[normalizeFilePath(to)] = _existing(from);

  @override
  Future<void> move(String from, String to) async {
    await copy(from, to);
    // Moved onto itself: copied onto itself, nothing to remove (removing
    // it lost the file).
    if (normalizeFilePath(from) != normalizeFilePath(to)) {
      _files.remove(normalizeFilePath(from));
    }
  }

  @override
  Future<int> size(String path) async => _existing(path).bytes.length;

  @override
  Future<DateTime> lastModified(String path) async => _existing(path).modified;

  @override
  String url(String path) {
    final base = baseUrl;
    if (base == null) {
      throw StorageException('Disk [$name] has no public URL.');
    }
    return '$base/${normalizeFilePath(path)}';
  }

  String _placeholder(String path, DateTime expiration) =>
      '${url(path)}?expiration='
      '${expiration.toUtc().millisecondsSinceEpoch ~/ 1000}';

  /// [url] with `?expiration=<unix time>`, as Laravel's fake; the options
  /// are not used.
  @override
  String temporaryUrl(
    String path, {
    required DateTime expiration,
    String? responseContentType,
    String? responseContentDisposition,
  }) => _placeholder(path, expiration);

  /// A `PUT` of the placeholder URL, with `content-type` when given.
  @override
  PresignedRequest temporaryUploadUrl(
    String path, {
    required DateTime expiration,
    String? contentType,
    int? contentLength,
  }) => PresignedRequest('PUT', _placeholder(path, expiration), {
    'content-type': ?contentType,
  });

  /// A form to the placeholder URL whose fields are `key` ([path]) and
  /// `Content-Type` when given; the limits are not checked.
  @override
  PresignedPost temporaryUploadForm(
    String path, {
    required DateTime expiration,
    int? maxSize,
    int minSize = 0,
    String? contentType,
    String? contentTypePrefix,
    String? visibility,
  }) => PresignedPost(_placeholder(path, expiration), {
    'key': path,
    'Content-Type': ?contentType,
  });

  bool _inDir(String file, String dir, bool recursive) {
    final prefix = dir.isEmpty ? '' : '$dir/';
    if (!file.startsWith(prefix)) {
      return false;
    }
    return recursive || !file.substring(prefix.length).contains('/');
  }

  @override
  Future<List<String>> files([
    String directory = '',
    bool recursive = false,
  ]) async {
    final dir = normalizeDiskPath(directory);
    return _files.keys.where((f) => _inDir(f, dir, recursive)).toList()..sort();
  }

  @override
  Future<List<String>> allFiles([String directory = '']) =>
      files(directory, true);

  @override
  Future<List<String>> directories([
    String directory = '',
    bool recursive = false,
  ]) async {
    final dir = normalizeDiskPath(directory);
    final all = <String>{..._dirs};
    for (final file in _files.keys) {
      final parts = file.split('/')..removeLast();
      for (var i = 1; i <= parts.length; i++) {
        all.add(parts.take(i).join('/'));
      }
    }
    return all.where((d) => d != dir && _inDir(d, dir, recursive)).toList()
      ..sort();
  }

  @override
  Future<void> makeDirectory(String path) async =>
      _dirs.add(normalizeDiskPath(path));

  @override
  Future<bool> deleteDirectory(String path) async {
    final dir = normalizeDiskPath(path);
    if (dir.isEmpty) {
      throw const StorageException('Refusing to delete the disk root.');
    }
    final before = _files.length;
    _files.removeWhere((key, _) => key.startsWith('$dir/'));
    final removedDir = _dirs.remove(dir);
    _dirs.removeWhere((d) => d.startsWith('$dir/'));
    return removedDir || _files.length < before;
  }

  /// Throws unless every path exists (optionally with [contents]).
  void assertExists(Object paths, [String? contents]) {
    final list = paths is String
        ? <String>[paths]
        : (paths as List<Object?>).cast<String>();
    for (final path in list) {
      final entry = _files[normalizeDiskPath(path)];
      if (entry == null) {
        throw StateError(
          'Unable to find a file at path [$path] on disk [$name].',
        );
      }
      if (contents != null && utf8.decode(entry.bytes) != contents) {
        throw StateError('File [$path] does not have the expected contents.');
      }
    }
  }

  /// Fails if any of the paths exists.
  void assertMissing(Object paths) {
    final list = paths is String
        ? <String>[paths]
        : (paths as List<Object?>).cast<String>();
    for (final path in list) {
      if (_files.containsKey(normalizeDiskPath(path))) {
        throw StateError(
          'Found unexpected file at path [$path] on disk [$name].',
        );
      }
    }
  }

  /// Fails unless [directory] holds no files.
  void assertDirectoryEmpty(String directory) {
    final dir = normalizeDiskPath(directory);
    if (_files.keys.any((f) => _inDir(f, dir, true))) {
      throw StateError('Directory [$directory] on disk [$name] is not empty.');
    }
  }
}

/// `FILESYSTEM_*` configuration (`config/filesystems.php`, Laravel 11).
final class StorageConfig implements ConfigSection {
  /// Storage settings; usually from `.env` (`FILESYSTEM_*`).
  const StorageConfig({
    this.defaultDisk = 'local',
    this.localRoot = 'storage/app/private',
    this.publicRoot = 'storage/app/public',
    this.publicUrl = 'http://localhost:8000/storage',
    this.links = const <String, String>{'public/storage': 'storage/app/public'},
    this.sharedDisks = const <String>{},
  });

  /// The settings in `FILESYSTEM_*`.
  factory StorageConfig.fromEnv(Env env) {
    final appUrl = env.string('APP_URL', 'http://localhost:8000');
    final base = appUrl.endsWith('/')
        ? appUrl.substring(0, appUrl.length - 1)
        : appUrl;
    return StorageConfig(
      defaultDisk: env.filled('FILESYSTEM_DISK') ?? 'local',
      localRoot: env.filled('FILESYSTEM_LOCAL_ROOT') ?? 'storage/app/private',
      publicRoot: env.filled('FILESYSTEM_PUBLIC_ROOT') ?? 'storage/app/public',
      publicUrl: env.string('FILESYSTEM_PUBLIC_URL', '$base/storage'),
      sharedDisks: {
        for (final name
            in (env.maybeString('FILESYSTEM_SHARED_DISKS') ?? '').split(','))
          if (name.trim().isNotEmpty) name.trim(),
      },
    );
  }

  /// The disk used when none is named (`FILESYSTEM_DISK`).
  final String defaultDisk;

  /// The root of the `local` disk (`storage/app/private`).
  final String localRoot;

  /// The root of the `public` disk (`storage/app/public`).
  final String publicRoot;

  /// The URL of the `public` disk.
  final String publicUrl;

  /// Symlinks created by `storage:link` (link → target, project-relative).
  final Map<String, String> links;

  /// Disks on this machine whose directory every instance of a clustered
  /// application mounts (an NFS or EFS volume), from the comma-separated
  /// `FILESYSTEM_SHARED_DISKS`: `Application.localDisksAcrossInstances`
  /// leaves them out (#735).
  final Set<String> sharedDisks;

  @override
  String get key => 'filesystems';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'default': defaultDisk,
    'disks': {
      'local': {'driver': 'local', 'root': localRoot},
      'public': {'driver': 'local', 'root': publicRoot, 'url': publicUrl},
    },
    'links': links,
    'shared_disks': [...sharedDisks],
  };
}

/// Named disks (Laravel `FilesystemManager`).
final class StorageManager {
  /// A manager of the disks in [config], under [basePath].
  StorageManager(this.config, {required this.basePath});

  /// The storage settings.
  final StorageConfig config;

  /// The application's root directory.
  final String basePath;
  final Map<String, Disk Function()> _factories = {};
  final Map<String, Disk> _disks = <String, Disk>{};

  String _abs(String path) =>
      p.isAbsolute(path) ? path : p.join(basePath, path);

  /// Registers the standard `local` and `public` disks.
  StorageManager withDefaultDisks() {
    extend('local', () => LocalDisk('local', _abs(config.localRoot)));
    extend(
      'public',
      () => LocalDisk(
        'public',
        _abs(config.publicRoot),
        baseUrl: config.publicUrl,
      ),
    );
    return this;
  }

  /// Registers a disk named [name] made by [factory].
  void extend(String name, Disk Function() factory) {
    _factories[name] = factory;
    _disks.remove(name);
  }

  /// The names of the registered disks.
  Iterable<String> get diskNames => _factories.keys;

  /// The disk [name], or the default one.
  Disk disk([String? name]) {
    final resolved = name ?? config.defaultDisk;
    final existing = _disks[resolved];
    if (existing != null) {
      return existing;
    }
    final factory = _factories[resolved];
    if (factory == null) {
      throw ConfigException(
        'Disk [$resolved] is not defined (available: ${_factories.keys.join(', ')}).',
      );
    }
    return _disks[resolved] = factory();
  }

  /// Remembers the disks of now. The function it returns puts back each one
  /// that has been faked or registered since, and takes out the new ones
  /// (`refreshDatabase`).
  @internal
  void Function() hold() {
    final factories = {..._factories};
    final disks = {..._disks};
    return () {
      for (final name in {...factories.keys, ..._factories.keys}) {
        final factory = factories[name];
        final disk = disks[name];
        // One that the first use has made since is of the same registration.
        if (identical(_factories[name], factory) &&
            (disk == null || identical(_disks[name], disk))) {
          continue;
        }
        factory == null ? _factories.remove(name) : _factories[name] = factory;
        disk == null ? _disks.remove(name) : _disks[name] = disk;
      }
    };
  }

  /// Replaces [name] with an in-memory disk for tests.
  MemoryDisk fake([String? name]) {
    final resolved = name ?? config.defaultDisk;
    final disk = MemoryDisk(
      resolved,
      baseUrl: resolved == 'public' ? config.publicUrl : '/storage/$resolved',
    );
    _factories[resolved] = () => disk;
    _disks[resolved] = disk;
    return disk;
  }

  /// Creates the symlinks in [StorageConfig.links]; returns created paths.
  Future<List<String>> link({bool force = false}) async {
    final created = <String>[];
    for (final entry in config.links.entries) {
      final linkPath = _abs(entry.key);
      final target = _abs(entry.value);
      final link = Link(linkPath);
      if (await link.exists() || await Directory(linkPath).exists()) {
        if (!force) {
          continue;
        }
        if (await link.exists()) {
          await link.delete();
        }
      }
      await Directory(target).create(recursive: true);
      await Directory(p.dirname(linkPath)).create(recursive: true);
      await link.create(target);
      created.add(entry.key);
    }
    return created;
  }
}
