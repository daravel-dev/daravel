import 'package:daravel/daravel.dart';

import 'conversion.dart';
import 'file_adder.dart';
import 'loaded_media.dart';
import 'media.dart';
import 'media_library.dart';

/// The name that [media]'s row has while its `file_name` is another one now;
/// null when it is the same.
String? nameBefore(Media media) {
  final before = media.original['file_name'];
  return before is String && before != media.fileName ? before : null;
}

/// The name that the files of a media had when [copyToNewName] ran.
final Expando<String> _oldNames = Expando();

/// Checks and cleans the new name of [media] as that of an upload, then copies
/// its file and its conversions to it: from the name that the row has now,
/// which another request may have changed since [media] was read with
/// [readName]. The old ones stay for who reads the row as it was, until
/// [dropOldNames].
Future<void> copyToNewName(Media media, String readName) async {
  final config = MediaLibrary.config;
  final name = sanitizeFileName(
    media.fileName,
    disallowed: config.disallowedExtensions,
  );
  media.setAttr('file_name', name);
  final row = await Media.query().whereKey(media.id).first();
  final oldName = _oldNames[media] = row?.fileName ?? readName;
  final disk = Storage.disk(media.disk);
  if (config.checkNameMatchesContent) {
    var header = const <int>[];
    if (mimeTypeOf(name) == 'application/octet-stream') {
      // Under its new name when the application has renamed it itself.
      for (final fileName in [oldName, name]) {
        final path = '${media.directory}/$fileName';
        if (await disk.exists(path)) {
          header = await readHeader(disk.readStream(path));
          break;
        }
      }
    }
    guardNameMatchesContent(
      name,
      media.mimeType ?? 'application/octet-stream',
      header,
    );
  }
  final copied = <(Disk, String)>[];
  // ignore: invalid_use_of_internal_member (asked for these files)
  DB.manager.afterRollbackOn(Media.definition.connection, () async {
    // ignore: invalid_use_of_internal_member (asked for these files)
    if (!DatabaseManager.isRollbackUnknown) {
      for (final (disk, path) in copied) {
        await disk.delete(path);
      }
    }
  });
  for (final (disk, from, to) in _renamed(media, oldName, row)) {
    // A conversion may not be made yet, and the application may have renamed
    // the files itself. Other letters only: one file on some systems.
    if (from.toLowerCase() != to.toLowerCase() && await disk.exists(from)) {
      // One that is there is of the row before: the name goes back to it.
      final isNew = !await disk.exists(to);
      await disk.copy(from, to);
      if (isNew) {
        copied.add((disk, to));
      }
    }
  }
}

/// Once the row of [media] with its new name is committed: deletes the files
/// that [copyToNewName] left under the old one.
Future<void> dropOldNames(Media media) async {
  final oldName = _oldNames[media];
  if (oldName == null) {
    return;
  }
  // ignore: invalid_use_of_internal_member (asked for these files)
  return DB.manager.afterCommitOn(Media.definition.connection, () async {
    final row = await Media.query().whereKey(media.id).first();
    if (row == null || row.fileName == oldName) {
      return; // Renamed back meanwhile.
    }
    if (rememberedOwner(media) case final owner?) {
      rememberOwner(row, owner); // Its definitions name the conversions.
    }
    for (final (disk, from, to) in _renamed(row, oldName)) {
      // Not there under the new name: other letters only, or `media:clean`,
      // which reads the row as it was, took the copy of a conversion away.
      if (from.toLowerCase() != to.toLowerCase() && await disk.exists(to)) {
        await disk.delete(from);
      } else if (await disk.exists(from)) {
        await disk.move(from, to);
      }
    }
  });
}

/// The files of [media] under [oldName] and under its name now, with the
/// conversions that [row] has besides, read later than [media].
List<(Disk, String, String)> _renamed(
  Media media,
  String oldName, [
  Media? row,
]) {
  final directory = media.directory;
  final conversions = Storage.disk(media.conversionsDisk);
  return [
    (
      Storage.disk(media.disk),
      '$directory/$oldName',
      '$directory/${media.fileName}',
    ),
    for (final MapEntry(key: name, value: made) in {
      ...media.generatedConversions,
      ...?row?.generatedConversions,
    }.entries)
      if (made)
        if (conversionOf(media, name) case final Conversion conversion)
          (
            conversions,
            '$directory/conversions/${conversion.fileName(oldName)}',
            '$directory/conversions/${conversion.fileName(media.fileName)}',
          ),
  ];
}
