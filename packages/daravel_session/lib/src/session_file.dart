import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart' show FileStore;
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

/// Replaces [file] by one that holds [payload], in one step: who reads it
/// meanwhile gets the old content or the new. False, and nothing written,
/// when [replacing] and the file is not there, or is deleted meanwhile. The
/// look and the write are one turn then ([inTurn], with the lock file
/// [turns]), so no [deleteOnce] comes between them.
///
/// The content is written beside the file and renamed over it. The new file
/// gets the owner, the group and the mode of the old one. Where the system
/// does not allow that, the old file is written in place, and a reader can
/// meet it empty: a Laravel application that shares the directory may run as
/// another user, whom a file of this one would shut out of the session.
Future<bool> replaceFile(
  File file,
  String payload, {
  required File turns,
  bool replacing = false,
}) async {
  if (replacing && !file.existsSync()) {
    return false;
  }
  Future<T> turn<T>(Future<T> Function() write) =>
      replacing ? inTurn(turns, file, write, replacing: true) : write();
  final name = '.${p.basename(file.path)}.${_suffix()}.tmp';
  final temporary = File(p.join(file.parent.path, name));
  var renamed = false;
  try {
    temporary.createSync();
    // Before the content: the old file may be closed to others.
    if (debugKeepOwnerAndMode(file, temporary)) {
      await temporary.writeAsString(payload, flush: true);
      final done = await turn(
        () => whileBusy<bool?>(() {
          // Nothing of this isolate comes between the looks and the rename.
          if (replacing && !file.existsSync()) {
            return false;
          }
          // Again: another user may have made the file meanwhile.
          if (!debugKeepOwnerAndMode(file, temporary)) {
            return null;
          }
          debugRename(temporary, file.path);
          return renamed = true;
        }),
      );
      if (done != null) {
        return done;
      }
    }
  } on PathAccessException {
    if (temporary.existsSync()) {
      rethrow;
    }
    // The directory takes no new file; the old one may still be written.
  } finally {
    if (!renamed) {
      try {
        temporary.deleteSync();
      } on FileSystemException {
        // The sweep takes it ([isLeftBehind]).
      }
    }
  }
  return turn(() => _writeInPlace(file, payload, replacing: replacing));
}

Future<bool> _writeInPlace(
  File file,
  String payload, {
  required bool replacing,
}) async {
  if (replacing && !file.existsSync()) {
    return false;
  }
  // Nothing of this isolate comes between the look and the open.
  final open = file.openSync(mode: FileMode.writeOnly);
  try {
    await open.writeString(payload);
    await open.flush();
  } finally {
    await open.close();
  }
  return true;
}

/// Whether [name], last changed at [modified], is a file that [replaceFile]
/// was writing when its process died.
bool isLeftBehind(String name, DateTime modified) =>
    _temporary.hasMatch(name) &&
    // The clock of the file system, not `Clock`: a test that travels ahead
    // must not take the file of a write that goes on.
    DateTime.now().difference(modified) > const Duration(hours: 1);

final RegExp _temporary = RegExp(r'^\..+\.[0-9a-f]{16}\.tmp$');

final Random _random = Random();

String _suffix() => [
  for (var i = 0; i < 2; i++)
    _random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0'),
].join();

/// Runs [attempt] again while Windows refuses it because another handle has
/// the file open, as the `file` cache store does: the error of a reader, of
/// another rename over the file or of a deletion that waits for its last
/// handle. It passes once that handle is closed; after five seconds the error
/// is thrown.
Future<T> whileBusy<T>(FutureOr<T> Function() attempt) async {
  // A Stopwatch, not Clock.now(): a test that freezes the clock still gives
  // up.
  final waited = Stopwatch()..start();
  for (var wait = 1; ; wait = min(wait * 2, 20)) {
    try {
      return await attempt();
    } on FileSystemException catch (error) {
      final code = error.osError?.errorCode;
      if (!(Platform.isWindows || debugTreatAsWindows) ||
          (code != _accessDenied && code != _sharingViolation) ||
          waited.elapsed > const Duration(seconds: 5)) {
        rethrow;
      }
    }
    await Future<void>.delayed(Duration(milliseconds: wait));
  }
}

const int _accessDenied = 5;
const int _sharingViolation = 32;

/// Treats this system as Windows in [whileBusy], in tests.
@visibleForTesting
bool debugTreatAsWindows = false;

/// Runs the [body] that deletes the session of [file] while no other call for
/// it does, in this isolate, another one or another process of Daravel; or
/// one that is [replacing] it while none deletes it.
///
/// All sessions share the lock file [turns], in which each has bytes of its
/// own: a lock file for each would stay for ever. Where it cannot be opened
/// (another user made it), only the calls of this isolate go one after the
/// other: a logout that two requests take for theirs is better than one that
/// never succeeds.
Future<T> inTurn<T>(
  File turns,
  File file,
  Future<T> Function() body, {
  bool replacing = false,
}) =>
    // ignore: invalid_use_of_internal_member (as the file cache store does)
    FileStore.oneAtATime(
      turns,
      body,
      // Two ids that differ in case name one file on Windows and macOS.
      key: p.basename(file.path).toLowerCase(),
      shared: replacing,
    );

