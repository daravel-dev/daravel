// Follows spatie/laravel-medialibrary and spatie/image, Copyright (c)
// Spatie bvba, MIT License: see THIRD_PARTY_NOTICES.md.
import 'dart:async';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'collection.dart';
import 'interacts_with_media.dart';
import 'loaded_media.dart';
import 'media.dart';
import 'media_library.dart';

/// Thrown when a file cannot be added: too big, a disallowed file name, or
/// refused by its collection.
final class FileCannotBeAdded extends DaravelException {
  /// A file that cannot be added: [message].
  FileCannotBeAdded(super.message);
}

/// Adds a file to a model (Spatie's `FileAdder`); finish with
/// [toMediaCollection].
///
/// ```dart
/// final media = await user
///     .addMedia((await request.file('avatar'))!)
///     .usingName('Avatar')
///     .withCustomProperties({'uploaded_by': user.id})
///     .toMediaCollection('avatars');
/// ```
///
/// An upload, a local path, a stream and a file of another disk are
/// streamed to the disk: only their first [UploadedFile.headerLength]
/// bytes are held, to read the type from the content when it is not known
/// yet. A file of the disk the media goes to is copied there. Bytes
/// (`addMediaFromBytes`, `addMediaFromBase64`, this constructor) are
/// already in memory and written whole with [Disk.put].
final class FileAdder {
  /// Adds a file to a model's collection: [read] returns its bytes, which
  /// are written to the disk whole.
  FileAdder(
    this._subject, {
    required String fileName,
    required int this._size,
    required String this._mimeType,
    required Future<Uint8List> Function() this._read,
  }) : _fileName = fileName,
       _mediaName = _withoutExtension(fileName),
       _open = null,
       _sourceDisk = null,
       _sourcePath = null;

  FileAdder._source(
    this._subject, {
    required String fileName,
    required this._size,
    required this._mimeType,
    required Stream<List<int>> Function() this._open,
    this._sourceDisk,
    this._sourcePath,
  }) : _fileName = fileName,
       _mediaName = _withoutExtension(fileName),
       _read = null;

  final InteractsWithMedia _subject;
  String _fileName;

  /// The size when known before the file is read.
  final int? _size;

  /// The type when known before the file is read.
  final String? _mimeType;
  final Future<Uint8List> Function()? _read;
  final Stream<List<int>> Function()? _open;

  /// The disk and path of a file added from a disk, copied there when the
  /// media goes to the same disk.
  final String? _sourceDisk;
  final String? _sourcePath;
  String _mediaName;
  Map<String, Object?> _customProperties = const {};
  Map<String, Object?> _manipulations = const {};
  int? _order;

  /// The `name` of the media (the file name without extension by default).
  FileAdder usingName(String name) {
    _mediaName = name;
    return this;
  }

  /// The stored file name; it is sanitized like any other.
  FileAdder usingFileName(String fileName) {
    _fileName = fileName;
    return this;
  }

  /// Stores [properties] with the media.
  FileAdder withCustomProperties(Map<String, Object?> properties) {
    _customProperties = properties;
    return this;
  }

  /// Stored in `manipulations`, as Spatie's `withManipulations()`.
  FileAdder withManipulations(Map<String, Object?> manipulations) {
    _manipulations = manipulations;
    return this;
  }

  /// The `order_column`; after the model's last media by default.
  FileAdder setOrder(int order) {
    _order = order;
    return this;
  }

