import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Writes [content] to [file], an `.env` or its like, of which nobody has a
/// copy. On a disk without room for it the file stays as it was, and none is
/// left where there was none; the error is the caller's.
///
/// In place, not by a rename: the file keeps its owner, without whom the
/// server may not read it, its permissions and a link to it. So the room comes
/// first, as empty lines behind what is there. A file system that copies on
/// write may still have none for the text itself: then the old one is put
/// back.
void writeEnvFile(File file, String content) {
  final bytes = utf8.encode(content);
  final isNew = !file.existsSync();
  final open = file.openSync(mode: FileMode.append);
  var isWritten = false;
  try {
    final old = (open..setPositionSync(0)).readSync(open.lengthSync());
    var hasRoom = false;
    try {
      if (bytes.length > old.length) {
        final more = Uint8List(bytes.length - old.length);
        open
          ..setPositionSync(old.length)
          ..writeFromSync(more..fillRange(0, more.length, 0x0a));
      }
      open.flushSync();
      hasRoom = true;
    } finally {
      if (!hasRoom) {
        open.truncateSync(old.length);
      }
    }
    try {
      _overwrite(open, bytes);
      isWritten = true;
    } on FileSystemException catch (error) {
      if (isNew) {
        rethrow;
      }
      throw FileSystemException(
        _putBack(open, old)
            ? 'It could not be written and is as it was'
            : 'It could not be written and is no longer whole',
        file.path,
        error.osError,
      );
    }
  } finally {
    open.closeSync();
    if (isNew && !isWritten) {
      file.deleteSync();
    }
  }
}

void _overwrite(RandomAccessFile open, List<int> bytes) => open
  ..setPositionSync(0)
  ..writeFromSync(bytes)
  ..truncateSync(bytes.length)
  ..flushSync();

/// Whether [old] is the content of the file again.
bool _putBack(RandomAccessFile open, List<int> old) {
  try {
    _overwrite(open, old);
    return true;
  } on FileSystemException {
    try {
      // At least nothing of the new text behind it.
      open.truncateSync(old.length);
    } on FileSystemException {
      // As it is, then.
    }
    return false;
  }
}