/// Deletes [file]; whether this call did, and not one before it or another at
/// the same moment ([inTurn]), which Windows and macOS do not tell.
Future<bool> deleteOnce(File file, {required File turns}) async {
  if (!file.existsSync()) {
    return false; // Nothing to wait for, and no lock file.
  }
  return inTurn(turns, file, () async {
    try {
      await whileBusy(() async {
        try {
          await debugDelete(file);
        } on PathAccessException {
          // Windows refuses a file that is deleted already but still open
          // elsewhere.
          if (!Platform.isWindows || file.existsSync()) {
            rethrow;
          }
          throw PathNotFoundException(file.path, const OSError());
        }
      });
      return true;
    } on PathNotFoundException {
      return false;
    }
  });
}

/// Deletes a file; replaced in tests by one that does as macOS.
@visibleForTesting
Future<void> Function(File file) debugDelete = deleteNow;

/// What [debugDelete] is outside tests.
@visibleForTesting
Future<void> deleteNow(File file) => file.delete();

/// Renames a file; replaced in tests by one that fails as Windows does.
@visibleForTesting
void Function(File temporary, String path) debugRename = renameNow;

/// What [debugRename] is outside tests.
@visibleForTesting
void renameNow(File temporary, String path) => temporary.renameSync(path);

/// Gives a new file the owner, the group and the mode of the old one, if there
/// is one. False when the system does not allow it, or does not say who owns
/// them. Replaced in tests by one that cannot.
@visibleForTesting
bool Function(File old, File created) debugKeepOwnerAndMode = keepOwnerAndMode;

/// What [debugKeepOwnerAndMode] is outside tests.
@visibleForTesting
bool keepOwnerAndMode(File old, File created) {
  if (Platform.isWindows) {
    return true;
  }
  final before = old.statSync();
  if (before.type != FileSystemEntityType.file) {
    return true; // A new session.
  }
  final owner = _ownerOf(old);
  if (owner == null) {
    return false;
  }
  final path = created.path.toNativeUtf8();
  try {
    // Only root gives a file away; its owner may choose among the groups it is
    // in. Before the mode, which this can change.
    if (owner != _ownerOf(created) &&
        _chown(path, owner.user, owner.group) != 0) {
      return false;
    }
    final mode = before.mode & _permissions;
    return created.statSync().mode & _permissions == mode ||
        _chmod(path, mode) == 0;
  } finally {
    malloc.free(path);
  }
}

const int _permissions = 0xfff;

/// The user and the group [file] belongs to; null when the system does not
/// say.
({int user, int group})? _ownerOf(File file) {
  final stat = _stat;
  if (stat == null) {
    return null;
  }
  final path = file.path.toNativeUtf8();
  final buffer = calloc<Uint8>(_statSize);
  try {
    if (stat(path, buffer) != 0) {
      return null;
    }
    final ids = (buffer + _ownerOffset).cast<Uint32>();
    return (user: ids[0], group: ids[1]);
  } finally {
    calloc.free(buffer);
    malloc.free(path);
  }
}

// `struct statx` of Linux is the same on every processor: {u32 mask, blksize;
// u64 attributes; u32 nlink, uid, gid; ...}, 256 bytes. `struct stat` of macOS
// is {i32 dev; u16 mode, nlink; u64 ino; u32 uid, gid; ...}, 144 bytes.
const int _statSize = 256;
final int _ownerOffset = Platform.isMacOS ? 16 : 20;

final DynamicLibrary _libc = DynamicLibrary.process();

typedef _Stat = int Function(Pointer<Utf8> path, Pointer<Uint8> buffer);

final _Stat? _stat = Platform.isMacOS ? _macStat() : _linuxStat();

_Stat _macStat() {
  // The one with a 64-bit inode has a name of its own on Intel.
  const name64 = r'stat$INODE64';
  return _libc
      .lookupFunction<Int Function(Pointer<Utf8>, Pointer<Uint8>), _Stat>(
        _libc.providesSymbol(name64) ? name64 : 'stat',
      );
}

_Stat? _linuxStat() {
  if (!_libc.providesSymbol('statx')) {
    return null; // glibc before 2.28.
  }
  final statx = _libc
      .lookupFunction<
        Int Function(Int, Pointer<Utf8>, Int, UnsignedInt, Pointer<Uint8>),
        int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
      >('statx');
  const currentDirectory = -100; // AT_FDCWD
  const userAndGroup = 0x18; // STATX_UID | STATX_GID
  return (Pointer<Utf8> path, Pointer<Uint8> buffer) =>
      statx(currentDirectory, path, 0, userAndGroup, buffer);
}

final int Function(Pointer<Utf8>, int, int) _chown = _libc
    .lookupFunction<
      Int Function(Pointer<Utf8>, Uint32, Uint32),
      int Function(Pointer<Utf8>, int, int)
    >('chown');

final int Function(Pointer<Utf8>, int) _chmod = _libc
    .lookupFunction<
      Int Function(Pointer<Utf8>, Uint32),
      int Function(Pointer<Utf8>, int)
    >('chmod');
