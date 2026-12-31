import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// Lists [directory] as `directory.list()` does, without its danger: an
/// isolate that ends while its `Directory.list()` runs can take the whole
/// process with it on Linux and macOS (a segmentation fault in the I/O service
/// of Dart 3.14, which goes on with the listing after what it reads is freed).
///
/// For code in an isolate that somebody may kill: a worker of the server or of
/// a queue, a task with a timeout. The entries, their order, the errors and
/// [followLinks] are those of `Directory.list()`. A folder is read in parts of
/// 128 entries, between which the event loop runs; no more than a part is in
/// memory. The one difference is where: in this isolate, so a file system that
/// answers slowly holds it for a part.
///
/// A [Directory] that is not the one of `dart:io` (`IOOverrides`) lists itself,
/// and so does every one where nothing is wrong: on Windows, and from Dart 3.15
/// on.
Stream<FileSystemEntity> listDirectory(
  Directory directory, {
  bool recursive = false,
  bool followLinks = true,
}) => _layout == null || directory.runtimeType != _dartIo
    ? directory.list(recursive: recursive, followLinks: followLinks)
    : _list(directory.path, recursive, followLinks);

/// The class of a [Directory] of `dart:io`: this constructor asks no
/// [IOOverrides].
final Type _dartIo = Directory.fromRawPath(Uint8List.fromList(const [_dot]))
    .runtimeType;

Stream<FileSystemEntity> _list(
  String path,
  bool recursive,
  bool followLinks,
) async* {
  final listing = _Listing(recursive: recursive, followLinks: followLinks);
  try {
    var part = listing.start(path);
    while (true) {
      for (final entry in part) {
        if (entry case (final Object error, final StackTrace trace)) {
          // Not thrown: a listing goes on after a folder it may not read.
          yield* Stream<FileSystemEntity>.error(error, trace);
        } else {
          yield entry as FileSystemEntity;
        }
      }
      if (listing.isDone) {
        return;
      }
      await Future<void>.delayed(Duration.zero);
      part = listing.next();
    }
  } finally {
    listing.close();
  }
}

final class _System extends IOOverrides {}

/// The folders that a listing has open, the innermost last, as
/// `runtime/bin/directory.cc` of the SDK keeps them.
final class _Listing {
  _Listing({required this.recursive, required this.followLinks});

  final bool recursive;
  final bool followLinks;
  final List<_OpenDirectory> _open = [];

  static const int _part = 128;

  bool get isDone => _open.isEmpty;

  List<Object> start(String path) {
    final folder = path.isEmpty ? './' : (path.endsWith('/') ? path : '$path/');
    final found = <Object>[];
    _enter(utf8.encode(folder), const [], found);
    return found..addAll(next());
  }

  /// The next entries, and with its trace each error: none when it ended.
  List<Object> next() {
    final found = <Object>[];
    while (_open.isNotEmpty && found.length < _part) {
      final folder = _open.last;
      if (folder.read() case (final path, final type)?) {
        _add(folder, path, type, found);
      } else {
        _open.removeLast().close();
        if (folder.failed) {
          _askDartIo(folder.path, found, entries: false);
        }
      }
    }
    return found;
  }

  void close() {
    while (_open.isNotEmpty) {
      _open.removeLast().close();
    }
  }

  void _add(
    _OpenDirectory folder,
    Uint8List path,
    int entryType,
    List<Object> found,
  ) {
    var type = entryType;
    var links = folder.links;
    if (type == _unknown || type == _link && followLinks) {
      // Some file systems do not say what an entry is, and no folder says
      // where a link goes.
      if (type == _unknown) {
        type = _typeAt(path, followLinks: false) ?? _file;
      }
      if (type == _link && followLinks) {
        type = _typeAt(path, followLinks: true) ?? _link;
        if (type == _directory && recursive) {
          final link = _OpenDirectory.realPath(path);
          // On the way down for the second time: a loop, which ends here.
          type = links.contains(link) ? _link : _directory;
          links = [...links, link];
        }
      }
    }
    switch (type) {
      case _directory:
        found.add(Directory.fromRawPath(path));
        if (recursive) {
          _enter(Uint8List.fromList([...path, _slash]), links, found);
        }
      case _link:
        found.add(Link.fromRawPath(path));
      default:
        found.add(File.fromRawPath(path));
    }
  }

