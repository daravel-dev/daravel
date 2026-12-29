import 'dart:io';

import 'directory_listing.dart';

/// The [IOOverrides] of an isolate that Daravel starts and may kill: every
/// [Directory] in it is the one of `dart:io`, but for [Directory.list], which
/// is [listDirectory]. So the code of the application, and of packages, cannot
/// take the process with it when its isolate is killed in the middle of a
/// listing. Not covered: one that was made in another isolate and sent here, and
/// one of `Directory.fromRawPath`, which asks no overrides.
final class SafeDirectories extends IOOverrides {
  SafeDirectories._();

  /// For the first line of such an isolate. Nothing where `Directory.list()`
  /// is safe, or where somebody has overrides already.
  static void install() {
    if (listsUnsafely && IOOverrides.current == null) {
      IOOverrides.global = SafeDirectories._();
    }
  }

  @override
  Directory createDirectory(String path) =>
      _SafeDirectory(super.createDirectory(path));

  @override
  Directory getCurrentDirectory() => _safe(super.getCurrentDirectory());

  @override
  Directory getSystemTempDirectory() => _safe(super.getSystemTempDirectory());
}

/// Whether somebody overrides `dart:io` here, other than [SafeDirectories]:
/// who does so wants the sockets and the streams of `dart:io` as well.
bool get overridesIo => switch (IOOverrides.current) {
  null || SafeDirectories() => false,
  _ => true,
};

Directory _safe(Directory directory) =>
    directory is _SafeDirectory ? directory : _SafeDirectory(directory);

FileSystemEntity _safeEntry(FileSystemEntity entry) =>
    entry is Directory ? _safe(entry) : entry;

final class _SafeDirectory implements Directory {
  _SafeDirectory(this._own);

  /// The one of `dart:io`.
  final Directory _own;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => listDirectory(
    _own,
    recursive: recursive,
    followLinks: followLinks,
  ).map(_safeEntry);

  @override
  List<FileSystemEntity> listSync({
    bool recursive = false,
    bool followLinks = true,
  }) => [
    for (final entry in _own.listSync(
      recursive: recursive,
      followLinks: followLinks,
    ))
      _safeEntry(entry),
  ];

  @override
  String get path => _own.path;

  @override
  Uri get uri => _own.uri;

  @override
  bool get isAbsolute => _own.isAbsolute;

  @override
  Directory get absolute => _safe(_own.absolute);

  @override
  Directory get parent => _safe(_own.parent);

  @override
  Future<bool> exists() => _own.exists();

  @override
  bool existsSync() => _own.existsSync();

  @override
  Future<FileStat> stat() => _own.stat();

  @override
  FileStat statSync() => _own.statSync();

  @override
  Future<String> resolveSymbolicLinks() => _own.resolveSymbolicLinks();

  @override
  String resolveSymbolicLinksSync() => _own.resolveSymbolicLinksSync();

  @override
  Future<Directory> create({bool recursive = false}) async {
    await _own.create(recursive: recursive);
    return this;
  }

  @override
  void createSync({bool recursive = false}) =>
      _own.createSync(recursive: recursive);

  @override
  Future<Directory> createTemp([String? prefix]) async =>
      _safe(await _own.createTemp(prefix));

  @override
  Directory createTempSync([String? prefix]) =>
      _safe(_own.createTempSync(prefix));

  @override
  Future<Directory> rename(String newPath) async =>
      _safe(await _own.rename(newPath));

  @override
  Directory renameSync(String newPath) => _safe(_own.renameSync(newPath));

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await _own.delete(recursive: recursive);
    return this;
  }

  @override
  void deleteSync({bool recursive = false}) =>
      _own.deleteSync(recursive: recursive);

  @override
  Stream<FileSystemEvent> watch({
    int events = FileSystemEvent.all,
    bool recursive = false,
  }) => _own.watch(events: events, recursive: recursive);

  @override
  String toString() => _own.toString();
}