  /// Stores the file in [collection] on [disk] (the collection's disk, else
  /// `MEDIA_DISK`), runs or queues its conversions, and returns the media.
  ///
  /// A file larger than `MEDIA_MAX_FILE_SIZE` is refused with
  /// [FileCannotBeAdded]: before anything is written when its size is
  /// known, else (a stream) as soon as more bytes than that arrive, when
  /// the source is no longer read and the partial file and the row are
  /// deleted. A stream's collection checks ([MediaCollection.acceptsFile])
  /// run once its size is known, after it was written; a refusal deletes
  /// the file and the row.
  Future<Media> toMediaCollection([
    String collection = 'default',
    String? disk,
  ]) async {
    if (!_subject.exists) {
      throw StateError(
        'Save the ${_subject.runtimeType} before adding media to it.',
      );
    }
    final config = MediaLibrary.config;
    final knownSize = _size;
    if (knownSize != null && knownSize > config.maxFileSize) {
      throw FileCannotBeAdded(
        'File has a size of ${humanReadableFileSize(knownSize)} which is '
        'greater than the maximum allowed '
        '${humanReadableFileSize(config.maxFileSize)}',
      );
    }
    final fileName = sanitizeFileName(
      _fileName,
      disallowed: config.disallowedExtensions,
    );
    final mediaCollection = _subject.mediaCollection(collection);
    final diskName = disk ?? mediaCollection.diskName ?? config.diskName;
    final target = Storage.disk(diskName);
    final sourceDisk = _sourceDisk;
    final copyOnDisk =
        sourceDisk != null && Storage.disk(sourceDisk).name == target.name;
    var mimeType = _mimeType;
    _Sniffed? sniffed;
    if (mimeType == null) {
      if (copyOnDisk) {
        mimeType = detectMimeType(await _header(_open!()));
      } else {
        sniffed = await _Sniffed.read(_open!());
        mimeType = detectMimeType(sniffed.header);
      }
    }
    final Media media;
    try {
      if (knownSize != null) {
        _guardAccepted(mediaCollection, fileName, knownSize, mimeType);
      }
      media = Media()
        ..setAttr('model_type', Relation.morphClassOf(_subject.modelDefinition))
        ..setAttr('model_id', _subject.key)
        ..setAttr('collection_name', collection)
        ..setAttr('name', _mediaName)
        ..setAttr('file_name', fileName)
        ..setAttr('mime_type', mimeType)
        ..setAttr('disk', diskName)
        ..setAttr(
          'conversions_disk',
          mediaCollection.conversionsDiskName ?? diskName,
        )
        ..setAttr('size', knownSize ?? 0)
        ..setAttr(
          'custom_properties',
          _customProperties.isEmpty ? const <Object?>[] : _customProperties,
        )
        ..setAttr(
          'manipulations',
          _manipulations.isEmpty ? const <Object?>[] : _manipulations,
        )
        ..setAttr('generated_conversions', const <Object?>[])
        ..setAttr('responsive_images', const <Object?>[]);
      if (_order != null) {
        media.setAttr('order_column', _order);
      }
      await media.save();
    } on Object {
      await sniffed?.cancel();
      rethrow;
    }
    try {
      final read = _read;
      if (copyOnDisk) {
        await target.copy(_sourcePath!, media.path());
      } else if (read != null) {
        await target.put(media.path(), await read());
      } else {
        var count = 0;
        await target.putStream(
          media.path(),
          _limited(
            sniffed?.stream ?? _open!(),
            config.maxFileSize,
            (total) => count = total,
          ),
        );
        if (knownSize == null) {
          _guardAccepted(mediaCollection, fileName, count, mimeType);
        }
        if (count != media.size) {
          // A stream's size, or a file that changed since it was measured.
          media.setAttr('size', count);
          await media.save();
        }
      }
    } on Object {
      await sniffed?.cancel();
      // No row without its file, no file without its row.
      try {
        await target.deleteDirectory(media.directory);
      } on Object {
        // The disk failed again: the row still goes, and the error that
        // stopped the write is the one thrown.
      }
      await Media.query().whereKey(media.id).builder.delete();
      rethrow;
    }
    rememberLoadedMedia(_subject, media);
    await _applyCollectionSizeLimit(mediaCollection);
    await MediaLibrary.performConversions(media, owner: _subject);
    // A queued conversion on the sync queue updated another instance of
    // the row.
    final stored = await Media.query().whereKey(media.id).first() ?? media;
    rememberLoadedMedia(_subject, stored);
    return stored;
  }

  void _guardAccepted(
    MediaCollection collection,
    String fileName,
    int size,
    String mimeType,
  ) {
    final pending = PendingFile(name: fileName, size: size, mimeType: mimeType);
    if (!collection.accepts(pending)) {
      throw FileCannotBeAdded(
        'The file with properties `name: $fileName, size: $size, mime: '
        '$mimeType` was not accepted into the collection named '
        '`${collection.name}` of model `${_subject.runtimeType}` with id '
        '`${_subject.key}`',
      );
    }
  }

  /// [source] with its bytes counted: more than [max] stops reading it and
  /// fails the stream with [FileCannotBeAdded]; [done] gets the count.
  static Stream<List<int>> _limited(
    Stream<List<int>> source,
    int max,
    void Function(int count) done,
  ) async* {
    var count = 0;
    await for (final chunk in source) {
      count += chunk.length;
      if (count > max) {
        throw FileCannotBeAdded(
          'File has a size greater than the maximum allowed '
          '${humanReadableFileSize(max)}',
        );
      }
      yield chunk;
    }
    done(count);
  }

