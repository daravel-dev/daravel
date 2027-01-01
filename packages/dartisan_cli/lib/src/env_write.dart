import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Writes [content] to [file], an `.env` or its like, of which nobody has a
/// copy. On a disk without room for it the file stays as it was, and none is
/// left where there was none; the error is the caller's.
///
/// In place, not by a rename: the file keeps its owner, without whom the
/// server may not read it, its permissions and a link to it. So the room comes
/// first, as empty lines behind what is there.
void writeEnvFile(File file, String content) {
  final bytes = utf8.encode(content);
  final isNew = !file.existsSync();
  final open = file.openSync(mode: FileMode.append);
  var hasRoom = false;
  try {
    final before = open.lengthSync();
    try {
      if (bytes.length > before) {
        final more = Uint8List(bytes.length - before);
        open.writeFromSync(more..fillRange(0, more.length, 0x0a));
      }
      open.flushSync();
      hasRoom = true;
    } finally {
      if (!hasRoom) {
        open.truncateSync(before);
      }
    }
    open
      ..setPositionSync(0)
      ..writeFromSync(bytes)
      ..truncateSync(bytes.length)
      ..flushSync();
  } finally {
    open.closeSync();
    if (isNew && !hasRoom) {
      file.deleteSync();
    }
  }
}