  /// What is at [path], with [followLinks] where a link there goes; null when
  /// there is nothing: gone meanwhile, or a link to nowhere. One look, so that
  /// what somebody puts in its place meanwhile is seen as the one or the other.
  static int? _typeAt(Uint8List path, {required bool followLinks}) {
    try {
      final name = _nameOf(path);
      if (name == null) {
        return _typeOfRaw(path, followLinks: followLinks);
      }
      switch (_system.fseGetTypeSync(name, followLinks)) {
        case FileSystemEntityType.directory:
          return _directory;
        case FileSystemEntityType.link:
          return _link;
        case FileSystemEntityType.notFound:
          // Also what it says of a device.
          return File.fromRawPath(path).existsSync() ? _file : null;
        default:
          return _file;
      }
    } on FileSystemException {
      return null; // No permission to look.
    }
  }

  /// [_typeAt] of a path that is no name. A link is looked for first, for
  /// where it goes may not answer, and once more last: what has become one
  /// since is not gone into.
  static int? _typeOfRaw(Uint8List path, {required bool followLinks}) {
    bool isLink() => !followLinks && Link.fromRawPath(path).existsSync();
    if (isLink()) {
      return _link;
    }
    final type = File.fromRawPath(path).existsSync()
        ? _file
        : (Directory.fromRawPath(path).existsSync() ? _directory : null);
    return isLink() ? _link : type;
  }

  /// [path] as text, null when it is no UTF-8.
  static String? _nameOf(Uint8List path) {
    try {
      return _textOf(path);
    } on FormatException {
      return null;
    }
  }

  /// [path] as text, with a byte order mark in front of it, which decoding
  /// drops.
  static String _textOf(Uint8List path, {bool allowMalformed = false}) {
    final text = utf8.decode(path, allowMalformed: allowMalformed);
    if (path case [0xef, 0xbb, 0xbf, ...]) {
      return '\ufeff$text';
    }
    return text;
  }

  /// The system's own answers, as those of the raw paths: the
  /// [IOOverrides] of a zone say nothing of what is listed here.
  static final IOOverrides _system = _System();

  void _enter(Uint8List path, List<String> links, List<Object> found) {
    if (_OpenDirectory.open(path, links) case final folder?) {
      _open.add(folder);
    } else {
      _askDartIo(path, found, entries: true);
    }
  }

  /// Lists [path] once more in the one way of `dart:io` that is safe: for its
  /// own error, or its [entries] when the trouble has passed.
  void _askDartIo(Uint8List path, List<Object> found, {required bool entries}) {
    try {
      final all = Directory(_textOf(path, allowMalformed: true))
          .listSync(recursive: recursive && entries, followLinks: followLinks);
      if (entries) {
        found.addAll(all);
      }
    } on FileSystemException catch (error, trace) {
      found.add((error, trace));
    }
  }
}

/// A folder that is open for reading. The finalizer closes the one of an
/// isolate that ended.
final class _OpenDirectory implements Finalizable {
  _OpenDirectory._(this._handle, this.path, this.links) {
    _closer.attach(this, _handle, detach: this);
  }

  /// Opens the folder at [path], which ends in a slash; null when the system
  /// refuses it.
  static _OpenDirectory? open(Uint8List path, List<String> links) {
    final handle = _withName(path, _opendir);
    return handle == nullptr ? null : _OpenDirectory._(handle, path, links);
  }

  /// Where the link at [path] itself is, however one came to it: one string
  /// for each place, a character for each byte.
  static String realPath(Uint8List path) {
    final name = path.lastIndexOf(_slash) + 1;
    final real = malloc<Uint8>(_longestPath);
    try {
      final folder = Uint8List.sublistView(path, 0, name);
      if (_withName(folder, (text) => _realpath(text, real)) == nullptr) {
        return String.fromCharCodes(path); // Gone meanwhile.
      }
      final length = _lengthOf(real);
      return String.fromCharCodes([
        ...real.asTypedList(length),
        _slash,
        ...path.skip(name),
      ]);
    } finally {
      malloc.free(real);
    }
  }

