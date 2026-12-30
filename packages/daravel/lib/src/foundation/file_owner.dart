import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// The user and the group to which a file belongs.
typedef FileOwner = ({int user, int group});

/// Who [fileOwner] says a file belongs to, in a test.
@visibleForTesting
FileOwner? Function(String path)? debugFileOwner;

final DynamicLibrary _libc = DynamicLibrary.process();

final int Function(Pointer<Utf8>, int, int) _chown = _libc
    .lookupFunction<
      Int Function(Pointer<Utf8>, Uint32, Uint32),
      int Function(Pointer<Utf8>, int, int)
    >('chown');

/// Gives the file at [path] to [owner]; false where this user may not.
bool giveFile(String path, FileOwner owner) {
  final name = path.toNativeUtf8();
  try {
    return _chown(name, owner.user, owner.group) == 0;
  } finally {
    malloc.free(name);
  }
}

/// Who owns the file at [path], which `dart:io` does not tell; null where the
/// system does not either, as on Windows.
FileOwner? fileOwner(String path) {
  if (debugFileOwner?.call(path) case final owner?) {
    return owner;
  }
  final isMacOS = Platform.isMacOS;
  if (Platform.isWindows || !isMacOS && !_libc.providesSymbol('statx')) {
    return null;
  }
  final name = path.toNativeUtf8();
  // Room for a `struct statx` (256 bytes) or macOS' `struct stat` (144).
  final found = calloc<Uint32>(64);
  try {
    final int failed;
    if (isMacOS) {
      failed = _libc
          .lookupFunction<
            Int Function(Pointer<Utf8>, Pointer<Uint32>),
            int Function(Pointer<Utf8>, Pointer<Uint32>)
          >(
            Abi.current() == Abi.macosX64 ? r'stat$INODE64' : 'stat',
          )(name, found);
    } else {
      const currentFolder = -100; // AT_FDCWD
      const userAndGroup = 0x18; // STATX_UID | STATX_GID
      failed = _libc
          .lookupFunction<
            Int Function(Int, Pointer<Utf8>, Int, UnsignedInt, Pointer<Uint32>),
            int Function(int, Pointer<Utf8>, int, int, Pointer<Uint32>)
          >('statx')(currentFolder, name, 0, userAndGroup, found);
    }
    // `st_uid` is at byte 16 and `stx_uid` at byte 20, the group behind it.
    final user = isMacOS ? 4 : 5;
    return failed == 0 ? (user: found[user], group: found[user + 1]) : null;
  } finally {
    calloc.free(found);
    malloc.free(name);
  }
}