  /// The first [UploadedFile.headerLength] bytes of [source]; the rest is
  /// not read.
  static Future<Uint8List> _header(Stream<List<int>> source) async {
    final header = BytesBuilder(copy: false);
    await for (final chunk in source) {
      header.add(chunk);
      if (header.length >= UploadedFile.headerLength) {
        break;
      }
    }
    final bytes = header.takeBytes();
    return bytes.length > UploadedFile.headerLength
        ? Uint8List.sublistView(bytes, 0, UploadedFile.headerLength)
        : bytes;
  }

  /// Keeps the newest `collectionSizeLimit` media of the collection.
  Future<void> _applyCollectionSizeLimit(MediaCollection collection) async {
    final limit = collection.collectionSizeLimit;
    if (limit == null) {
      return;
    }
    // From the database, as Spatie's `$this->subject->fresh()->getMedia()`:
    // a loaded relation misses what another instance of the model added.
    final items = await _subject
        .media()
        .where('collection_name', collection.name)
        .orderBy('order_column')
        .orderBy('id')
        .get();
    if (items.length <= limit) {
      return;
    }
    final keep = items.reversed.take(limit).map((m) => m.id).toSet();
    final deleted = <int>{};
    try {
      for (final item in items) {
        if (!keep.contains(item.id)) {
          await item.delete();
          deleted.add(item.id);
        }
      }
    } finally {
      forgetLoadedMedia(_subject, deleted);
    }
  }

  static String _withoutExtension(String fileName) {
    final dot = fileName.lastIndexOf('.');
    return dot <= 0 ? fileName : fileName.substring(0, dot);
  }
}

/// Spatie's `defaultSanitizer()`: removes control characters, turns spaces
/// into `-` and `#`, `/`, `\` into `-`; then refuses a name with a
/// [disallowed] extension in any segment (`shell.php.jpg` included).
String sanitizeFileName(String fileName, {List<String> disallowed = const []}) {
  final sanitized = fileName
      .replaceAll(RegExp(r'\p{C}+', unicode: true), '')
      .replaceAll(RegExp(r'\p{Z}', unicode: true), '-')
      .replaceAll(RegExp(r'[#/\\]'), '-');
  final segments = sanitized.toLowerCase().split('.').skip(1);
  for (final segment in segments) {
    if (disallowed.contains(segment)) {
      throw FileCannotBeAdded(
        'The file name `$fileName` (sanitized to `$sanitized`) has the '
        'disallowed extension `$segment`.',
      );
    }
  }
  return sanitized;
}

/// A [FileAdder] reading [open]'s stream once, when the media is stored.
/// [size] and [mimeType] are read from the stream when null. A file of
/// [sourceDisk] at [sourcePath] is copied on that disk when the media goes
/// there. Not exported: `InteractsWithMedia` makes these.
FileAdder streamingFileAdder(
  InteractsWithMedia subject, {
  required String fileName,
  required Stream<List<int>> Function() open,
  int? size,
  String? mimeType,
  String? sourceDisk,
  String? sourcePath,
}) => FileAdder._source(
  subject,
  fileName: fileName,
  size: size,
  mimeType: mimeType,
  open: open,
  sourceDisk: sourceDisk,
  sourcePath: sourcePath,
);

/// A stream whose first [UploadedFile.headerLength] bytes were read to
/// detect its type; [stream] replays them, then reads on.
final class _Sniffed {
  _Sniffed._(this.header, this._chunks, this._rest);

  final Uint8List header;
  final List<List<int>> _chunks;
  final StreamIterator<List<int>> _rest;
  bool _listened = false;

  static Future<_Sniffed> read(Stream<List<int>> source) async {
    final rest = StreamIterator(source);
    final chunks = <List<int>>[];
    var length = 0;
    try {
      while (length < UploadedFile.headerLength && await rest.moveNext()) {
        chunks.add(rest.current);
        length += rest.current.length;
      }
    } on Object {
      await rest.cancel();
      rethrow;
    }
    final header = BytesBuilder();
    for (final chunk in chunks) {
      final room = UploadedFile.headerLength - header.length;
      if (room <= 0) {
        break;
      }
      header.add(chunk.length <= room ? chunk : chunk.sublist(0, room));
    }
    return _Sniffed._(header.takeBytes(), chunks, rest);
  }

  /// The whole source, its first bytes included; it can be listened to
  /// once.
  Stream<List<int>> get stream async* {
    _listened = true;
    try {
      while (_chunks.isNotEmpty) {
        yield _chunks.removeAt(0);
      }
      while (await _rest.moveNext()) {
        yield _rest.current;
      }
    } finally {
      await _rest.cancel();
    }
  }

  /// Stops reading the source when [stream] was not listened to.
  Future<void> cancel() async {
    if (!_listened) {
      _chunks.clear();
      await _rest.cancel();
    }
  }
}