  static R _withName<R>(Uint8List path, R Function(Pointer<Uint8>) body) {
    final name = malloc<Uint8>(path.length + 1);
    try {
      name.asTypedList(path.length + 1)
        ..setAll(0, path)
        ..last = 0;
      return body(name);
    } finally {
      malloc.free(name);
    }
  }

  static int _lengthOf(Pointer<Uint8> text) {
    var length = 0;
    while (text[length] != 0) {
      length++;
    }
    return length;
  }

  /// `PATH_MAX` of Linux; the one of macOS is smaller.
  static const int _longestPath = 4096;

  final Pointer<Void> _handle;
  final Uint8List path;

  /// The links that were followed on the way here.
  final List<String> links;

  /// Whether [read] ended with an error.
  bool failed = false;

  /// The path of the next entry and its type; null at the end.
  (Uint8List, int)? read() {
    final layout = _layout!;
    while (true) {
      _errno().value = 0;
      final entry = _readdir(_handle);
      if (entry == nullptr) {
        failed = _errno().value != 0;
        return null;
      }
      final name = entry + layout.name;
      final length = _lengthOf(name);
      if (name[0] == _dot && (length == 1 || length == 2 && name[1] == _dot)) {
        continue; // The folder itself, and the one it is in.
      }
      return (
        Uint8List(path.length + length)
          ..setAll(0, path)
          ..setAll(path.length, name.asTypedList(length)),
        entry[layout.type],
      );
    }
  }

  void close() {
    _closer.detach(this);
    _closedir(_handle);
  }

  static final DynamicLibrary _libc = DynamicLibrary.process();
  static final _opendir = _libc
      .lookupFunction<
        Pointer<Void> Function(Pointer<Uint8>),
        Pointer<Void> Function(Pointer<Uint8>)
      >('opendir${_layout!.suffix}');
  // Not a leaf call: a disk can take its time, and other isolates collect
  // their garbage meanwhile.
  static final _readdir = _libc
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>),
        Pointer<Uint8> Function(Pointer<Void>)
      >('readdir${_layout!.suffix}');
  static final _closedir = _libc
      .lookupFunction<Int Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'closedir',
      );
  static final _realpath = _libc
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Uint8>, Pointer<Uint8>),
        Pointer<Uint8> Function(Pointer<Uint8>, Pointer<Uint8>)
      >('realpath');
  static final _errno = _libc
      .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
        Platform.isMacOS ? '__error' : '__errno_location',
        isLeaf: true,
      );
  static final NativeFinalizer _closer = NativeFinalizer(
    _libc.lookup<NativeFinalizerFunction>('closedir'),
  );
}

// `d_type`, the same on Linux and macOS.
const int _unknown = 0;
const int _directory = 4;
const int _file = 8;
const int _link = 10;

const int _dot = 0x2e;
const int _slash = 0x2f;

/// Where a `struct dirent` has the type and the name of its entry, and what
/// the names of the functions end in that give this one. Null where
/// `Directory.list()` stays: from Dart 3.15 on, whose listing keeps what it
/// reads (dart-lang/sdk#64872); on Windows, where it never read it; and on
/// 32-bit systems, where the layout depends on the C library.
final ({int type, int name, String suffix})? _layout =
    listsSafely(Platform.version)
    ? null
    : switch (Abi.current()) {
        Abi.linuxX64 ||
        Abi.linuxArm64 ||
        Abi.linuxRiscv64 => (type: 18, name: 19, suffix: ''),
        Abi.macosArm64 => (type: 20, name: 21, suffix: ''),
        Abi.macosX64 => (type: 20, name: 21, suffix: r'$INODE64'),
        _ => null,
      };

/// Whether the Dart of [version] (`Platform.version`) has the mend of
/// `Directory.list()`.
@visibleForTesting
bool listsSafely(String version) {
  final [major, minor, ...] = version.split('.');
  final (a, b) = (int.parse(major), int.parse(minor));
  return a > 3 || a == 3 && b >= 15;
}

/// Whether `Directory.list()` can take the process with it here.
bool get listsUnsafely => _layout != null;
